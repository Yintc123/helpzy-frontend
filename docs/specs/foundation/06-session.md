# 06 — Session（`lib/session.ts`）

## 目的

BFF 端的 Session 管理：

- 建立、讀取、刪除 Session（Redis 為單一真相）
- 寫 / 清除 Session Cookie
- 持有 Backend JWT 與 CSRF Token 副本

> 跨服務契約見 [bff-auth-spec.md](../bff-auth-spec.md)。本文件規範 server-side 實作細節。

---

## Session 結構

```ts
// lib/session.ts
import "server-only";

export interface Session {
  id: string;
  userId: string;
  email: string;
  role: "customer" | "agent";

  // Backend 發行的 token pair（兩個都不外洩給 browser）
  accessToken: string;   // JWT，1 天 TTL，轉發給 backend 用
  refreshToken: string;  // opaque，30 天 TTL，BFF 用來換新 access

  // CSRF token 副本（驗證時與 Header 比對）
  csrfToken: string;

  // 觀測用 — 登入時寫入,不再更新。
  // 「session 還剩多久過期」由 Redis TTL 唯一決定,以 `redis.ttl(key)` 查詢;
  // 不要在 Session struct 內存任何「過期時間」欄位,避免與 Redis TTL 分歧。
  createdAt: number;     // Unix ms
}
```

`role` 提早載入避免每次都要解析 JWT；登入時由 backend response 的 `user.role` 取出。`accessToken` 與 `refreshToken` 一同存放,refresh 時必須**原子更新兩者**(見 [08-bff-proxy.md](./08-bff-proxy.md))。

---

## Cookie 規格

| 屬性 | 值 |
|------|----|
| 名稱 | `helpzy.sid` |
| HttpOnly | `true` |
| Secure | `serverEnv.NODE_ENV === "production"` |
| SameSite | `Lax` |
| Path | `/` |
| MaxAge | `serverEnv.SESSION_TTL_SECONDS`（預設 2592000 = 30 天，對齊 backend `JWT_REFRESH_TTL`） |

> **Sliding window**：每次成功代理請求都重設 Redis TTL 與 Set-Cookie MaxAge。閒置超過 TTL 才需重登,持續使用則自動延展。實作見下方 `touchSession`。
>
> **「是否過期」由 Redis TTL 唯一決定**;Session struct 內**不存任何過期時間欄位**,避免與 Redis TTL 分歧。詳見 [decisions/session-ttl-source-of-truth.md](../../decisions/session-ttl-source-of-truth.md)。

Cookie 內容是 **Session ID 本身 + HMAC 簽章**（防 client 端竄改）：

```
helpzy.sid = base64url(sessionId) + "." + base64url(hmacSHA256(sessionId, SESSION_SECRET))
```

### 為什麼簽章

純 random 32-byte session ID 已不可猜，但簽章能：

- 早期攔截「明顯偽造」的 cookie（不必查 Redis）
- 在 secret 輪換時讓舊 session 立即失效（簽章對不上）

---

## 介面

```ts
// lib/session.ts

/**
 * 從 Request 讀取 Session（驗簽 → 查 Redis）。
 * 找不到 / 過期 / 簽章錯誤皆回 null（不拋錯，由 caller 決定 401 或重導）。
 */
export async function getSession(req: NextRequest): Promise<Session | null>;

/**
 * 以 Session ID 直接查 Redis(不經 cookie 驗簽)。
 *
 * 用途:已知 sessionId 的 server-side 呼叫鏈,例如:
 *   - `lib/bff#proxyWithJwt`(caller 已 requireSession 取得 session.id)
 *   - refresh 流程持鎖後重讀以拿到 holder 寫入的新 token
 *
 * 找不到 / 過期 → null;不會 throw。
 */
export async function getSessionById(sessionId: string): Promise<Session | null>;

/**
 * 要求 Session 必須存在。失敗即 throw ApiErrors.unauthorized()。
 * Route Handler 進入點常用。
 */
export async function requireSession(req: NextRequest): Promise<Session>;

/**
 * 建立新 Session（登入成功後呼叫）。
 * 寫 Redis、回傳 Session 物件與兩個 Set-Cookie 字串（helpzy.sid + helpzy.csrf）。
 *
 * helpzy.csrf 會覆蓋任何既有(visitor 時期的)csrf cookie — 這是預期行為,
 * 使用者正從 visitor 軌道切到 session 軌道,session 取得 csrf 擁有權。
 * 詳見 decisions/csrf-cookie-ownership.md。
 */
export async function createSession(input: {
  userId: string;
  email: string;
  role: "customer" | "agent";
  accessToken: string;
  refreshToken: string;
}): Promise<{ session: Session; setCookies: string[] }>;

/**
 * 原子更新 access + refresh token（BFF 主動 refresh 後呼叫）。
 * 兩者必須一起寫,否則下次 refresh 會用到舊 refresh token,觸發 backend reuse detection。
 */
export async function updateTokens(
  sessionId: string,
  accessToken: string,
  refreshToken: string,
): Promise<void>;

/**
 * 結構化 cookie 寫入指令。caller 用 `NextResponse.cookies.set(name, value, options)` 落地。
 *
 * 為何不回 raw Set-Cookie 字串:
 *   1. NextResponse.cookies.set 對重複 name 會「合併屬性 + 覆蓋值」,raw 字串 append 會疊兩條
 *   2. 屬性表(httpOnly / secure / sameSite ...)結構化後測試容易斷言
 *   3. 與 lib/visitor 的 cookie 寫入慣例一致
 */
export interface SlidingCookie {
  name: string;
  value: string;
  options: {
    httpOnly: boolean;
    secure: boolean;
    sameSite: "lax";
    path: "/";
    maxAge: number;
  };
}

/**
 * 延長 Session TTL（sliding window）。由 `withAuth` 在 handler 成功後自動呼叫;
 * 業務 handler 無需感知。
 *
 *   - Redis EXPIRE bff:session:{id} SESSION_TTL_SECONDS
 *   - 回傳 helpzy.sid + helpzy.csrf 兩條 SlidingCookie,maxAge 已重置
 *
 * 注意:**只動 Redis TTL**。Session struct 內沒有過期時間欄位,Redis TTL 是唯一真相。
 * 詳見 decisions/session-ttl-source-of-truth.md。
 *
 * 失敗策略(fail-soft):
 *   - Redis 暫時不通 / Session 已被刪 → throw,由 caller(withAuth)catch + log warn,
 *     **不影響 response status 與 body**(sliding 暫時失效,使用者下次請求再嘗試)
 *   - 不可在 touchSession 內 try/catch 吞錯,讓 caller 統一決策
 */
export async function touchSession(
  sessionId: string,
): Promise<{ cookies: SlidingCookie[] }>;

/**
 * 刪除 Session（登出）。
 * 只負責清除 sid 與 Redis key,**不清 helpzy.csrf** 也不發新 csrf。
 *
 * Caller 必須根據是否有 visitor cookie 自行決定 csrf 處理:
 *   - 有 vid → 發新 visitor csrf 取代原 session csrf(讓訪客模式延續可用)
 *   - 無 vid → 清 helpzy.csrf
 *
 * 為何不在這裡一手處理 csrf:`helpzy.csrf` cookie 由 active 軌道擁有,
 * destroySession 只負責 session 軌道的退場,csrf 的下一個擁有者(visitor 或無)
 * 由 caller 看 vid 狀態決定。詳見 decisions/csrf-cookie-ownership.md。
 */
export async function destroySession(sessionId: string): Promise<{ clearCookies: string[] }>;

/**
 * 生成清除 helpzy.sid cookie 的 Set-Cookie 字串(純函式,無 I/O)。
 *
 * 用途:
 *   - destroySession 內部使用(其 clearCookies 已包含此字串)
 *   - Route Handler 偵測「sid cookie 殘留但 getSession 回 null」(Redis miss /
 *     HMAC 簽章不符)時,主動於 response 附上;避免下次請求又進入相同 stale 分支。
 *     詳見 14-visitor.md「並存的生命週期狀態機」與 ws-ticket-spec.md 骨架。
 */
export function sidClearCookie(): string;
```

---

## 實作要點

### 1. Session ID 產生

```ts
import { randomBytes } from "node:crypto";
const id = randomBytes(32).toString("base64url"); // 43 字元
```

### 2. Cookie 簽章 / 驗章

```ts
import { createHmac, timingSafeEqual } from "node:crypto";
import { serverEnv } from "@/lib/env.server";

function sign(id: string): string {
  const sig = createHmac("sha256", serverEnv.SESSION_SECRET).update(id).digest("base64url");
  return `${id}.${sig}`;
}

function verify(value: string): string | null {
  const [id, sig] = value.split(".");
  if (!id || !sig) return null;
  const expected = createHmac("sha256", serverEnv.SESSION_SECRET).update(id).digest("base64url");
  const a = Buffer.from(sig);
  const b = Buffer.from(expected);
  if (a.length !== b.length) return null;
  return timingSafeEqual(a, b) ? id : null;
}
```

> 用 `timingSafeEqual` 防 timing attack。

### 3. Redis 存取

```ts
const key = (id: string) => `bff:session:${id}`;

async function readSession(id: string): Promise<Session | null> {
  const raw = await withRedisTimeout(redis.get(key(id)));
  if (!raw) return null;
  return JSON.parse(raw) as Session;
  // Redis 還能 GET 到就代表 TTL 未到 — 由 Redis 為單一過期真相。
  // 詳見 decisions/session-ttl-source-of-truth.md
}

// public 介面:exposed for proxyWithJwt / refresh 等已知 id 的呼叫鏈
export const getSessionById = readSession;

async function writeSession(s: Session): Promise<void> {
  await withRedisTimeout(
    redis.set(key(s.id), JSON.stringify(s), "EX", serverEnv.SESSION_TTL_SECONDS),
  );
}
```

### 4. CSRF Token 由 `lib/csrf.ts` 產生並寫入 Session（見 [07-csrf](./07-csrf.md)）

`createSession` 內呼叫：

```ts
const csrfToken = generateCsrfToken();
const session: Session = { ...rest, csrfToken, ... };
await writeSession(session);

// 兩個 Cookie：HttpOnly 的 session + non-HttpOnly 的 CSRF
// 回傳陣列讓 caller 用 NextResponse.headers.append("Set-Cookie", ...) 各寫一條
return {
  session,
  setCookies: [
    sessionCookie(sign(session.id)),
    csrfCookie(csrfToken, ttlSec),
  ],
};
```

CSRF Cookie 屬於 non-HttpOnly（讓 browser JS 能讀並送進 Header）；詳見 [07-csrf.md](./07-csrf.md)。

> **不要**把多個 Set-Cookie 用 `, ` 接成單一字串塞進 header — Next.js / Node `http` 對重複 header 的處理 inconsistent,某些版本會把整串當成一個 cookie。永遠分別 `append`。

---

## Route Handler 用法

### 一般受保護端點

```ts
import { requireSession } from "@/lib/session";

export async function GET(req: NextRequest) {
  try {
    const session = await requireSession(req);
    // ...session.userId / session.jwt
  } catch (e) {
    return writeError(e);
  }
}
```

### 登入

```ts
export async function POST(req: NextRequest) {
  const { email, password } = await req.json();
  // Backend 回 { user: { id, email, role }, access_token, refresh_token }
  const backendRes = await proxy<{
    user: { id: string; email: string; role: "customer" | "agent" };
    access_token: string;
    refresh_token: string;
  }>({
    method: "POST",
    path: "/api/v1/auth/login",
    body: { email, password },
  });

  const { session, setCookies } = await createSession({
    userId: backendRes.user.id,
    email: backendRes.user.email,
    role: backendRes.user.role,
    accessToken: backendRes.access_token,
    refreshToken: backendRes.refresh_token,
  });

  const res = new NextResponse(
    JSON.stringify({ user: { id: session.userId, email: session.email, role: session.role } }),
    { status: 200, headers: { "Content-Type": "application/json" } },
  );
  for (const c of setCookies) res.headers.append("Set-Cookie", c);
  return res;
}
```

> Response body 不含 CSRF token — 它在 `helpzy.csrf` cookie 內,前端從 cookie 讀取後送進 `X-CSRF-Token` Header。

### 登出

`destroySession` 只清 sid。csrf cookie 的後續處理由 caller 依 vid 是否存在決定 — 詳見 [decisions/csrf-cookie-ownership.md](../../decisions/csrf-cookie-ownership.md)。

```ts
import { readVisitorCookie } from "@/lib/visitor";
import { csrfCookie, clearCsrfCookie, generateCsrfToken } from "@/lib/csrf";
import { serverEnv } from "@/lib/env.server";

export async function POST(req: NextRequest) {
  const session = await requireSession(req);
  verifyCsrf(req, session);

  // 呼叫 backend logout 觸發 family revocation + refresh 撤銷
  // 即使 backend 失敗也要清自家 Session,避免本地殘留
  try {
    await proxy({
      method: "POST",
      path: "/api/v1/auth/logout",
      body: { refresh_token: session.refreshToken },
      headers: { Authorization: `Bearer ${session.accessToken}` },
    });
  } catch (e) {
    logger().warn("backend logout failed; clearing local session anyway", { err: e });
  }

  const { clearCookies } = await destroySession(session.id);  // 只清 sid

  // CSRF cookie 擁有權交接:
  //   - vid 還在 → 發新 visitor csrf 接手(讓訪客模式延續可用)
  //   - vid 不在 → 清 csrf
  const visitor = readVisitorCookie(req);
  const csrfHandling = visitor
    ? [csrfCookie(generateCsrfToken(), serverEnv.VISITOR_TTL_SECONDS)]
    : [clearCsrfCookie()];

  const res = new NextResponse(null, { status: 204 });
  for (const c of [...clearCookies, ...csrfHandling]) {
    res.headers.append("Set-Cookie", c);
  }
  return res;
}
```

---

## 守則

| 守則 | 理由 |
|------|------|
| `getSession` 找不到一律回 `null`，不拋錯 | 讓 caller 決定要 401、重導或忽略 |
| `requireSession` 失敗拋 `ApiErrors.unauthorized()` | 配合 `writeError` 統一輸出 |
| 不在 Session 中存「非 BFF 必要」資訊 | Session value 越小越好，反序列化開銷低 |
| 不在 `lib/session.ts` 內處理 CSRF 驗證 | 職責分離；CSRF 驗證歸 `lib/csrf.ts` |
| Session 內 `accessToken` / `refreshToken` **只**在 BFF 內使用 | 任何 response body 不得包含此欄位 |
| `updateTokens` 必須原子寫入 access + refresh | 只寫一邊會在下次 refresh 時觸發 backend reuse detection |
| Refresh 失敗 → 立即 `destroySession` | Session 已死,留著只會反覆失敗 |
| Session struct **不存任何過期時間欄位** | Redis TTL 為單一真相;若在 struct 內存 `expiresAt` 之類欄位,會與 sliding 後的 Redis TTL 分歧、誤導 caller。詳見 [decisions/session-ttl-source-of-truth.md](../../decisions/session-ttl-source-of-truth.md) |
| 想查 session 剩餘時間 → `redis.ttl(\`bff:session:${id}\`)` | 不可從 Session 物件推算 — 沒有可推算的欄位,設計上強制走 Redis |

---

## 測試策略

| 對象 | 方式 |
|------|------|
| `sign` / `verify` | round-trip、簽章被竄改、空字串、密鑰不同 |
| `createSession` | 寫 Redis 成功、setCookies 含 helpzy.sid (HttpOnly) + helpzy.csrf (non-HttpOnly),production 兩者皆 Secure |
| `getSession` | Cookie 缺 / 簽章錯 / Redis miss(含 TTL 過期 → Redis 自動 DEL) → null;正常 → Session |
| `getSessionById` | 未知 id / Redis miss(含 TTL 過期) → null;正常 → Session(不經 cookie 驗簽) |
| `getSessionById` sliding 不變式 | 寫 Session 後 `redis.expire` 拉到 60 天;經過 `createdAt + SESSION_TTL_SECONDS` 時刻後仍能讀到 Session(驗證 Redis TTL 為單一真相,Session struct 內無過期欄位可誤判) |
| `requireSession` | 缺 → throw ApiErrors.unauthorized |
| `updateTokens` | access + refresh 兩個欄位同時更新;讀回 Session 兩者皆為新值 |
| `touchSession` | Redis TTL 被重設;回傳 2 條 SlidingCookie(`helpzy.sid` HttpOnly、`helpzy.csrf` non-HttpOnly),`options.maxAge === SESSION_TTL_SECONDS`;Redis 失敗 → throw(由 withAuth 接 + fail-soft) |
| `destroySession` | Redis key 被刪;`clearCookies` 只含 `helpzy.sid=; Max-Age=0`(不含 csrf 處理) |
| Logout handler csrf swap(vid 在) | Response Set-Cookie 含 sid clear + 新發 `helpzy.csrf=<43字元>; Max-Age=2592000`(非 0) |
| Logout handler csrf swap(vid 不在) | Response Set-Cookie 含 sid clear + `helpzy.csrf=; Max-Age=0` |

工具：`ioredis-mock` + 自寫 `NextRequest` 工廠（直接組 `{ headers: { cookie: "..." } }`）。

---

## 相關文件

- [bff-auth-spec.md](../bff-auth-spec.md) — 跨服務契約
- [07-csrf.md](./07-csrf.md) — CSRF 與 Session 綁定
- [08-bff-proxy.md](./08-bff-proxy.md) — Session.jwt 的使用
- [05-redis.md](./05-redis.md) — Redis client
- [decisions/session-ttl-source-of-truth.md](../../decisions/session-ttl-source-of-truth.md) — 為何 Redis TTL 是過期的單一真相
