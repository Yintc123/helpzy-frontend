# 15 — WS Ticket Helper（`lib/ws-ticket.ts`）

## 目的

BFF 端向 Go Backend 換取 WebSocket upgrade ticket 的 helper：

- **已登入**：經 `proxyWithJwt` 注入 access JWT,呼叫 `POST /api/v1/auth/ws-ticket`
- **匿名訪客**：經 `proxy` 透傳 `helpzy.vid` cookie,呼叫 `POST /api/v1/anonymous/ws-ticket`

> 為何 WS 走 ticket 模式而不是直接過 BFF 代理,見 [decisions/websocket-ticket-pattern.md](../../decisions/websocket-ticket-pattern.md)。完整 ticket 流程與 Route Handler 細節在 [ws-ticket-spec.md](../ws-ticket-spec.md);本檔只規範 helper 介面與行為。

---

## 介面

```ts
// lib/ws-ticket.ts
import "server-only";

export type WSOrigin = "customer" | "agent";

export interface WSTicket {
  ticket: string;        // 43 字元 base64url,30 秒、單次、僅能升 WS
  expiresIn: number;     // 秒
}

/**
 * 已登入身分的 ws-ticket。
 *
 * 內部使用 lib/bff#proxyWithJwt:
 *   1. 從 Session 取 access JWT(必要時觸發 refresh + Redis 分散鎖)
 *   2. 注入 Authorization: Bearer <access>
 *   3. 透傳 X-Forwarded-For 與 X-Request-ID
 *
 * Caller 必須先 requireSession() 並 verifyCsrf();本 helper 不重複驗。
 */
export async function issueAuthWSTicket(opts: {
  sessionId: string;
  origin: WSOrigin;
  clientIp: string;
  /** 與 Route Handler logger(req) 對齊的 rid;見 lib/route-helpers#getRequestId */
  requestId?: string;
}): Promise<WSTicket>;

/**
 * 匿名訪客身分的 ws-ticket。
 *
 * 內部使用 lib/bff#proxy(無 JWT):
 *   1. 透傳 Cookie: helpzy.vid=<cookieValue> 給 backend(由 backend 同 secret 驗章)
 *   2. 透傳 X-Forwarded-For 與 X-Request-ID
 *
 * Caller 必須先 ensureVisitor() 並 verifyCsrfStateless();本 helper 不重複驗。
 */
export async function issueAnonymousWSTicket(opts: {
  /** lib/visitor#readVisitorCookie 或 ensureVisitor 拿到的 `id.sig` 原始字串 */
  visitorCookieValue: string;
  origin: WSOrigin;
  clientIp: string;
  /** 與 Route Handler logger(req) 對齊的 rid;見 lib/route-helpers#getRequestId */
  requestId?: string;
}): Promise<WSTicket>;
```

---

## 內部行為

### `issueAuthWSTicket`

```ts
import { proxyWithJwt } from "@/lib/bff";

export async function issueAuthWSTicket(opts: {
  sessionId: string;
  origin: WSOrigin;
  clientIp: string;
  requestId?: string;
}): Promise<WSTicket> {
  return proxyWithJwt<WSTicket, { origin: WSOrigin }>(opts.sessionId, {
    method: "POST",
    path: "/api/v1/auth/ws-ticket",
    body: { origin: opts.origin },
    forwardedFor: opts.clientIp,
    requestId: opts.requestId,
  });
}
```

### `issueAnonymousWSTicket`

```ts
import { proxy } from "@/lib/bff";

export async function issueAnonymousWSTicket(opts: {
  visitorCookieValue: string;
  origin: WSOrigin;
  clientIp: string;
  requestId?: string;
}): Promise<WSTicket> {
  return proxy<WSTicket, { origin: WSOrigin }>({
    method: "POST",
    path: "/api/v1/anonymous/ws-ticket",
    body: { origin: opts.origin },
    forwardedFor: opts.clientIp,
    requestId: opts.requestId,
    headers: {
      // 透傳簽好的 visitor cookie;backend 用同 VISITOR_COOKIE_SECRET 驗章
      Cookie: `helpzy.vid=${opts.visitorCookieValue}`,
    },
  });
}
```

> Backend 從 Cookie header 解析 `helpzy.vid`、用同 secret 驗 HMAC、取出 vid 當對話歸屬;BFF 不需要也不該把 visitor id 透過 body 傳。

---

## 為何分兩個函式

| 議題 | 抉擇 | 理由 |
|------|------|------|
| Auth / Anonymous 是否共用入口 | 拆兩個 | Backend 端點不同、需要的 header 完全不同(JWT vs Cookie);共用會塞一堆 `if (mode === ...)` |
| Anonymous 透傳整個 cookie 還是只送 vid | 整個 cookie(含 sig) | Backend 必須驗章才能信任;送 raw vid 等於 BFF 替 backend 做驗證,違反「backend 為單一驗證權威」 |
| Caller 是否要傳 visitor cookie 還是 helper 自己讀 req | Caller 傳 | Helper 純函式好測;Route Handler 已透過 `ensureVisitor` 拿到 identity |

---

## IP Fingerprint Binding

[bff-auth-spec.md#websocket-例外路徑](../bff-auth-spec.md#websocket-例外路徑) 的安全分析提到「可選 IP fingerprint binding」。本節給出明確決策:

| 議題 | 抉擇 | 理由 |
|------|------|------|
| 是否預設啟用 | **預設 ON** | Ticket 雖然 30s 單次,仍是 bearer 憑證;綁 IP 能擋下「跨網域複製 ticket」的 replay |
| 由誰執行 binding | **Backend 執行** | Issue 時把 client IP 寫進 ticket Redis value;Consume 時(WS upgrade)校驗;BFF 端無資料持久化負擔 |
| BFF 端責任 | **誠實透傳 `X-Forwarded-For`** | 用 `forwardedFor` 欄位,值由 Route Handler 從 request header / Vercel `request.ip` 取得 |
| 失誤模式 | Mobile network NAT 切換 / VPN 切換期間 issue 與 consume IP 不同 | Backend 回 401 `ticket_expired`(統一 code);前端重新申請新 ticket |

### Route Handler 取 IP 的慣例

```ts
import { headers } from "next/headers";

function clientIp(req: NextRequest): string {
  // 優先順序:Vercel-Forwarded-For > X-Forwarded-For > X-Real-IP > req.ip(Next.js 內建)
  return req.headers.get("x-forwarded-for")?.split(",")[0].trim()
      ?? req.headers.get("x-real-ip")
      ?? (req as any).ip
      ?? "0.0.0.0";
}
```

> `"0.0.0.0"` 是 fallback,backend 看到會記 `warn` 但仍發 ticket(避免 reverse proxy 配置錯導致全站不能用 WS)。是否將 fallback 升級為 reject,屬 deploy 環境議題。

### 守則(補)

| 守則 | 理由 |
|------|------|
| Helper 不額外驗 IP | Backend 是驗證權威;helper 純粹透傳 |
| `clientIp` 取**第一個** XFF entry | 多層 proxy 時最左邊是 originating client(假設 trusted proxy 鏈) |
| 不在 log 寫完整 IP | 視為 PII;`redact` 應遮蔽(可寫 `/24` 前綴用於聚合) |

> Backend 的 ticket Redis schema 與 IP 校驗邏輯詳見 [backend/foundation/15-auth-mechanism.md](../../../../backend/docs/specs/foundation/15-auth-mechanism.md)。

---

## 錯誤映射

由 `lib/bff` 的 `proxy` / `proxyWithJwt` 已透過 [`mapBackendError`](./03-error.md#backend-錯誤--bff-錯誤的映射) 統一處理,本 helper 不必再 catch。常見 backend kind:

| Backend kind | BFF kind | 何時發生 |
|--------------|----------|---------|
| `invalid_visitor` | `invalid_visitor` | Anonymous 模式 cookie 簽章對不上 backend(secret 漂移 / 竄改);前端應清 vid 後重試 |
| `session_revoked` / `token_reused` | `session_revoked` | Auth 模式 session 已被撤銷 |
| `origin_role_mismatch` | `origin_role_mismatch` | 已登入 session.role ≠ origin(理論上 Route Handler 已預擋 — 此處為 defense in depth 的 backend 兜底,絕不依賴 BFF 預擋過。詳見 [decisions/ws-ticket-authz-defense-in-depth.md](../../decisions/ws-ticket-authz-defense-in-depth.md)) |
| `invalid_origin` | `bad_request` | body 不是 customer / agent |

Route Handler 收到 `invalid_visitor` 時可呼叫 `clearVisitorCookies(req)` 主動清舊 cookie(req 用於判斷 csrf ownership);詳見 [14-visitor.md](./14-visitor.md#backend-回-invalid_visitor-時的恢復)。

---

## 守則

| 守則 | 理由 |
|------|------|
| `import "server-only"` 必加 | 含 backend 端點與透傳邏輯,不可進 client bundle |
| 不在 helper 內讀 `req` | 純函式好測,context 由 Route Handler 解析後傳入 |
| 不在 helper 內驗 Session / CSRF | 那是 Route Handler 的責任,職責分離 |
| **不在 helper 內判 role × origin** | 那是 Route Handler(BFF 層 defense in depth)+ backend 雙層的責任;helper 純粹是 transport |
| Ticket **不寫 log** | 30s TTL 也是憑證;最多 log `ticket.slice(0,8)+"***"`(redact 已涵蓋) |
| Anonymous 模式必透傳 cookie sig | 不可只送 vid;backend 是驗章權威 |
| Timeout 沿用 `BFF_PROXY_TIMEOUT_MS` | 不另設;ticket 端點延遲遠低於一般 proxy |

---

## 測試策略

| 對象 | 方式 |
|------|------|
| `issueAuthWSTicket` 正常 | mock `proxyWithJwt` 回 `{ticket, expiresIn}` → 斷言 body / path / forwardedFor |
| `issueAuthWSTicket` access 即將過期 | 與 `proxyWithJwt` 整合測:Session 內 access 剩餘 < threshold → 自動 refresh → 用新 access 呼叫 backend |
| `issueAuthWSTicket` backend 401 `session_revoked` | throw `ApiError("session_revoked", 401)`;Session 已由 `lib/bff` 清除 |
| `issueAnonymousWSTicket` 正常 | mock `proxy`(無 JWT)→ Header 含 `Cookie: helpzy.vid=...`、body 含 `origin`、forwardedFor 傳遞 |
| `issueAnonymousWSTicket` backend 401 `invalid_visitor` | throw `ApiError("invalid_visitor", 401)`(由 mapBackendError);Route Handler 上層應呼叫 `clearVisitorCookies(req)` 後讓 client 重試 |
| `issueAnonymousWSTicket` 訪客請 agent origin | backend 回 403 `origin_role_mismatch` → throw `ApiError("origin_role_mismatch", 403)`(Route Handler 上層應在 authn 層先擋,此情境不該到達 helper) |
| Route Handler role × origin 矩陣 | 4 種已登入組合(2 role × 2 origin)+ 2 種訪客(2 origin):mismatch 應在 BFF 層 throw `originRoleMismatch` / `unauthorized`,正常組合應呼叫到對應 helper。詳見 [ws-ticket-spec.md Role × Origin 完整矩陣](../ws-ticket-spec.md#role--origin-完整矩陣) |
| Ticket 不出現在任何 log | grep 確認;或用 logger spy 斷言 |

工具:`msw` 攔截 backend fetch。

---

## 相關文件

- [ws-ticket-spec.md](../ws-ticket-spec.md) — Route Handler + Browser 端流程
- [14-visitor.md](./14-visitor.md) — `ensureVisitor` / `clearVisitorCookies`、cookieValue 來源
- [decisions/ws-ticket-authz-defense-in-depth.md](../../decisions/ws-ticket-authz-defense-in-depth.md) — 為何 role × origin 雙層擋(BFF 預擋 + Backend 兜底)
- [08-bff-proxy.md](./08-bff-proxy.md) — `proxy` / `proxyWithJwt` 底層
- [03-error.md](./03-error.md) — `mapBackendError`
- [decisions/websocket-ticket-pattern.md](../../decisions/websocket-ticket-pattern.md) — 為何採 ticket 模式
- [backend/foundation/15-auth-mechanism.md](../../../../backend/docs/specs/foundation/15-auth-mechanism.md) — Backend ticket Redis schema
