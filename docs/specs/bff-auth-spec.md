# BFF 驗證架構規格書

> Backend ↔ Frontend 的 token 結構契約（access JWT payload、refresh token rotation、family revocation、reuse detection）由 [backend/jwt-auth-spec.md](../../../backend/docs/specs/jwt-auth-spec.md) 與 [backend/features/auth-feature-spec.md](../../../backend/docs/specs/features/auth-feature-spec.md) 規範；本文件規範 **Browser ↔ BFF** 那一段，以及 BFF 如何代理 backend、如何持有 backend 發行的 token pair。

## 概覽

```
Browser ──(Session Cookie + CSRF Token)──► Next.js BFF ──(Access JWT)──► Go Backend
                                                │
                                              Redis
                              (Session value：access JWT + refresh token + CSRF)
```

瀏覽器與 Next.js BFF 之間使用 **Session + CSRF Token** 驗證；  
Next.js BFF 與 Go Backend 之間使用 backend 發行的 **access JWT** 驗證。  
Access JWT 與 refresh token 一同存於 Redis 內的 Session value：

- **Access JWT**（1 天 TTL）：每次代理請求時取出，附於 `Authorization: Bearer` Header
- **Refresh token**（30 天 TTL，opaque）：access 即將過期時 BFF 主動呼叫 backend `/auth/refresh` 換新對

**瀏覽器永遠不會拿到任何 backend token**；瀏覽器只持有不透明的 Session ID。

---

## 架構說明

### 層級職責

| 層級 | 職責 |
|------|------|
| Browser | 持有 Session Cookie；在每個 mutating request 附上 CSRF Token |
| Next.js BFF (Route Handlers) | Session 管理、CSRF 驗證、從 Redis 取出 access JWT、JWT 即將過期時主動 refresh、將請求代理至 Go Backend |
| Redis | 儲存 Session value（含 access + refresh token + CSRF token）；Session ID 為 key |
| Go Backend | 簽發 / 驗證 access JWT、refresh token rotation、family revocation；唯一持有 `JWT_SECRET` |

### 為何這樣設計

- **Session 取代 token 暴露給瀏覽器**：JWT 若存在 localStorage 容易遭 XSS 竊取；refresh token 更不該外洩給瀏覽器。Session 讓兩個 token 完全留在伺服器,瀏覽器只持有不透明的 Session ID。
- **CSRF Token**：Session Cookie 是 HttpOnly,瀏覽器自動帶入,因此需要 CSRF Token 防範跨站請求偽造。
- **BFF → Backend 用 backend 發行的 JWT**：服務間通訊使用 backend 的 access JWT,Backend 只需驗證簽章 + family revocation 檢查,保持其 stateless 設計。
- **Refresh 由 BFF 主動觸發**：browser 不需要也不該知道 refresh token 的存在；BFF 在每次代理請求前檢查 access 剩餘時間,需要時自動 rotate 後再轉發。**Browser 完全感知不到 refresh 行為**。

---

## Session 規格

### Session Cookie

| 屬性 | 值 |
|------|----|
| 名稱 | `helpzy.sid` |
| 內容 | `base64url(sessionId).base64url(hmac)` — HMAC-SHA256 簽章防止竄改 |
| HttpOnly | `true` |
| Secure | `true`（production） |
| SameSite | `Lax` |
| Path | `/` |
| MaxAge | 2592000(30 天) — 與 backend `JWT_REFRESH_TTL` 對齊 |

> Cookie 採 sliding window：每次成功代理請求重設 Redis TTL 與 Set-Cookie MaxAge。閒置超過 30 天才需要重新登入。

### Session 儲存內容

```ts
interface Session {
  id: string;
  userId: string;
  email: string;
  role: "customer" | "agent";

  // Backend 發行的 token pair（兩個都不外洩給瀏覽器）
  accessToken: string;   // JWT，1 天 TTL
  refreshToken: string;  // opaque，30 天 TTL

  // CSRF token 副本(驗證時與 Header 比對)
  csrfToken: string;

  createdAt: number;     // Unix ms,登入時寫入(觀測用,不參與閘門判定)
  // 注意:Session struct 內**不存任何過期時間欄位**。
  // 「session 還剩多久過期」由 Redis TTL 唯一決定;需要查詢時用 redis.ttl(key)。
  // 詳見 decisions/session-ttl-source-of-truth.md
}
```

### Session Store：Redis

| Redis Key | Value 格式 | TTL |
|-----------|-----------|-----|
| `bff:session:{sessionId}` | JSON(Session 結構) | 2592000 秒(30 天,sliding) |

**存取流程：**
1. 登入時：BFF 呼叫 backend `/auth/login` → 取得 `{user, access_token, refresh_token}` → 產生 Session ID + CSRF token → 寫入 Redis
2. 每次 API 請求：BFF 從 Cookie 取得 Session ID → 至 Redis 取出 Session → 檢查 access JWT 剩餘時間 → 必要時 refresh → 附 `Authorization: Bearer <access>` 至 backend
3. 登出時：BFF 呼叫 backend `/auth/logout`(帶 access + refresh)觸發 family revocation → 從 Redis 刪除 Session

**開發環境**：Docker 啟動本地 Redis(`docker compose up`)  
**正式環境**：託管 Redis(如 AWS ElastiCache、Upstash)

---

## CSRF Token 規格

### 採用模式：Synchronizer Token Pattern + Cookie 傳遞

1. 登入成功後,BFF 產生一組隨機的 CSRF Token,寫入 Session value
2. BFF **同時 Set 一個 non-HttpOnly cookie `helpzy.csrf`**,讓瀏覽器 JS 能讀到
3. 前端每次發送 mutating request(POST / PUT / DELETE / PATCH)時,從 cookie 讀出 token 放進 `X-CSRF-Token` Header
4. BFF 比對 Header 中的 CSRF Token 與 Session 內的副本(`timingSafeEqual`)

> **為何 CSRF cookie 不是 HttpOnly**：Synchronizer Token Pattern 需要 JS 讀取後送進 Header,這是設計而非漏洞。詳見 [foundation/07-csrf.md](./foundation/07-csrf.md#為什麼-csrf-cookie-是-non-httponly)。

### Token 規格

| 屬性 | 值 |
|------|----|
| 長度 | 32 bytes(`base64url` 編碼後 43 字元) |
| 演算法 | `crypto.randomBytes(32)` |
| Cookie 名稱 | `helpzy.csrf`(non-HttpOnly、SameSite=Lax、Secure(prod)) |
| Header 名稱 | `X-CSRF-Token` |
| 有效期 | 與 Session 同步 |

### 哪些請求需要附 CSRF Token

| Method | 需要 CSRF Token |
|--------|----------------|
| GET / HEAD / OPTIONS | 否 |
| POST / PUT / PATCH / DELETE | **是** |

訪客模式(未登入但有 visitor cookie)無 Session,改採 **double-submit cookie**:cookie 中的 `helpzy.csrf` 與 Header 必須相符。詳見 [foundation/07-csrf.md](./foundation/07-csrf.md#4-訪客模式double-submit-cookie)。

---

## Token 規格（BFF ↔ Go Backend）

> 完整 token 設計（payload 欄位、簽章演算法、family 機制）見 [backend/jwt-auth-spec.md](../../../backend/docs/specs/jwt-auth-spec.md)。本節只整理 BFF 必須遵守的關鍵事實。

### Access JWT

| 屬性 | 值 |
|------|----|
| 演算法 | HS256 |
| Secret | `JWT_SECRET`(僅 Backend 持有,BFF 不需設定) |
| TTL | 86400 秒(1 天,backend `JWT_ACCESS_TTL`) |
| Header | `Authorization: Bearer <token>` |
| Payload 關鍵欄位 | `sub`(user ID)、`role`、`fid`(family ID)、`iat`(簽發時間)、`exp`(到期時間) |

BFF 不驗章(那是 backend 的責任),但會解析 `exp` 判斷是否要 refresh。

### Refresh Token

| 屬性 | 值 |
|------|----|
| 格式 | 32-byte 隨機,base64url 編碼(opaque,無 payload) |
| TTL | 2592000 秒(30 天,backend `JWT_REFRESH_TTL`) |
| Rotation | **每次 refresh 後新舊都換**,舊 token 進入 reuse detection 觀察區 |

### Refresh 策略

BFF 在每次代理請求時檢查 access JWT 剩餘 lifetime 比例(用 JWT 自身 `iat` / `exp` 算,不需 env):

- 剩餘 **≥ 5% lifetime**:直接使用現有 access
- 剩餘 **< 5% lifetime**:呼叫 backend `POST /api/v1/auth/refresh` 換新對 → 同時寫回 Session 的 `accessToken` 與 `refreshToken` → 再轉發原請求

> 為何用相對比例而非絕對 threshold:詳見 [decisions/jwt-refresh-relative-ratio.md](../decisions/jwt-refresh-relative-ratio.md)。Backend `JWT_ACCESS_TTL` 任何變更 BFF 自動跟上,無跨服務 env 耦合。

**關鍵不變式**:

| 規則 | 後果 |
|------|------|
| Refresh 後**新舊 refresh token 都必須寫回 Session**(原子) | 若只寫新 access,下次 refresh 會帶舊 refresh,backend 觸發 reuse detection → 整個 family 撤銷 → 使用者被迫重登 |
| 同一 session 內的 refresh 必須序列化 | 並發 refresh 同樣會被 backend 判定為 reuse |
| Refresh 失敗(backend 401) → BFF 必須清除 Session 並回 `session_revoked` | Session 已死,留著也沒用 |

並發保護細節見 [foundation/08-bff-proxy.md#refresh-的並發保護](./foundation/08-bff-proxy.md#refresh-的並發保護)。

### 為何 refresh 不暴露給瀏覽器

| 設計 | 理由 |
|------|------|
| Refresh token 完全留在 BFF | XSS 拿不到 — 即使 access JWT 在記憶體中,也無法續命超過 1 天 |
| BFF 自動 refresh,browser 無感 | 不需要 client 端寫 retry / refresh 邏輯,UX 也不會在 token 過期那一秒卡頓 |
| 不對 browser 開 `/api/auth/refresh` 端點 | Browser 沒有 refresh token,即使開了也用不到 |

---

## 登入流程

```
Browser              Next.js BFF               Redis           Go Backend
  │                       │                      │                  │
  │ POST /api/auth/login  │                      │                  │
  │ { email, password }   │                      │                  │
  │──────────────────────►│                      │                  │
  │                       │  POST /api/v1/auth/login                │
  │                       │  { email, password }                    │
  │                       │─────────────────────────────────────────►
  │                       │                      │                  │
  │                       │ 200 { user: { id, email, role },        │
  │                       │       access_token, refresh_token }     │
  │                       │◄─────────────────────────────────────────
  │                       │                      │                  │
  │                       │ 1. 產生 Session ID   │                  │
  │                       │ 2. 產生 CSRF Token   │                  │
  │                       │                      │                  │
  │                       │ SET bff:session:{id} │                  │
  │                       │ { userId, email,     │                  │
  │                       │   role, accessToken, │                  │
  │                       │   refreshToken,      │                  │
  │                       │   csrfToken,         │                  │
  │                       │   createdAt }        │                  │
  │                       │ TTL: 2592000s        │                  │
  │                       │─────────────────────►│                  │
  │                       │       OK             │                  │
  │                       │◄─────────────────────│                  │
  │                       │                      │                  │
  │ 200 { user }          │                      │                  │
  │ Set-Cookie:           │                      │                  │
  │   helpzy.sid=...      │                      │                  │
  │   helpzy.csrf=...     │                      │                  │
  │◄──────────────────────│                      │                  │
```

> Response body 只含 `user` 資料;CSRF token 透過 `Set-Cookie: helpzy.csrf=...`(non-HttpOnly)傳遞,客戶端從 cookie 讀後自行送進 `X-CSRF-Token` Header。

---

## 一般 API 請求流程（含自動 refresh）

```
Browser              Next.js BFF               Redis           Go Backend
  │                       │                      │                  │
  │ POST /api/xxx         │                      │                  │
  │ Cookie: helpzy.sid=.. │                      │                  │
  │ X-CSRF-Token: ...     │                      │                  │
  │──────────────────────►│                      │                  │
  │                       │                      │                  │
  │                       │ GET bff:session:{id} │                  │
  │                       │─────────────────────►│                  │
  │                       │ { accessToken,       │                  │
  │                       │   refreshToken,      │                  │
  │                       │   csrfToken, ... }   │                  │
  │                       │◄─────────────────────│                  │
  │                       │                      │                  │
  │                       │ 1. 驗證 Session 存在 │                  │
  │                       │ 2. 驗證 CSRF Token   │                  │
  │                       │ 3. 解析 access.exp   │                  │
  │                       │    若 < threshold:   │                  │
  │                       │                      │                  │
  │                       │    POST /api/v1/auth/refresh            │
  │                       │    { refresh_token }                    │
  │                       │─────────────────────────────────────────►
  │                       │ 200 { access_token,                     │
  │                       │       refresh_token }(rotated)          │
  │                       │◄─────────────────────────────────────────
  │                       │                      │                  │
  │                       │    SET bff:session:{id}                 │
  │                       │    (新 access + 新 refresh,原子)        │
  │                       │─────────────────────►│                  │
  │                       │                      │                  │
  │                       │       POST /api/v1/xxx                  │
  │                       │       Authorization: Bearer <access>    │
  │                       │─────────────────────────────────────────►
  │                       │                      │                  │
  │                       │            200 { data }                 │
  │                       │◄─────────────────────────────────────────
  │                       │                      │                  │
  │                       │ EXPIRE bff:session:{id} 2592000         │
  │                       │ (sliding window)     │                  │
  │                       │─────────────────────►│                  │
  │                       │                      │                  │
  │ 200 { data }          │                      │                  │
  │ Set-Cookie: helpzy.sid=..; Max-Age=2592000   │                  │
  │◄──────────────────────│                      │                  │
```

> Refresh 失敗(backend 回 401 `token_reused` / `invalid_token`)→ BFF 立即 `DEL bff:session:{id}` + 清 Cookie + 回 `session_revoked`,使用者下次操作會被引導重登。

---

## 登出流程

```
Browser              Next.js BFF               Redis           Go Backend
  │                       │                      │                  │
  │ POST /api/auth/logout │                      │                  │
  │ Cookie: helpzy.sid=.. │                      │                  │
  │ X-CSRF-Token: ...     │                      │                  │
  │──────────────────────►│                      │                  │
  │                       │ GET bff:session:{id} │                  │
  │                       │─────────────────────►│                  │
  │                       │ { accessToken,       │                  │
  │                       │   refreshToken,      │                  │
  │                       │   csrfToken, ... }   │                  │
  │                       │◄─────────────────────│                  │
  │                       │                      │                  │
  │                       │ 1. 驗證 Session 存在 │                  │
  │                       │ 2. 驗證 CSRF Token   │                  │
  │                       │                      │                  │
  │                       │   POST /api/v1/auth/logout              │
  │                       │   Authorization: Bearer <access>        │
  │                       │   { refresh_token }                     │
  │                       │─────────────────────────────────────────►
  │                       │              200 / 204                  │
  │                       │◄─────────────────────────────────────────
  │                       │                      │                  │
  │                       │ DEL bff:session:{id} │                  │
  │                       │─────────────────────►│                  │
  │                       │         OK           │                  │
  │                       │◄─────────────────────│                  │
  │                       │                      │                  │
  │ 204                   │                      │                  │
  │ Set-Cookie:           │                      │                  │
  │   helpzy.sid=; Max-Age=0                     │                  │
  │   helpzy.csrf=; Max-Age=0                    │                  │
  │◄──────────────────────│                      │                  │
```

> Backend logout 同時撤銷 family(future access token 都失效)與當前 refresh token,確保萬一 Session 沒清乾淨也不留後門。

---

## Next.js Route Handlers 結構

```
app/
└── api/
    └── auth/
        ├── login/
        │   └── route.ts       # POST /api/auth/login
        ├── register/
        │   └── route.ts       # POST /api/auth/register
        └── logout/
            └── route.ts       # POST /api/auth/logout
    └── chat/
        └── ws-ticket/
            └── route.ts       # POST /api/chat/ws-ticket(見 ws-ticket-spec)
lib/
# ── server-only(import "server-only";Route Handler 內呼叫) ─────────
├── env.ts / env.server.ts    # 環境變數(env.server 含 secrets)
├── logger.ts                 # Pino logger + request-scoped child(見 11-logging.md)
├── redis.ts                  # Redis 連線 + withRedisTimeout
├── session.ts                # Session 建立、讀取、更新、刪除(見 06-session.md)
├── csrf.ts                   # CSRF Token 產生 / 驗證(Session + Visitor 雙軌道分流,見 07-csrf.md)
├── visitor.ts                # Visitor cookie HMAC 簽發 / 驗證(見 14-visitor.md)
├── refresh-lock.ts           # Redis 分散鎖,防並發 refresh 撞 reuse detection(見 08-bff-proxy.md)
├── bff.ts                    # Backend proxy + 自動 refresh(見 08-bff-proxy.md)
├── ws-ticket.ts              # issueAuthenticatedWSTicket / issueAnonymousWSTicket(見 15-ws-ticket.md)
├── route-helpers.ts          # withAuth / writeError 等 Route Handler 樣板(見 09-route-handler.md)
# ── browser-only(在 Client Component / Hook 內 import) ───────────
├── api.ts                    # apiFetch — Browser → BFF 唯一進出口(見 04-api-client.md)
├── csrf-cookie.ts            # readCsrfToken — 從 document.cookie 讀
# ── shared(無 "server-only" pragma;browser / server 皆可 import) ─
├── error.ts                  # ApiError / ApiErrors 工廠 / mapBackendError(見 03-error.md)
└── json.ts                   # safeJsonParse(失敗回 undefined,見 04-api-client.md)
```

> **沒有 `/api/auth/refresh` 路由**:refresh 由 BFF 在 proxy 時自動觸發,browser 不需要也不該知道這個動作。

### 對應 lib/session.ts 介面

```ts
// 從 NextRequest 取出 Session(驗簽 → 查 Redis)
getSession(req: NextRequest): Promise<Session | null>

// 以 sessionId 直接查 Redis(不經 cookie 驗簽);供 proxyWithJwt / refresh 呼叫鏈用
getSessionById(sessionId: string): Promise<Session | null>

// 要求 Session 必須存在;失敗 throw ApiErrors.unauthorized()
requireSession(req: NextRequest): Promise<Session>

// 登入後建立 Session
createSession(input: {
  userId: string; email: string; role: "customer" | "agent";
  accessToken: string; refreshToken: string;
}): Promise<{ session: Session; setCookies: string[] }>

// Refresh 後同時更新 access + refresh(原子)
updateTokens(sessionId: string, accessToken: string, refreshToken: string): Promise<void>

// 登出時刪除
destroySession(sessionId: string): Promise<{ clearCookies: string[] }>

// 每次成功代理請求後延長 Redis TTL(sliding window)
touchSession(sessionId: string): Promise<{ refreshCookies: string[] }>
```

詳見 [foundation/06-session.md](./foundation/06-session.md)。

---

## Route Handler 細節

本節是 `POST /api/auth/login` 與 `POST /api/auth/logout` 的 single-source 規格。樣板與 helper 慣例見 [foundation/09-route-handler.md](./foundation/09-route-handler.md);錯誤映射見 [foundation/03-error.md](./foundation/03-error.md)。

### `POST /api/auth/login`

#### Request

```http
POST /api/auth/login
Content-Type: application/json

{
  "email":    "user@example.com",
  "password": "min8chars"
}
```

| 條件 | 規則 |
|------|------|
| Cookie | 可選 `helpzy.vid`(訪客升級登入時帶上,觸發 link-visitor) |
| CSRF | **登入端點不驗 CSRF**。原因:使用者尚未登入,Session 不存在;CSRF Token 在登入成功後才發放。Lax cookie 已足夠擋下跨站偽造的 POST(瀏覽器跨站 POST 不會帶 cookie) |
| Body zod | `email: z.string().email()`、`password: z.string().min(8).max(128)` |

#### 處理流程

1. zod 驗 body → 不過 `throw ApiErrors.validationFailed(error.flatten())`
2. `proxy<{ user, access_token, refresh_token }>` 呼叫 backend `POST /api/v1/auth/login`(透傳 `forwardedFor` 與 `requestId`)
3. Backend 回 200 → `createSession({...})` 建立 Redis 條目並拿到 `setCookies`
4. **若 request 帶有合法 `helpzy.vid`** → 觸發 [Link-Visitor 子流程](#link-visitor-子流程)(失敗不擋登入)
5. 回 200 + 兩條 Set-Cookie(`helpzy.sid` + `helpzy.csrf`);vid cookie 不動(預設保留)

#### Link-Visitor 子流程

登入 / 註冊成功後,若 request 帶有 `helpzy.vid`,需要把訪客時期的對話歸戶到新登入的 user 帳號下。本子流程是 login / register handler 的共用步驟。

##### 觸發條件

**「合法 vid」的判定**: `lib/visitor#readVisitorCookie(req)` 回傳非 null,即 HMAC 簽章可被 BFF 驗過。

| 條件 | 結果 |
|------|------|
| `readVisitorCookie` 回 null(缺 cookie / 簽章錯 / 格式錯) | **不觸發** link-visitor,直接完成登入 |
| `readVisitorCookie` 回 `{ vid, cookieValue }` | 觸發 link-visitor 呼叫 |

> BFF 驗章通過 ≈ backend 也會驗過(雙方共享 `VISITOR_COOKIE_SECRET`)。BFF 不必額外驗 vid 是否真的有對話、是否屬於同一 device — 那是 backend 的責任。

##### CSRF 不驗,但安全嗎?

Login / register 端點本身**不驗 CSRF**(Session 尚未存在、CSRF Token 還沒發);link-visitor 是 login 成功後的 server-side 內部呼叫,**繼承 login 的 CSRF 豁免**。

- **跨站偷塞 vid 攻擊面**:攻擊者跨站 POST 到 `/api/auth/login` 已被 `SameSite=Lax` 擋下(cookie 不會帶),所以連 vid 都送不過來
- **同站 XSS 注入 vid 場景**:XSS 一旦得手已可任意操作,link-visitor 不是放大攻擊面的環節
- **最壞情況**:對手讓受害者「登入後吃到別人的訪客對話」 — 這是業務層 UX 問題,不是 token 洩漏。Backend 端 link-visitor 是 idempotent + safe(只在 `customer_id IS NULL` 時更新),不會覆蓋已歸戶的對話

##### 後端契約

```http
POST /api/v1/auth/link-visitor
Authorization: Bearer <access_token>
Cookie: helpzy.vid=<cookieValue>   ← 透傳整個簽好的 cookie(含 sig)
Content-Type: application/json

{}
```

Response 由 BFF **完全忽略**(只看 HTTP status):

| Status | BFF 行為 |
|--------|---------|
| 200 / 204 | log `info "link-visitor ok"`;繼續完成 login |
| 400 / 401 / 403 / 404 | log `warn "link-visitor skipped"` + 帶 backend kind;繼續完成 login |
| 5xx / timeout / network error | log `warn "link-visitor failed"` + err;繼續完成 login |

呼叫方式:

```ts
import { readVisitorCookie } from "@/lib/visitor";
import { proxyWithJwt } from "@/lib/bff";

async function tryLinkVisitor(
  req: NextRequest,
  sessionId: string,
  requestId: string,
  log: Logger,
): Promise<void> {
  const visitor = readVisitorCookie(req);
  if (!visitor) return;  // 觸發條件不滿足

  try {
    await proxyWithJwt(sessionId, {
      method: "POST",
      path: "/api/v1/auth/link-visitor",
      body: {},
      headers: { Cookie: `helpzy.vid=${visitor.cookieValue}` },
      requestId,
    });
    log.info("link-visitor ok", { vid: visitor.vid.slice(0, 4) + "***" });
  } catch (e) {
    log.warn("link-visitor skipped", { err: e, vid: visitor.vid.slice(0, 4) + "***" });
    // 故意吞掉 — 不影響 login success path
  }
}
```

##### Response 不變

Link-visitor 結果**不寫入 login response**:browser 看到的還是 `{ user }`(login spec 的標準 shape)+ 兩條 Set-Cookie。

| 為何不告知前端 | 原因 |
|---------------|------|
| 對前端 UI 無作用 | 「對話歸戶」對使用者透明,沒有要 render 的東西 |
| 增加狀態組合複雜度 | login `success + link 失敗` 多一個分支要 UI 處理 |
| 失敗本就是 best-effort | 觀測由 BFF log + backend metric 負責,不污染 API 契約 |

##### vid cookie 預設保留

Link-visitor 成功與否,**都不清 `helpzy.vid`**:

| 場景 | 為何保留 vid |
|------|-------------|
| Link 成功 | 登出後仍可用同一 vid 延續舊對話(`conversations.visitor_id` 還在) |
| Link 失敗 / 跳過 | 維持「vid 是匿名軌道,Session 是登入軌道」的獨立性,下次 retry 仍有機會 |

> 若未來要實作「清除歷史」功能,由顯式端點(`DELETE /api/visitor`)處理,不在 login 流程中隱式清。

##### 守則

| 守則 | 理由 |
|------|------|
| Link-visitor 失敗**永不**讓 login response 變 5xx | UX:使用者已通過認證,不該被連帶踢回登入頁 |
| Link-visitor 用 `proxyWithJwt`(不是 `proxy`) | Backend `/auth/link-visitor` 需要 access JWT 驗 user 身分;新建 Session 的 access 立即可用 |
| `requestId` 必透傳 | BFF log 與 backend log 用同一個 rid 才能串聯「login → link-visitor」 |
| 不重試 link-visitor | Backend 是 idempotent,但 BFF 重試會放大失敗噪音;失敗就跳過 |
| Log vid 用 `vid.slice(0,4)+"***"` | 與 [11-logging.md `redact`](./foundation/11-logging.md) 一致 |

#### Response

```http
HTTP/1.1 200 OK
Content-Type: application/json
Set-Cookie: helpzy.sid=...; HttpOnly; SameSite=Lax; Path=/; Max-Age=2592000
Set-Cookie: helpzy.csrf=...; SameSite=Lax; Path=/; Max-Age=2592000

{
  "user": {
    "id":    "uuid",
    "email": "user@example.com",
    "role":  "customer"
  }
}
```

> Response body 不含任何 token;CSRF 透過 `helpzy.csrf` cookie 傳遞,browser 從 cookie 讀後送進 `X-CSRF-Token` Header。

#### 錯誤

| 情境 | Backend kind | BFF kind | HTTP |
|------|--------------|----------|------|
| 帳號 / 密碼錯 | `invalid_credentials` | `unauthorized` | 401 |
| Email 已存在(若共用 endpoint;register 端用) | `user_exists` | `conflict` | 409 |
| Backend 不可達 | — | `upstream_unavailable` | 502 |
| Body 驗證失敗 | — | `validation_failed` | 400 |

### `POST /api/auth/register`

> 流程與 login 高度相似(register 成功後 backend 直接回傳 token pair → BFF 建 Session、發 cookie)。差異只在端點與「email 衝突」錯誤碼。

#### Request

```http
POST /api/auth/register
Content-Type: application/json

{
  "email":    "user@example.com",
  "password": "min8chars",
  "role":     "customer"                  // 限 "customer";agent 由內部後台建立,不開放公開註冊
}
```

| 條件 | 規則 |
|------|------|
| Cookie | 可選 `helpzy.vid`(訪客升級註冊時帶上,觸發 link-visitor) |
| CSRF | **不驗**(與 login 同;尚未登入無 Session) |
| Body zod | `email: z.string().email()`、`password: z.string().min(8).max(128)`、`role: z.literal("customer")` |

#### 處理流程

與 login 高度相似,但有 1 個欄位差異:

1. zod 驗 body(`email` / `password` / `role`)
2. `proxy<{ user, access_token, refresh_token }>` 呼叫 backend `POST /api/v1/auth/register`,**body 必須完整透傳 `{ email, password, role }`**(login 只送 `{ email, password }`,register 多一個 `role`)
3. Backend 回 200 → `createSession({...})`(role 也寫進 Session)
4. 視情況觸發 [Link-Visitor 子流程](#link-visitor-子流程)(失敗不擋 register)
5. 回 200 + 兩條 Set-Cookie

#### Role 透傳契約

| 層 | role 的處理 |
|----|------------|
| Browser request body | 必填,目前只允許 `"customer"`(zod `z.literal("customer")` 把關) |
| BFF 透傳 backend | **整段 body 透傳**;`role` 一起送 |
| Backend response | `user.role` 是 backend 寫入 DB 後回的權威值(可能跟 request 不同 — 例如 backend 政策強制覆寫);BFF **以 backend 回的為準** |
| Session.role | 取 `backendRes.user.role`,不是 request body 的 role |

> Agent 帳號由內部後台建立,**不開放公開註冊**。Backend 對 `role !== "customer"` 的 register request 應回 `validation_failed`;BFF 端的 zod `z.literal("customer")` 是第一道防線(縮短延遲),backend 才是真正的授權決定者。

#### Response

與 login 同 shape(`{ user }` + 兩條 Set-Cookie)。

#### 錯誤

| 情境 | Backend kind | BFF kind | HTTP |
|------|--------------|----------|------|
| Email 已存在 | `user_exists` | `conflict` | 409 |
| Body 驗證失敗 | — | `validation_failed` | 400 |
| Backend 不可達 | — | `upstream_unavailable` | 502 |

### `POST /api/auth/logout`

#### Request

```http
POST /api/auth/logout
Cookie: helpzy.sid=...
X-CSRF-Token: ...
```

| 條件 | 規則 |
|------|------|
| Session | 必要(`requireSession`) |
| CSRF | 必要(`verifyCsrf`) |
| Body | 無 |

#### 處理流程

1. 用 `withAuth(handler, { skipTouch: true })` 包裝 — **必須** 關閉 sliding window,理由見下方守則
2. handler 內 `requireSession` + `verifyCsrf` 由 `withAuth` 自動處理
3. `proxy({ path: "/api/v1/auth/logout", headers: { Authorization: \`Bearer ${session.accessToken}\` }, body: { refresh_token: session.refreshToken } })` 觸發 backend family revocation
4. **即使 backend 失敗也要清自家 Session**(log `warn`,確保本地不留殘餘)
5. `destroySession(session.id)` 拿到 `clearCookies`(**只含 sid clear**,不含 csrf)
6. **CSRF cookie 擁有權交接**(詳見 [decisions/csrf-cookie-ownership.md](../decisions/csrf-cookie-ownership.md)):
   - `helpzy.vid` 存在 → 發新 visitor csrf cookie 接手(讓訪客模式延續可用)
   - `helpzy.vid` 不存在 → 清 `helpzy.csrf` cookie
7. 回 204 + `helpzy.sid` Max-Age=0 + (新 csrf cookie 或 csrf clear);**`helpzy.vid` 預設保留**,讓登出後仍能用同一 vid 延續舊對話

#### Response

vid 存在(訪客身分軌道延續):

```http
HTTP/1.1 204 No Content
Set-Cookie: helpzy.sid=; Max-Age=0; ...
Set-Cookie: helpzy.csrf=<新隨機 43 字元>; Max-Age=2592000; SameSite=Lax; ...
```

vid 不存在(完整登出):

```http
HTTP/1.1 204 No Content
Set-Cookie: helpzy.sid=; Max-Age=0; ...
Set-Cookie: helpzy.csrf=; Max-Age=0; ...
```

#### 守則

| 守則 | 理由 |
|------|------|
| Logout 必驗 CSRF | 防攻擊者跨站讓使用者「被登出」造成 DoS 體感 |
| 即便 backend logout 失敗也清本地 Session | 本地 Session 殘留會讓使用者陷入「未真正登出」狀態 |
| 不清 `helpzy.vid` | 訪客身分軌道與 Session 軌道獨立;清 vid 等於拋棄匿名歷史對話 |
| **`withAuth({ skipTouch: true })`** | handler 已 `destroySession`,sliding 寫 fresh cookies 會與 handler 自己的 `Max-Age=0` clear cookies 衝突;雖然「同 response 多次 set-cookie 同 name 最後贏」可在多數環境兜底,但語意上 logout 就不該寫 fresh cookies。詳見 [09-route-handler.md skipTouch 的使用時機](./foundation/09-route-handler.md#skiptouch-的使用時機) |

---

## 錯誤回應

BFF 對 browser 回的 `kind` 一律來自 [foundation/03-error.md](./foundation/03-error.md) 定義的 `ErrorKind` 列舉;backend kind 的映射見同檔案 `mapBackendError`。

| 情況 | HTTP Status | kind | 處理 |
|------|-------------|------|------|
| Session 不存在 / 簽章錯 / Redis miss | 401 | `unauthorized` | 引導重登 |
| Backend 401 `refresh_reused` / `refresh_invalid` / `invalid_token` | 401 | `session_revoked` | BFF 清除 Session,引導重登 |
| Backend 401 `invalid_credentials`(login) | 401 | `unauthorized` | 顯示「帳號或密碼錯誤」 |
| Backend 409 `user_exists`(register) | 409 | `conflict` | 顯示「email 已註冊」 |
| CSRF Token 不符 / 缺失 | 403 | `csrf_invalid` | 提示重新整理頁面 |
| Backend timeout / DNS fail | 502 | `upstream_unavailable` | 顯示「服務暫時無法使用」 |
| Validation 失敗 | 400 | `validation_failed` | 顯示欄位錯誤 |
| 預期外錯誤 | 500 | `internal` | 統一錯誤頁 |

---

## 環境變數

| 變數 | 預設 | 說明 |
|------|------|------|
| `SESSION_SECRET` | — | Session ID HMAC 簽章 secret(min 32 chars) |
| `SESSION_TTL_SECONDS` | `2592000` | Session 有效期(秒,sliding) — 對齊 backend `JWT_REFRESH_TTL` |
| `REDIS_URL` | — | Redis 連線字串 |
| `BACKEND_URL` | — | Go Backend 內部位址(e.g. `http://backend:8080`) |
| `BFF_PROXY_TIMEOUT_MS` | `5000` | BFF → Backend fetch timeout |
| `NEXT_PUBLIC_WS_URL` | — | Backend WebSocket 對外位址,瀏覽器直連用 |
| `VISITOR_COOKIE_SECRET` | — | Visitor cookie HMAC secret(與 backend 一致) |
| `VISITOR_TTL_SECONDS` | `2592000` | Visitor cookie 有效期(30 天) |

> `JWT_SECRET` 僅由 Go Backend 持有,BFF 不需要設定。

---

## WebSocket 例外路徑

本節為 BFF 規格的**例外條款**:WebSocket 不走 BFF 代理,改採 [Ticket 模式](../decisions/websocket-ticket-pattern.md)。完整流程與 BFF Route Handler 規格見 [ws-ticket-spec.md](./ws-ticket-spec.md)。

### 為何 WS 不走 BFF 代理

REST 請求短、無狀態,BFF 透明代理零負擔;WS 是長連線(30 分鐘以上很常見),若全程走 BFF:
- Next.js 進程要握住每條連線,記憶體與 connection limit 線性成長
- Next.js Route Handler 原生不支援 WS upgrade,需要 custom server,等於放棄 serverless-friendly 部署
- 升級後沒有「每次請求」可插 BFF 處理 token 注入,BFF 的價值被稀釋

### 不變式：哪些保留、哪些放棄

| 原 BFF 不變式 | WS 路徑是否保留 | 替代手段 |
|---------------|----------------|---------|
| 瀏覽器不持有 **長期** token | ✅ 保留 | Browser 只拿到 30 秒、單次、僅能升 WS 的 opaque ticket |
| 瀏覽器不持有 Session 內容 | ✅ 保留 | Ticket 不可解析 |
| Mutating request 過 CSRF | ✅ 保留於「申請 ticket」這一步 | `POST /api/chat/ws-ticket` 仍走 BFF + CSRF |
| BFF 為單一 API 進出口 | ⚠️ WS 階段**例外** | WS 直連 backend;REST 仍全走 BFF |
| BFF 可重寫 / 聚合 backend 回應 | ❌ WS 階段不可 | 直連後 envelope 由前後端契約定義 |

### 流程速覽

```
Browser ──POST /api/chat/ws-ticket (cookie + CSRF)──► BFF
   ▲                                                    │
   │                                          (BFF 走原本 proxy + access JWT)
   │                                                    ▼
   │                                              Go Backend
   │                                          發行 ticket (30s、一次性)
   │◄─────────── { ticket, expiresIn } ─────────────────┘
   │
   └─WSS /api/v1/ws/customer?ticket=... ──────────► Go Backend (直連)
```

### 安全分析摘要

| 攻擊面 | 緩解 |
|--------|------|
| Ticket 被瀏覽器擴充套件 / log 竊取 | TTL 30s、單次消費;可選 IP fingerprint binding |
| Ticket 在 URL 留 referrer | 升 WS 後立即從 Redis 刪除;wss 不會帶 referrer 到第三方 |
| CSRF 偽造 ticket 申請 | 申請仍走 BFF,受 CSRF 保護 |
| Backend session 撤銷時 ticket 已發出但未用 | Backend Consume 時檢查 `family_revoked` |
| Origin 混淆(顧客 ticket 用於 agent 端點) | Ticket 內含 `origin`,Consume 時校驗 |

完整 backend Redis schema 見 [backend/foundation/15-auth-mechanism.md](../../../backend/docs/specs/foundation/15-auth-mechanism.md)。

---

## 匿名訪客（Visitor）例外

本節為 BFF 規格的第二個例外條款:**顧客端 chat 支援未登入訪客**。Visitor 與 Session 是兩條獨立的識別軌道,可並存:

| 身分 | Cookie | 用於 |
|------|--------|------|
| Session | `helpzy.sid`(HttpOnly、HMAC) | 已登入功能(REST proxy、agent 端點、auth ws-ticket) |
| Visitor | `helpzy.vid`(HttpOnly、HMAC,stateless) | 匿名訪客的 chat(anonymous ws-ticket) |
| Session + Visitor 並存 | 兩者皆有 | 已登入但還沒清除舊 visitor;登入時觸發 link-visitor 後 vid 預設保留 |

**Visitor 是 stateless**:沒有 server side store,身分完全寫在 HMAC 簽章的 cookie 內;BFF 與 backend 共享 `VISITOR_COOKIE_SECRET` 雙方對等驗章。

### 登入後的 link-visitor

```
User 提交 /api/auth/login(cookie 同時有舊 sid 與 vid)
    │
    ▼
BFF:呼叫 backend /api/v1/auth/login → 取 token pair、建 Session
BFF:若 request 帶 vid → 額外呼叫 backend /api/v1/auth/link-visitor(透傳 visitor cookie + Authorization)
    │
    ▼
Backend:UPDATE conversations SET customer_id = :user_id WHERE visitor_id = :vid AND customer_id IS NULL
    │
    ▼
BFF:回 Set-Cookie helpzy.sid=...;**vid 預設保留**,讓登出後仍能延續舊對話
```

### 並存衝突處理

| 情境 | BFF 處理 |
|------|---------|
| `/api/chat/ws-ticket` 同時有 sid + vid | **優先用 sid**(auth/ws-ticket),自動忽略 vid |
| `/api/chat/ws-ticket` 只有 vid | 走 anonymous/ws-ticket |
| `/api/chat/ws-ticket` 兩者皆無 | BFF 自動簽發新 vid 並 Set-Cookie,再走 anonymous/ws-ticket |
| 登出 | 清除 sid;vid **保留**(除非顯式請求清除) |

### 模組規格

- BFF 端 cookie 簽發 / 解析 / 並存 helper:[foundation/14-visitor.md](./foundation/14-visitor.md)
- WS ticket helper(auth + anonymous 兩種路徑):[foundation/15-ws-ticket.md](./foundation/15-ws-ticket.md)
- Route Handler 整合(`/api/chat/ws-ticket`):[ws-ticket-spec.md](./ws-ticket-spec.md)
- Backend 業務型別:[backend/features/auth-feature-spec.md#visitorid-業務型別](../../../backend/docs/specs/features/auth-feature-spec.md#visitorid-業務型別)
