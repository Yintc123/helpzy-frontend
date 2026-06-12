# WebSocket Ticket 規格書

> 規範 **Browser ↔ BFF ↔ Go Backend** 之間取得 WebSocket 升級票（ticket）的流程。
>
> Backend 端 ticket 規格與 Redis schema 見 [backend/foundation/15-auth.md#websocket-ticket](../../../backend/docs/specs/foundation/15-auth.md#websocket-ticket短期一次性升級票)。
> 前端 chat UI 與 WS 使用方式見 [chat-spec.md](./chat-spec.md)。

---

## 概覽

`POST /api/chat/ws-ticket` 在 BFF 端**自動分流**：

| Request 帶的 Cookie | BFF 動作 | Backend 端點 |
|--------------------|---------|-------------|
| `helpzy.sid`（已登入） | 取 JWT、走 auth | `POST /api/v1/auth/ws-ticket` |
| 只有 `helpzy.vid`（訪客） | 透傳 visitor cookie | `POST /api/v1/anonymous/ws-ticket` |
| 兩者皆無 | BFF 先自簽 `helpzy.vid` Set-Cookie，再走訪客流程 | 同上 |
| 兩者皆有 | **優先用 sid**（已登入優先） | `POST /api/v1/auth/ws-ticket` |

### 流程：已登入

```
Browser              Next.js BFF                 Redis            Go Backend
  │                       │                        │                    │
  │ 1. POST /api/chat/ws-ticket                    │                    │
  │ Cookie: helpzy.sid     │                       │                    │
  │ X-CSRF-Token: ...      │                       │                    │
  │ { origin: "customer" } │                       │                    │
  │───────────────────────►│                       │                    │
  │                        │ 2. GET session:{id}   │                    │
  │                        │──────────────────────►│                    │
  │                        │   { jwt, csrfToken }  │                    │
  │                        │◄──────────────────────│                    │
  │                        │ 3. 驗 Session + CSRF + JWT 注入             │
  │                        │ 4. POST /api/v1/auth/ws-ticket             │
  │                        │───────────────────────────────────────────►│
  │                        │   5. { ticket, expires_in }                │
  │                        │◄───────────────────────────────────────────│
  │ 6. { ticket, expiresIn}│                       │                    │
  │◄───────────────────────│                       │                    │
  │                                                                     │
  │ 7. WSS /api/v1/ws/customer?ticket=...&conversation_id=...           │
  │────────────────────────────────────────────────────────────────────►│
  │                                                                     │
  │              8. Backend Consume + 驗 family + Upgrade               │
  │◄────────────────────────────────────────────────────────────────────│
```

### 流程：匿名訪客

```
Browser              Next.js BFF                                   Go Backend
  │                       │                                              │
  │ 1. POST /api/chat/ws-ticket                                          │
  │ Cookie: helpzy.vid （若缺，BFF 自簽並 Set-Cookie 回應）                │
  │ X-CSRF-Token: ...     │                                              │
  │ { origin: "customer" }│                                              │
  │──────────────────────►│                                              │
  │                       │ 2. 驗 visitor cookie HMAC + CSRF              │
  │                       │ 3. POST /api/v1/anonymous/ws-ticket           │
  │                       │    Cookie: helpzy.vid（透傳）                  │
  │                       │ ─────────────────────────────────────────────►│
  │                       │   4. { ticket, expires_in }                  │
  │                       │ ◄─────────────────────────────────────────────│
  │ 5. { ticket, expiresIn} （若新發 visitor 也帶 Set-Cookie）             │
  │◄──────────────────────│                                              │
  │                                                                      │
  │ 6. WSS /api/v1/ws/customer?ticket=...&conversation_id=...            │
  │─────────────────────────────────────────────────────────────────────►│
```

**核心不變式**：
- 瀏覽器拿到的 ticket 都是 30 秒、單次、僅能升 WS 的 opaque token
- 已登入：長期 JWT 仍留在 Redis
- 訪客：沒有 server side state，靠 cookie 自驗

---

## Browser ↔ BFF 契約

### `POST /api/chat/ws-ticket`

| 屬性 | 值 |
|------|----|
| Auth | Session Cookie **或** Visitor Cookie（自動分流），都需 CSRF |
| Method | POST |
| Path | `/api/chat/ws-ticket` |

**Request body：**

```ts
{
  "origin": "customer" | "agent"
}
```

**Response 200：**

```ts
{
  "ticket": string,      // 43 字元 base64url
  "expiresIn": number    // 秒，預設 30
}
```

> 若 BFF 在本次 request 自簽了新的 visitor cookie，Response 會同時帶 `Set-Cookie: helpzy.vid=...`。

**錯誤回應：**

| 情況 | HTTP | body `kind` | Client 處置 |
|------|------|-------------|------------|
| Session 不存在 / 過期且無 visitor cookie 且 BFF 無法自簽 | 401 | `unauthorized` | 跳登入 |
| 訪客模式:visitor cookie 簽章不符 | 401 | `invalid_visitor` | 清 vid cookie + 重試一輪(由 BFF 自簽新 vid) |
| CSRF Token 不符 | 403 | `csrf_invalid` | 提示重新整理 |
| `origin` 與身分不符(例:訪客申請 `agent`) | 403 | `origin_role_mismatch` | Agent 端跳登入 / 顧客端視為 fatal |
| Backend session 已撤銷(僅登入模式) | 401 | `session_revoked` | BFF 已清 Session;跳登入 |
| Backend 無回應 | 502 | `upstream_unavailable` | backoff 重試 |

---

## BFF Route Handler

### 檔案位置

```
app/
└── api/
    └── chat/
        └── ws-ticket/
            └── route.ts        # POST /api/chat/ws-ticket
lib/
├── ws-ticket.ts                # 與 backend 溝通的 helper
└── bff.ts                      # 既有，proxy 至 backend
```

### `lib/ws-ticket.ts`

提供兩個函式 — `issueAuthWSTicket`（已登入,經 `proxyWithJwt` 注入 JWT）與 `issueAnonymousWSTicket`（訪客,經 `proxy` 透傳 visitor cookie）。介面、實作要點、測試策略見 [foundation/15-ws-ticket.md](./foundation/15-ws-ticket.md)。

### `lib/visitor.ts`

`ensureVisitor`（讀取或自簽 + 同步配對 stateless CSRF cookie）/ `clearVisitorCookies`（清除恢復路徑）等介面見 [foundation/14-visitor.md](./foundation/14-visitor.md)。

### `app/api/chat/ws-ticket/route.ts` 骨架

```ts
import { NextRequest, NextResponse } from "next/server";
import { z } from "zod";
import { getSession, sidClearCookie } from "@/lib/session";
import { verifyCsrf, verifyCsrfStateless } from "@/lib/csrf";
import { ensureVisitor } from "@/lib/visitor";
import { issueAuthWSTicket, issueAnonymousWSTicket } from "@/lib/ws-ticket";
import { getClientIp, getRequestId } from "@/lib/route-helpers";
import { writeError, ApiErrors } from "@/lib/error";

export const runtime = "nodejs";

const Body = z.object({ origin: z.enum(["customer", "agent"]) });

export async function POST(req: NextRequest) {
  // —— Stale sid 偵測 ——
  // 「sid cookie 存在 + getSession 回 null」代表 Redis miss(過期被 evict / manual delete)
  // 或 HMAC 簽章不符(secret 漂移 / 竄改)。此時走訪客路徑,但任何 response 都要附上
  // helpzy.sid=; Max-Age=0 清除殘 cookie,避免下次請求又重複進入相同 stale 分支。
  // 詳見 14-visitor.md「並存的生命週期狀態機」(Expired sid + Active vid 分支)。
  let needSidClear = req.cookies.has("helpzy.sid");
  const decorate = <T extends NextResponse>(res: T): T => {
    if (needSidClear) res.headers.append("Set-Cookie", sidClearCookie());
    return res;
  };

  try {
    // 1. Body 驗證 — 欄位錯誤回 validationFailed 以便前端定位
    const json = await req.json().catch(() => null);
    const body = Body.safeParse(json);
    if (!body.success) throw ApiErrors.validationFailed(body.error.flatten());
    const { origin } = body.data;

    // 2. 共用 transport 欄位:rid 對齊 logger、clientIp 給 backend fingerprint
    const requestId = getRequestId(req);
    const clientIp  = getClientIp(req);

    // 3. 已登入優先
    const session = await getSession(req);
    if (session) {
      needSidClear = false; // sid 活著,不必清(decorate 之後也不會 append)
      verifyCsrf(req, session);

      // Authz (defense in depth):role 必須等於 origin
      // 詳見 decisions/ws-ticket-authz-defense-in-depth.md
      if (session.role !== origin) {
        throw ApiErrors.originRoleMismatch();
      }

      const ticket = await issueAuthWSTicket({
        sessionId: session.id,
        origin,
        clientIp,
        requestId,
      });
      return NextResponse.json(ticket);
    }

    // 4. Authn:訪客(無 session)不能進 agent 軌道(必須登入)
    //    throw 後由 outer catch + decorate 統一處理 stale-sid 清除
    if (origin === "agent") throw ApiErrors.unauthorized();

    // 5. 匿名訪客路徑:ensureVisitor 自動處理「缺 / 簽錯則新簽」並配對 stateless csrf
    const { identity, setCookies } = ensureVisitor(req);
    verifyCsrfStateless(req); // cookie vs header double-submit

    const ticket = await issueAnonymousWSTicket({
      visitorCookieValue: identity.cookieValue,
      origin,
      clientIp,
      requestId,
    });

    const res = NextResponse.json(ticket);
    for (const c of setCookies) res.headers.append("Set-Cookie", c);
    return decorate(res);
  } catch (e) {
    return decorate(writeError(e));
  }
}
```

> Backend 回 `invalid_visitor` 時的 cookie 清除恢復路徑見 [foundation/14-visitor.md#backend-回-invalid_visitor-時的恢復](./foundation/14-visitor.md#backend-回-invalid_visitor-時的恢復)。

### 為什麼 CSRF 需要兩個變體

| 模式 | CSRF Token 來源 | 驗證對象 |
|------|---------------|---------|
| 已登入 | `session.csrfToken`（Redis 內） | 與 `X-CSRF-Token` 比對 |
| 訪客 | non-HttpOnly cookie `helpzy.csrf`，自證明 | double-submit：cookie 與 header 必須相符 |

訪客沒有 session，無法走 Synchronizer Token Pattern。退而用 **double-submit cookie**：BFF 在第一次 Set-Cookie visitor 時也 set 一個 non-HttpOnly 的 `helpzy.csrf`；client 從 cookie 讀後送 header，BFF 驗 cookie 與 header 一致即可。雖然不及 Session-bound 強，但配合 SameSite=Lax 足以擋一般 CSRF。

> `verifyCsrfStateless(req)` 的細節在 [foundation/07-csrf.md](./foundation/07-csrf.md#訪客模式double-submit) 規範（將需更新）。

### 設計守則

| 守則 | 理由 |
|------|------|
| **不在 BFF 端快取 ticket** | 單次消費；快取會破壞「重連必須重新申請」的安全模型 |
| **不在 response 帶 JWT、Session 內容、CSRF Token** | 維持「JWT 不外洩」與「ticket 只能升 WS」 |
| **`session.role === body.origin` 由 BFF 與 Backend 雙層擋**(defense in depth) | BFF 預擋:UX 快、defense in depth;Backend 兜底:絕不依賴 BFF。任何規則變動同 PR 改兩邊。詳見 [decisions/ws-ticket-authz-defense-in-depth.md](../decisions/ws-ticket-authz-defense-in-depth.md) |
| **Client IP / Request ID 一律走 `lib/route-helpers`** | 統一解析邏輯,避免每個 handler 各自重寫 X-Forwarded-For 解析造成漂移 |
| **Stale sid 必清**:`req.cookies.has("helpzy.sid")` 且 `getSession` 回 null → 任何 response(成功 / 錯誤)都附 `sidClearCookie()` | 不清會讓下次請求又走進同樣的 Redis miss / HMAC 不符分支,徒增延遲與 log 噪音;用 `decorate` closure 統一 try / catch 兩條路徑,避免漏寫。詳見 [14-visitor.md 並存的生命週期狀態機](./foundation/14-visitor.md#並存的生命週期狀態機) |
| **Ticket 不寫 log** | 即使 30s TTL，log 落地仍是攻擊面；最多 log 長度與 hash 前 8 字元 |

### Role × Origin 完整矩陣

`session.role` 與 `body.origin` 不匹配時的 BFF / Backend 處理:

| 身分 | `session.role` | `body.origin` | BFF | Backend | Frontend 收到 |
|------|---------------|---------------|-----|---------|--------------|
| 會員 | `customer` | `customer` | 透傳 | issue ticket | 200 + ticket |
| 會員 | `customer` | `agent` | **預擋 403** | 不被呼叫 | 403 `origin_role_mismatch` |
| 客服 | `agent` | `customer` | **預擋 403** | 不被呼叫 | 403 `origin_role_mismatch` |
| 客服 | `agent` | `agent` | 透傳 | issue ticket | 200 + ticket |
| 訪客 | — | `customer` | 走 anonymous | issue anonymous ticket | 200 + ticket |
| 訪客 | — | `agent` | **預擋 401**(authn 層) | 不被呼叫 | 401 `unauthorized` |

> Backend **仍須**對「BFF 不被呼叫」的 row 維持規則(假設請求繞過 BFF 直連 backend 也要擋下)。BFF 預擋只讓正常路徑提早失敗,不替代 backend 的權威檢查。

---

## Browser 端使用方式

```ts
// lib/chat/connect.ts
import { apiFetch } from "@/lib/api";
import { env } from "@/lib/env";

interface TicketRes { ticket: string; expiresIn: number }

async function connectChat(conversationId: string, origin: WSOrigin) {
  // 1. 申請 ticket(apiFetch 自動帶 CSRF + credentials,錯誤已包成 ApiError)
  const { ticket } = await apiFetch<TicketRes, { origin: WSOrigin }>(
    "/chat/ws-ticket",
    { method: "POST", body: { origin } },
  );

  // 2. 直連 backend
  const path = origin === "agent" ? "/api/v1/ws/agent" : "/api/v1/ws/customer";
  const url = new URL(`${env.NEXT_PUBLIC_WS_URL}${path}`);
  url.searchParams.set("ticket", ticket);
  url.searchParams.set("conversation_id", conversationId);

  return new WebSocket(url.toString());
}
```

### 重連策略

斷線後**必須**重新申請 ticket，不可重用：

```ts
import { env } from "@/lib/env";
import { isApiError } from "@/lib/error";

async function reconnectWithBackoff(conversationId: string, origin: WSOrigin) {
  for (let attempt = 0; attempt < env.NEXT_PUBLIC_CHAT_MAX_RETRY; attempt++) {
    await sleep(backoff(attempt));
    try {
      return await connectChat(conversationId, origin);
    } catch (e) {
      // ticket / session 已不可恢復 → 直接彈回登入,不再重試
      if (isApiError(e) && (
        e.kind === "session_revoked" ||
        e.kind === "origin_role_mismatch" ||
        e.kind === "ticket_origin_mismatch"
      )) throw e;
      // invalid_visitor → 上層應清 vid 後重試一輪(見「錯誤與邊界處理」)
      // 其他(網路、5xx)→ backoff 再試
    }
  }
  throw new Error("max retries");
}

// backoff 從 env 起點線性 → 指數成長，cap 在 _RECONNECT_MAX_MS
function backoff(attempt: number): number {
  const base = env.NEXT_PUBLIC_CHAT_RECONNECT_INITIAL_MS;
  const cap  = env.NEXT_PUBLIC_CHAT_RECONNECT_MAX_MS;
  return Math.min(base * Math.pow(2, attempt), cap);
}
```

---

## 環境變數

| 變數 | 必填 | 預設 | 說明 |
|------|------|------|------|
| `NEXT_PUBLIC_WS_URL` | ✓ | — | Backend WS 對外位址（例：`wss://api.helpzy.example`）；前端要能讀，故 `NEXT_PUBLIC_` |
| `BACKEND_URL` | ✓ | — | BFF 內部呼叫 backend 的 base URL（沿用 [bff-auth-spec](./bff-auth-spec.md)） |

> **為什麼 WS URL 與 REST URL 可以不同？** 
> 多數部署架構下 BFF 走 internal network、WS 走 public edge；分開兩個變數讓 routing 更清楚。

---

## 測試策略

### `lib/ws-ticket.ts`（Vitest）

| 案例 | mock backend | 預期 |
|------|--------------|------|
| 正常 issue | 200 `{ticket, expires_in}` | 回 `{ticket, expiresIn}` |
| backend 401 | 401 `{kind: "session_revoked"}` | throw with kind |
| backend 503 | 503 | throw upstream |

### `app/api/chat/ws-ticket/route.ts`（Vitest + Next.js Route Handler Test）

| 案例 | 預期 |
|------|------|
| 無 cookie | 401 `unauthorized` |
| 有 cookie、CSRF 不符 | 403 `csrf_invalid` |
| body `origin = "admin"` | 400 `bad_request` |
| body `origin = "customer"`、ws-ticket helper 回 ok | 200 `{ticket, expiresIn}` |
| ws-ticket helper throw `session_revoked` | 401 `session_revoked` |
| 回應 body 不含 JWT、Session 內容、CSRF Token | （assertion） |
| **Stale sid:有 `helpzy.sid` cookie + `getSession` mock 回 null + visitor 路徑成功** | 200 + response Set-Cookie 含 `helpzy.sid=; Max-Age=0` 與新 vid/csrf;**不可漏清** |
| **Stale sid:有 `helpzy.sid` cookie + `getSession` mock 回 null + origin=`agent`** | 401 `unauthorized` + response Set-Cookie 仍含 `helpzy.sid=; Max-Age=0`(錯誤路徑也清) |
| **Active session(`getSession` 回非 null)+ 有 `helpzy.sid` cookie** | 200 + response **不含** `helpzy.sid=; Max-Age=0`(needSidClear 應被翻成 false) |

### E2E（Playwright，視需要）

1. 登入取 session
2. 呼叫 `/api/chat/ws-ticket` 取 ticket
3. WS 連 backend → 收到 WS open
4. 同一 ticket 再 WS 連一次 → 預期被拒（單次消費）

---

## 與其他規格的關聯

| 規格 | 關聯 |
|------|------|
| [bff-auth-spec.md](./bff-auth-spec.md) | Session、CSRF、proxy JWT 的基礎 |
| [chat-spec.md](./chat-spec.md) | 使用 ticket 後的 WS 訊息互動 |
| [backend/foundation/15-auth.md](../../../backend/docs/specs/foundation/15-auth.md) | Backend ticket Redis schema 與 Consume 流程 |
| [backend/api-spec.md](../../../backend/docs/specs/api-spec.md) | `/api/v1/auth/ws-ticket` 端點 |

---

## 相關決策

- [WebSocket Ticket Pattern](../decisions/websocket-ticket-pattern.md)
