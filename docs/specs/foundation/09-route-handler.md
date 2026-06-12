# 09 — Route Handler 慣例

## 目的

規範 `app/api/**/route.ts` 的標準寫法：檔案結構、middleware-ish helpers、錯誤輸出、request body 驗證。

---

## 檔案結構

Next.js App Router 規定一個資料夾一個 `route.ts`，HTTP method 是 export 函式：

```
app/api/
├── health/
│   └── route.ts            # GET /api/health
├── auth/
│   ├── login/route.ts      # POST /api/auth/login
│   └── logout/route.ts     # POST /api/auth/logout
└── chat/
    └── ws-ticket/route.ts  # POST /api/chat/ws-ticket
```

> **沒有 `/api/auth/refresh` 路由**：refresh 由 `lib/bff.ts` 在每次 proxy 時自動檢查 access 剩餘時間並觸發。Browser 沒有 refresh token,也不該知道這個動作。詳見 [08-bff-proxy.md](./08-bff-proxy.md)。

### 命名規範

| Method | Export |
|--------|--------|
| GET | `export async function GET(req: NextRequest)` |
| POST | `export async function POST(req: NextRequest)` |
| PUT / PATCH / DELETE | 同上 |

未實作的 method 不要寫，Next.js 自動回 405。

---

## Runtime 宣告

**所有 Route Handler 必須宣告 Node runtime**：

```ts
export const runtime = "nodejs";
```

理由：
- `lib/redis.ts`(ioredis)、`lib/session.ts`、`lib/bff.ts` 都用 Node `crypto` / `net` 模組,**Edge runtime 不支援**
- Next.js 預設 runtime 是 nodejs,但 spec 強制顯式宣告**避免日後誤切 Edge**(例如 Vercel 介面手滑切了 runtime)
- 也讓 reviewer 一眼看出此檔屬於 Node side

### 例外

| 路徑 | runtime | 理由 |
|------|---------|------|
| `app/api/health/live/route.ts` | `"edge"` 允許 | 純文字 200,無 deps |
| 其他所有 `app/api/**/route.ts` | `"nodejs"` 必設 | 直接 / 間接依賴 Node 模組 |

> 違規(漏設 + 引入 server-only 模組)會在 build 階段失敗,等於免費的護欄。

---

## 標準 Handler 樣板

```ts
// app/api/example/route.ts
import { NextRequest, NextResponse } from "next/server";
import { z } from "zod";
import { requireSession } from "@/lib/session";
import { verifyCsrf } from "@/lib/csrf";
import { writeError, ApiErrors } from "@/lib/error";
import { proxyWithJwt } from "@/lib/bff";

export const runtime = "nodejs";

const Body = z.object({
  field: z.string().min(1).max(100),
});

export async function POST(req: NextRequest) {
  try {
    const session = await requireSession(req);
    verifyCsrf(req, session);

    const json = await req.json().catch(() => null);
    const body = Body.safeParse(json);
    if (!body.success) {
      throw ApiErrors.validationFailed(body.error.flatten());
    }

    const result = await proxyWithJwt<{ ok: true }>(session.id, {
      method: "POST",
      path: "/api/v1/example",
      body: body.data,
    });

    return NextResponse.json(result);
  } catch (e) {
    return writeError(e);
  }
}
```

**所有 handler 都長這樣。** 五步驟：

1. `requireSession` — 確認登入
2. `verifyCsrf` — 確認來源（mutating 才需要）
3. `zod` 驗 body
4. 業務邏輯（通常是 `proxyWithJwt`）
5. `writeError` 統一錯誤輸出

---

## 共用 Helper

`lib/route-helpers.ts` 提供三組 helper:

1. `getRequestId(req)` — 解析或生成 X-Request-ID,與 logger rid 對齊後透傳給 backend
2. `getClientIp(req)` — 解析 reverse proxy 帶入的 client IP,給 backend 做 fingerprint
3. `withAuth(handler, opts?)` — 把 session / csrf / sliding window / writeError 樣板封裝成 HOF

```ts
// lib/route-helpers.ts
import "server-only";
import { NextRequest, NextResponse } from "next/server";
import { randomUUID } from "node:crypto";
import { requireSession, touchSession } from "@/lib/session";
import { verifyCsrf } from "@/lib/csrf";
import { writeError } from "@/lib/error";
import { logger } from "@/lib/logger";
import type { Session } from "@/lib/session";

/**
 * 解析 client IP:
 *   1. X-Forwarded-For 第一個 IP(reverse proxy 帶入,最常見)
 *   2. X-Real-IP(部分 ingress 使用)
 *   3. 都無 → 空字串(交給 caller 決定是否視為錯誤)
 *
 * 純函數,不 throw。
 */
export function getClientIp(req: NextRequest): string {
  const xff = req.headers.get("x-forwarded-for");
  if (xff) return xff.split(",")[0].trim();
  return req.headers.get("x-real-ip") ?? "";
}

/**
 * 解析或生成 request id,讓 BFF log、backend log 同 rid 串聯。
 * - 上游(ingress)若帶 X-Request-ID → 沿用
 * - 否則生成 `bff-{uuid}`
 *
 * 注意:本 helper 必須與 `logger(req)` 行為一致,確保兩邊使用同一個 rid。
 */
export function getRequestId(req: NextRequest): string {
  return req.headers.get("x-request-id") ?? `bff-${randomUUID()}`;
}

interface AuthContext {
  session: Session;
  requestId: string;
  clientIp: string;
}

type Handler<TReturn> = (req: NextRequest, ctx: AuthContext) => Promise<TReturn>;

export interface WithAuthOptions {
  /**
   * 跳過 sliding window 的 touchSession 呼叫。
   *
   * 預設 false(每次成功請求都 touch)。
   * 僅限於「handler 內已主動 destroySession 或將要清 cookies」的場景使用,例如 logout —
   * 此時 touch 已被刪的 session 沒意義,且寫 fresh cookies 會與 handler 自己的 clear cookies 衝突。
   */
  skipTouch?: boolean;
}

export function withAuth<TReturn>(
  handler: Handler<TReturn>,
  opts: WithAuthOptions = {},
) {
  return async (req: NextRequest): Promise<NextResponse> => {
    try {
      const session = await requireSession(req);
      if (isMutating(req.method)) verifyCsrf(req, session);
      const result = await handler(req, {
        session,
        requestId: getRequestId(req),
        clientIp:  getClientIp(req),
      });
      const response = result instanceof NextResponse ? result : NextResponse.json(result);

      // Sliding window:在 handler 成功完成後寫入,失敗 fail-soft 不影響 response
      if (!opts.skipTouch) {
        try {
          const { cookies } = await touchSession(session.id);
          for (const c of cookies) {
            response.cookies.set(c.name, c.value, c.options);
          }
        } catch (e) {
          logger(req).warn("touchSession failed; sliding window skipped for this request", {
            err: e,
            sid: session.id.slice(0, 4) + "***",
          });
        }
      }
      return response;
    } catch (e) {
      return writeError(e);
    }
  };
}

function isMutating(method: string): boolean {
  return ["POST", "PUT", "PATCH", "DELETE"].includes(method.toUpperCase());
}
```

#### withAuth 的 sliding window 整合

每個成功通過 `requireSession` + `verifyCsrf` 的請求,在 handler 跑完後 wrapper 會自動:

1. 呼叫 [`touchSession(session.id)`](./06-session.md#介面) → 延長 Redis TTL + 取得結構化 cookies
2. 用 `response.cookies.set(name, value, options)` 寫入 NextResponse(Next.js 會合併屬性,不會疊兩條 `Set-Cookie`)
3. 失敗(Redis timeout / session 被別人刪)→ `log.warn` 不阻斷 response;sliding 對本次失效,下次請求再嘗試

**業務 handler 完全不需感知 sliding window**;helper 內處理橫切關注。

#### skipTouch 的使用時機

| 場景 | skipTouch | 理由 |
|------|-----------|------|
| 一般 mutating / read endpoint | `false`(預設) | 每次成功使用都該延展 session |
| `POST /api/auth/logout` | `true` | handler 內 `destroySession` 後,再 touch 已刪 key 是 no-op,但會寫出 fresh cookies 與 logout 的 clear cookies 衝突 |
| handler 主動 throw(任何原因) | (不適用)| 已進 catch path,touch 不會執行 |

#### Touch 失敗為何 fail-soft 而非 fail-hard

- **業務語意**:request 主體已成功(backend 已正確處理),sliding 失敗純粹是「session 過期時間沒延長」 — 對使用者本次操作零影響
- **可恢復**:下次請求的 wrapper 仍會嘗試 touch,只要某次 Redis 恢復即可重新延展
- **fail-hard 的代價**:Redis 短暫抖動會把已成功的請求變成 5xx,前端要做補償重試 / UI 提示,放大故障半徑

> 例外:若 `touchSession` 因「session 已被刪」而 throw,fail-soft 仍正確 —— 下次該 user 的 cookie 帶不到有效 session,自然走 `requireSession` 的 401 路徑進入重登,不需要立即報錯。

### withAuth 使用範例

一般 endpoint(自動 sliding):

```ts
// app/api/example/route.ts
import { withAuth } from "@/lib/route-helpers";

export const POST = withAuth(async (req, { session, requestId, clientIp }) => {
  const body = Body.parse(await req.json());
  return proxyWithJwt(session.id, {
    method: "POST",
    path: "/api/v1/example",
    body,
    requestId,         // ← 與 logger rid 對齊
    forwardedFor: clientIp,
  });
});
```

Logout(關閉 sliding,handler 自行控制 clear cookies):

```ts
// app/api/auth/logout/route.ts
import { withAuth } from "@/lib/route-helpers";
import { destroySession } from "@/lib/session";

export const POST = withAuth(
  async (req, { session }) => {
    // ... 呼叫 backend logout,失敗也清自家 session
    const { clearCookies } = await destroySession(session.id);
    const res = new NextResponse(null, { status: 204 });
    for (const c of clearCookies) res.headers.append("Set-Cookie", c);
    return res;
  },
  { skipTouch: true },
);
```

### 不走 withAuth 的 handler

Login / Register / Health 等 endpoint **建立** 或 **不需要** Session,自然無法用 `withAuth`(它前置要求 session 存在)。這類 handler 維持手寫 try/catch + `writeError` 模式。

Register 範例(login 同模板,差別只在 backend path 與 body 多 `role` — 詳見 [bff-auth-spec.md Register Role 透傳契約](../bff-auth-spec.md#role-透傳契約)):

```ts
// app/api/auth/register/route.ts
import { NextRequest, NextResponse } from "next/server";
import { z } from "zod";
import { proxy } from "@/lib/bff";
import { createSession } from "@/lib/session";
import { readVisitorCookie } from "@/lib/visitor";
import { writeError, ApiErrors } from "@/lib/error";
import { logger } from "@/lib/logger";
import { getRequestId, getClientIp } from "@/lib/route-helpers";

export const runtime = "nodejs";

const Body = z.object({
  email:    z.string().email(),
  password: z.string().min(8).max(128),
  role:     z.literal("customer"),  // agent 不開放公開註冊
});

export async function POST(req: NextRequest) {
  const log = logger(req);
  const requestId = getRequestId(req);
  try {
    const json = await req.json().catch(() => null);
    const parsed = Body.safeParse(json);
    if (!parsed.success) throw ApiErrors.validationFailed(parsed.error.flatten());

    // role 一起送 backend(login 只送 email + password,register 多一個 role)
    const backendRes = await proxy<{
      user: { id: string; email: string; role: "customer" | "agent" };
      access_token: string;
      refresh_token: string;
    }>({
      method: "POST",
      path:   "/api/v1/auth/register",
      body:   parsed.data,                  // { email, password, role }
      forwardedFor: getClientIp(req),
      requestId,
    });

    // Session.role 以 backend 回傳為準(權威值),不直接信任 request body
    const { session, setCookies } = await createSession({
      userId:       backendRes.user.id,
      email:        backendRes.user.email,
      role:         backendRes.user.role,
      accessToken:  backendRes.access_token,
      refreshToken: backendRes.refresh_token,
    });

    // 訪客升級註冊 → 觸發 link-visitor(失敗不擋 register)
    const visitor = readVisitorCookie(req);
    if (visitor) {
      // 略 — 細節見 bff-auth-spec link-visitor 子流程
    }

    const res = new NextResponse(
      JSON.stringify({ user: { id: session.userId, email: session.email, role: session.role } }),
      { status: 200, headers: { "Content-Type": "application/json" } },
    );
    for (const c of setCookies) res.headers.append("Set-Cookie", c);
    return res;
  } catch (e) {
    if (e instanceof Error) log.warn("register failed", { err: e.message });
    return writeError(e);
  }
}
```

要點:

| 細節 | 為何 |
|------|------|
| **不**用 `withAuth` | Session 尚未存在,`requireSession` 必失敗 |
| **不**驗 CSRF | 同上,Session 內的 csrfToken 還沒發 |
| `role` 必須整段透傳 | backend 才是授權決定者;zod 的 `z.literal("customer")` 只是第一道防線 |
| Session.role 取 backend response | backend 可能依政策覆寫(audit / role mapping 等) |
| Link-visitor 失敗吃掉,不影響 register | best-effort,UX 不該因連動操作失敗回滾主動作 |

### 為什麼不用 Next.js Middleware

Next.js 的 `middleware.ts` 跑在 Edge runtime，**用不了 ioredis**（需要 Node.js runtime）。Edge middleware 適合做 routing-level 決策（redirect、rewrite），不適合 session 查詢。本專案的「auth + csrf」必須在 Route Handler 內進行。

---

## 驗證：用 `zod`

所有 request body 必須過 schema 驗證，不要直接信任 `await req.json()`：

```ts
const Body = z.object({
  email: z.string().email(),
  password: z.string().min(8).max(128),
});

const parsed = Body.safeParse(json);
if (!parsed.success) throw ApiErrors.validationFailed(parsed.error.flatten());
```

`error.flatten()` 回出每個欄位的錯誤，前端可直接顯示在對應欄位旁。

### Query params

```ts
const Params = z.object({ page: z.coerce.number().int().min(1).default(1) });
const params = Params.parse(Object.fromEntries(req.nextUrl.searchParams));
```

---

## Response 規範

### 成功

```ts
return NextResponse.json({ /* typed data */ });             // 200
return new NextResponse(null, { status: 204 });             // 204 No Content
```

### 錯誤

一律 throw `ApiError` → `writeError` 處理（見 [03-error](./03-error.md)）。

### Set-Cookie

```ts
return new NextResponse(JSON.stringify(data), {
  status: 200,
  headers: { "Set-Cookie": setCookie, "Content-Type": "application/json" },
});
```

> 不能用 `NextResponse.json(...)` 同時設 cookie + 改 header — Next.js 對 `Set-Cookie` 的 header 處理有微妙差異，明確構造 `NextResponse` 最穩。

---

## 守則

| 守則 | 理由 |
|------|------|
| 一律 try/catch + `writeError`，不直接拋出 | 避免裸 500 暴露 stack |
| 一律 zod 驗 body | 不該信任 client 輸入 |
| 業務邏輯不寫在 handler 內，呼叫 `lib/` 模組 | handler 只負責 transport 層 |
| 不要在 handler 內讀 `process.env` | 走 `serverEnv` |
| 一律 `export const runtime = "nodejs"` | 防止誤切 Edge,且 reviewer 一眼可辨 |
| Mutation 一律走 Route Handler,**不用** React 19 Server Actions | BFF 的 auth / CSRF / proxy 是中心化的;Server Actions 會繞過 `apiFetch`+`X-CSRF-Token` 路徑,造成兩套驗證並存 |
| 所有需要 session 的 endpoint 必走 `withAuth`(不要手寫 `requireSession`) | 確保 sliding window 一律觸發;手寫 = 漏 touch = session 永遠不延展 |
| 只有 `POST /api/auth/logout` 需傳 `{ skipTouch: true }` | 其他情況 sliding 永遠該開;若新增需要 opt-out 的 endpoint,先回頭評估設計是否合理 |
| 不要 mix Server Component data fetching 與 Route Handler | 兩者用途不同：SC 用於頁面 SSR，handler 用於 mutating action |

---

## 既有 endpoint 對照

| 路由 | 規格來源 | 用途 |
|------|----------|------|
| `GET /api/health` | [05-redis.md](./05-redis.md#健康檢查) | 健康檢查;ping Redis;不走 `withAuth` |
| `POST /api/auth/login` | [bff-auth-spec.md](../bff-auth-spec.md#route-handler-細節) | 登入(含 link-visitor) |
| `POST /api/auth/register` | [bff-auth-spec.md](../bff-auth-spec.md#route-handler-細節) | 註冊(含 link-visitor;同 login 流程) |
| `POST /api/auth/logout` | [bff-auth-spec.md](../bff-auth-spec.md#route-handler-細節) | 登出 + family revocation |
| `POST /api/chat/ws-ticket` | [ws-ticket-spec.md](../ws-ticket-spec.md) | 簽發 WS upgrade ticket |
| `POST /api/client-errors` | [11-logging.md](./11-logging.md#appapiclient-errorsroutets) | 收 browser 端錯誤回報(無 CSRF;需 rate-limit) |

---

## 測試策略

| 對象 | 方式 |
|------|------|
| Route Handler 整合 | 直接 `import { POST } from "./route"` 後 call 傳入 mock `NextRequest`；mock 掉 `lib/session` / `lib/bff` 等 |
| `withAuth` helper | 缺 session → 401;CSRF 不符 → 403;正常路徑 → handler 被呼叫且 ctx 含 session/requestId/clientIp |
| `withAuth` sliding | handler 成功 → `touchSession` 被呼叫 1 次 + response 含 `helpzy.sid` / `helpzy.csrf` 兩條 set-cookie;`opts.skipTouch=true` → `touchSession` 不被呼叫 |
| `withAuth` touch fail-soft | `touchSession` throw → response status / body 不變,log 出現 1 條 warn,response 不含 sliding cookies |
| `withAuth` handler throw | touchSession 不被呼叫(catch 前);response 為 writeError 輸出 |
| `getClientIp` | X-Forwarded-For 多 IP → 取第一個 trim;退回 X-Real-IP;都無 → 空字串 |
| `getRequestId` | 上游帶 X-Request-ID → 沿用;缺則生成 `bff-{uuid}`(長度 > 4) |
| zod 驗證 | 各種無效 body 都回 `validation_failed` 且含欄位細節 |

### Test util：建造 NextRequest

```ts
// __tests__/util.ts
export function makeRequest(opts: {
  method: string;
  url?: string;
  cookies?: Record<string, string>;
  headers?: Record<string, string>;
  body?: unknown;
}): NextRequest {
  const url = opts.url ?? "http://localhost/api/x";
  const headers = new Headers(opts.headers);
  if (opts.cookies) {
    headers.set(
      "cookie",
      Object.entries(opts.cookies).map(([k, v]) => `${k}=${v}`).join("; "),
    );
  }
  return new NextRequest(url, {
    method: opts.method,
    headers,
    body: opts.body !== undefined ? JSON.stringify(opts.body) : undefined,
  });
}
```

---

## 相關文件

- [03-error.md](./03-error.md) — `writeError` / `ApiError`
- [06-session.md](./06-session.md) — `requireSession`
- [07-csrf.md](./07-csrf.md) — `verifyCsrf`
- [08-bff-proxy.md](./08-bff-proxy.md) — `proxyWithJwt`
- [12-testing.md](./12-testing.md) — Route Handler test 工具
