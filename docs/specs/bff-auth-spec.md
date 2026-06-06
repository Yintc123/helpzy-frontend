# BFF 驗證架構規格書

## 概覽

```
Browser ──(Session Cookie + CSRF Token)──► Next.js BFF ──(JWT)──► Go Backend
                                                │
                                              Redis
                                        (Session + JWT 儲存)
```

瀏覽器與 Next.js BFF 之間使用 **Session + CSRF Token** 驗證；  
Next.js BFF 與 Go Backend 之間使用 **JWT** 驗證。  
JWT 儲存於 Redis，由 BFF 在每次請求時取出後轉發，瀏覽器永遠不會拿到 JWT。

---

## 架構說明

### 層級職責

| 層級 | 職責 |
|------|------|
| Browser | 持有 Session Cookie、在每個 mutating request 附上 CSRF Token |
| Next.js BFF (Route Handlers) | Session 管理、CSRF 驗證、從 Redis 取出 JWT、將請求代理至 Go Backend |
| Redis | 儲存 Session 資料（含 JWT）；Session ID 為 key |
| Go Backend | 驗證 JWT、執行商業邏輯、回傳資料 |

### 為何這樣設計

- **Session 取代 JWT 暴露給瀏覽器**：JWT 若存在 localStorage 容易遭 XSS 竊取；存在 Cookie 則需額外處理。Session 讓 token 完全留在伺服器，瀏覽器只持有不透明的 Session ID。
- **CSRF Token**：Session Cookie 是 HttpOnly，瀏覽器自動帶入，因此需要 CSRF Token 防範跨站請求偽造。
- **BFF → Backend 用 JWT**：服務間通訊使用 JWT，Go Backend 只需驗證簽章，無需維護 Session 狀態，保持無狀態設計。

---

## Session 規格

### Session Cookie

| 屬性 | 值 |
|------|----|
| 名稱 | `helpzy.sid` |
| HttpOnly | `true` |
| Secure | `true`（production） |
| SameSite | `Lax` |
| Path | `/` |
| MaxAge | 86400（24 小時） |

### Session 儲存內容

```ts
interface Session {
  userId: string;
  email: string;
  jwt: string;         // 轉發給 Go Backend 用，不暴露給瀏覽器
  csrfToken: string;   // 對應此 Session 的 CSRF Token
  expiresAt: number;   // Unix timestamp
}
```

### Session Store：Redis

Session 資料（含 JWT）一律儲存於 Redis，BFF 每次請求時以 Session ID 為 key 取出。

| Redis Key | 格式 | TTL |
|-----------|------|-----|
| `session:{sessionId}` | JSON（Session 結構） | 86400 秒（24 小時） |

**存取流程：**
1. 登入時：BFF 產生 Session ID → 將 Session 資料（含 JWT）寫入 Redis
2. 每次 API 請求：BFF 從 Cookie 取得 Session ID → 至 Redis 取出 Session → 讀取 JWT → 附帶至 Go Backend 請求
3. 登出時：BFF 從 Redis 刪除該 Session key

**開發環境**：可使用 Docker 啟動本地 Redis（`docker compose up`）  
**正式環境**：使用託管 Redis（如 AWS ElastiCache、Upstash）

---

## CSRF Token 規格

### 採用模式：Synchronizer Token Pattern

1. 登入成功後，BFF 產生一組隨機的 CSRF Token，與 Session 綁定
2. BFF 將 CSRF Token 透過 Response Header 或 API 回應傳給前端
3. 前端每次發送 mutating request（POST / PUT / DELETE / PATCH）時，在 Header 中附上此 Token
4. BFF 驗證 Header 中的 CSRF Token 是否與 Session 中的一致

### CSRF Token 規格

| 屬性 | 值 |
|------|----|
| 長度 | 32 bytes（hex 編碼後 64 字元） |
| 演算法 | `crypto.randomBytes(32)` |
| Header 名稱 | `X-CSRF-Token` |
| 有效期 | 與 Session 相同 |

### 哪些請求需要附 CSRF Token

| Method | 需要 CSRF Token |
|--------|----------------|
| GET | 否 |
| HEAD | 否 |
| OPTIONS | 否 |
| POST | **是** |
| PUT | **是** |
| PATCH | **是** |
| DELETE | **是** |

---

## JWT 規格（BFF → Go Backend）

### JWT Payload

```json
{
  "sub": "user-id",
  "email": "user@example.com",
  "iat": 1700000000,
  "exp": 1700003600
}
```

| 欄位 | 說明 |
|------|------|
| `sub` | 使用者 ID |
| `email` | 使用者 Email |
| `iat` | 簽發時間（Unix timestamp） |
| `exp` | 到期時間（簽發後 1 小時） |

### JWT 設定

| 屬性 | 值 |
|------|----|
| 演算法 | HS256 |
| Secret | 由 Go Backend 持有（`JWT_SECRET`），BFF 不需要知道 |
| 有效期 | 3600 秒（1 小時） |
| Header | `Authorization: Bearer <token>` |

### JWT 產生與更新責任

**JWT 由 Go Backend 負責產生與更新，BFF 只負責儲存與轉發。**

| 責任 | 負責方 |
|------|--------|
| 產生 JWT | Go Backend（登入時回傳） |
| 驗證 JWT 簽章 | Go Backend |
| 儲存 JWT | BFF（存入 Redis） |
| 轉發 JWT | BFF（從 Redis 取出，附於 Authorization Header） |
| 更新 JWT | Go Backend（提供 refresh 端點） |

### JWT 更新策略

Session 有效期 24 小時，JWT 有效期 1 小時。  
BFF 在每次代理請求時，從 Redis 取出 Session 後檢查 JWT 的 `exp`：
- 剩餘時間 **≥ 10 分鐘**：直接使用現有 JWT
- 剩餘時間 **< 10 分鐘**：BFF 呼叫 Backend `POST /api/v1/auth/refresh` 取得新 JWT，寫回 Redis，再轉發請求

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
  │                       │    200 { userId, email, jwt }           │
  │                       │◄─────────────────────────────────────────
  │                       │                      │                  │
  │                       │ 1. 產生 Session ID   │                  │
  │                       │ 2. 產生 CSRF Token   │                  │
  │                       │ 3. 儲存 Backend 回傳的 JWT              │
  │                       │                      │                  │
  │                       │ SET session:{id}     │                  │
  │                       │ { userId, email,     │                  │
  │                       │   jwt, csrfToken,    │                  │
  │                       │   expiresAt }        │                  │
  │                       │ TTL: 86400s          │                  │
  │                       │─────────────────────►│                  │
  │                       │       OK             │                  │
  │                       │◄─────────────────────│                  │
  │                       │                      │                  │
  │ 200 { csrfToken }     │                      │                  │
  │ Set-Cookie: helpzy.sid│                      │                  │
  │◄──────────────────────│                      │                  │
```

---

## 一般 API 請求流程

```
Browser              Next.js BFF               Redis           Go Backend
  │                       │                      │                  │
  │ POST /api/xxx         │                      │                  │
  │ Cookie: helpzy.sid=.. │                      │                  │
  │ X-CSRF-Token: ...     │                      │                  │
  │──────────────────────►│                      │                  │
  │                       │                      │                  │
  │                       │ GET session:{id}     │                  │
  │                       │─────────────────────►│                  │
  │                       │  { jwt, csrfToken, } │                  │
  │                       │◄─────────────────────│                  │
  │                       │                      │                  │
  │                       │ 1. 驗證 Session 存在 │                  │
  │                       │ 2. 驗證 CSRF Token   │                  │
  │                       │ 3. 檢查 JWT exp       │                  │
  │                       │    若快過期則重新產生  │                  │
  │                       │    並寫回 Redis       │                  │
  │                       │                      │                  │
  │                       │       POST /api/v1/xxx                  │
  │                       │       Authorization: Bearer <jwt>       │
  │                       │─────────────────────────────────────────►
  │                       │                      │                  │
  │                       │            200 { data }                 │
  │                       │◄─────────────────────────────────────────
  │                       │                      │                  │
  │ 200 { data }          │                      │                  │
  │◄──────────────────────│                      │                  │
```

---

## 登出流程

```
Browser              Next.js BFF               Redis
  │                       │                      │
  │ POST /api/auth/logout │                      │
  │ Cookie: helpzy.sid=.. │                      │
  │ X-CSRF-Token: ...     │                      │
  │──────────────────────►│                      │
  │                       │ GET session:{id}     │
  │                       │─────────────────────►│
  │                       │  { csrfToken, ... }  │
  │                       │◄─────────────────────│
  │                       │                      │
  │                       │ 1. 驗證 Session 存在 │
  │                       │ 2. 驗證 CSRF Token   │
  │                       │                      │
  │                       │ DEL session:{id}     │
  │                       │─────────────────────►│
  │                       │         OK           │
  │                       │◄─────────────────────│
  │                       │                      │
  │ 200                   │                      │
  │ Set-Cookie: helpzy.sid=; MaxAge=0            │
  │◄──────────────────────│                      │
```

---

## Next.js Route Handlers 結構

```
app/
└── api/
    └── auth/
        ├── login/
        │   └── route.ts       # POST /api/auth/login
        └── logout/
            └── route.ts       # POST /api/auth/logout
lib/
├── redis.ts                   # Redis 連線初始化（singleton）
├── session.ts                 # Session 建立、從 Redis 讀取、刪除
├── csrf.ts                    # CSRF Token 產生與驗證
└── bff.ts                     # 從 Redis 取 JWT，代理請求至 Go Backend
```

### Redis 存取封裝（`lib/session.ts`）

```ts
// 取出 Session（含 JWT）
getSession(sessionId: string): Promise<Session | null>

// 建立 Session（登入後呼叫）
createSession(sessionId: string, data: Session): Promise<void>

// 更新 JWT（快過期時呼叫）
refreshJwt(sessionId: string, newJwt: string): Promise<void>

// 刪除 Session（登出時呼叫）
deleteSession(sessionId: string): Promise<void>
```

---

## 錯誤回應

| 情況 | HTTP Status | 說明 |
|------|-------------|------|
| Session 不存在或已過期 | 401 | 需重新登入 |
| CSRF Token 不符 | 403 | 拒絕請求 |
| JWT 被 Go Backend 拒絕 | 401 | BFF 清除 Session，回傳 401 |
| Go Backend 無回應 | 502 | BFF 回傳 Bad Gateway |

---

## 環境變數

| 變數 | 說明 |
|------|------|
| `SESSION_SECRET` | Session 加密金鑰（min 32 chars） |
| `REDIS_URL` | Redis 連線字串（e.g. `redis://localhost:6379`） |
| `BACKEND_URL` | Go Backend 內部位址（e.g. `http://backend:8080`） |

> `JWT_SECRET` 僅由 Go Backend 持有，BFF 不需要設定。
