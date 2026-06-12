# 02 — 設定管理（Config）

## 目的

集中管理所有環境變數，分為兩類：

- **Server-only**：BFF 用，含敏感資訊（Redis、Backend URL、CSRF secret）
- **Public（`NEXT_PUBLIC_*`）**：Browser 可讀，編譯時 inline 進 bundle

兩者**必須**用獨立檔案管理，避免 server secret 誤被 import 到 browser bundle。

---

## 設計原則

- 任何模組需要 env 一律從 `lib/env.ts`（public）或 `lib/env.server.ts`（server-only）取
- **禁止散落 `process.env.XXX`**，理由：
  - Browser code 直接讀 `process.env.XXX` 在 build time 會被 Next.js inline，行為與預期不同
  - 集中後可以在 cold-start 一次驗證所有必填欄位，fail-fast
- **runtime 驗證用 zod**：缺漏 / 格式錯誤 → 啟動即 throw，不留下 silent undefined
- 敏感欄位**不得**有 `NEXT_PUBLIC_` 前綴；違規會在 PR review 階段擋下

---

## 兩個 env 檔

### `lib/env.ts`（public，可被 Browser 引入）

```ts
// lib/env.ts
import { z } from "zod";

// 共用：「正整數字串」zod schema with default
const posIntStr = (def: string) =>
  z.string().regex(/^\d+$/).transform(Number).default(def);

/**
 * BFF API base：允許「絕對 URL」或「以 / 開頭的根相對路徑」。
 * - 同源部署（最常見）：留空走預設 "/api"
 * - 跨網域 BFF：填 "https://bff.example.com/api"
 */
const apiBase = z.string()
  .regex(/^(\/|https?:\/\/)/, "must be absolute URL or root-relative path starting with /")
  .default("/api");

const publicSchema = z.object({
  NEXT_PUBLIC_API_URL: apiBase,                // 同源時可省略,預設 "/api"
  NEXT_PUBLIC_WS_URL:  z.string().url(),       // wss://api.helpzy.example

  // ── Chat WS timing（與 backend WS_PING_INTERVAL / WS_READ_TIMEOUT 對齊）────
  NEXT_PUBLIC_CHAT_HEARTBEAT_MS:           posIntStr("30000"),  // 心跳間隔
  NEXT_PUBLIC_CHAT_DEAD_AFTER_MS:          posIntStr("60000"),  // 無訊息視為斷線；必 >= backend WS_READ_TIMEOUT * 1000
  NEXT_PUBLIC_CHAT_RECONNECT_INITIAL_MS:   posIntStr("1000"),   // 指數退避起點
  NEXT_PUBLIC_CHAT_RECONNECT_MAX_MS:       posIntStr("30000"),  // 指數退避上限
  NEXT_PUBLIC_CHAT_MAX_RETRY:              posIntStr("5"),      // 最大重連次數
  NEXT_PUBLIC_CHAT_ACK_TIMEOUT_MS:         posIntStr("10000"),  // 訊息未 echo 顯示「未送達」

  // ── REST API client retry ────────────────────────────────────────────
  NEXT_PUBLIC_API_RETRY_MAX:               posIntStr("3"),
  NEXT_PUBLIC_API_RETRY_BASE_MS:           posIntStr("200"),
});

const parsed = publicSchema.safeParse({
  NEXT_PUBLIC_API_URL:                     process.env.NEXT_PUBLIC_API_URL,
  NEXT_PUBLIC_WS_URL:                      process.env.NEXT_PUBLIC_WS_URL,
  NEXT_PUBLIC_CHAT_HEARTBEAT_MS:           process.env.NEXT_PUBLIC_CHAT_HEARTBEAT_MS,
  NEXT_PUBLIC_CHAT_DEAD_AFTER_MS:          process.env.NEXT_PUBLIC_CHAT_DEAD_AFTER_MS,
  NEXT_PUBLIC_CHAT_RECONNECT_INITIAL_MS:   process.env.NEXT_PUBLIC_CHAT_RECONNECT_INITIAL_MS,
  NEXT_PUBLIC_CHAT_RECONNECT_MAX_MS:       process.env.NEXT_PUBLIC_CHAT_RECONNECT_MAX_MS,
  NEXT_PUBLIC_CHAT_MAX_RETRY:              process.env.NEXT_PUBLIC_CHAT_MAX_RETRY,
  NEXT_PUBLIC_CHAT_ACK_TIMEOUT_MS:         process.env.NEXT_PUBLIC_CHAT_ACK_TIMEOUT_MS,
  NEXT_PUBLIC_API_RETRY_MAX:               process.env.NEXT_PUBLIC_API_RETRY_MAX,
  NEXT_PUBLIC_API_RETRY_BASE_MS:           process.env.NEXT_PUBLIC_API_RETRY_BASE_MS,
});

if (!parsed.success) {
  throw new Error(
    `[env] public env validation failed:\n${parsed.error.toString()}`
  );
}

export const env = parsed.data;
```

### Runtime 邊界

`lib/env.server.ts` 與其 transitive 依賴(`ioredis`、`node:crypto` 部分 API、`server-only`)**不可被 Edge runtime 程式碼 import**。具體禁止清單:

| 不可 import `@/lib/env.server` 的位置 | 理由 |
|------------------------------------|------|
| `middleware.ts` | 跑在 Edge runtime,沒有 Node API |
| `app/**/page.tsx` 與 `app/**/layout.tsx` 內若有 `export const runtime = "edge"` | 同上 |
| 任何 client component(`"use client"` 開頭) | server-only import 會直接拋錯 |
| `next.config.ts` 等 build-time 檔案 | build 階段沒有 runtime env |

**護欄機制**:`lib/env.server.ts` 頂端 `import "server-only"` 會在編譯時擋下違規 import(Next.js 內建 lint + 執行期 throw)。任何 Edge runtime / client component 一旦 import 到 `@/lib/env.server`,build 階段就會炸 — 這是設計而非 bug。

> 若 middleware 需要存取「絕對 public 的設定」(例如 `NEXT_PUBLIC_API_URL`),改 import `@/lib/env`(public schema)即可,該檔不受 server-only 限制。

### `lib/env.server.ts`（'server-only'，禁止 Browser 引入）

```ts
// lib/env.server.ts
import "server-only";
import { z } from "zod";

const posIntStr = (def: string) =>
  z.string().regex(/^\d+$/).transform(Number).default(def);

const serverSchema = z.object({
  NODE_ENV: z.enum(["development", "test", "production"]),

  // ── Backend ───────────────────────────────────────
  BACKEND_URL: z.string().url(),

  // ── Redis ─────────────────────────────────────────
  REDIS_URL:           z.string().regex(/^rediss?:\/\//),
  REDIS_OP_TIMEOUT_MS: posIntStr("500"),  // 單次 Redis 操作 timeout

  // ── Session / Visitor ─────────────────────────────
  // 注意:本專案的 CSRF 採 Synchronizer Token Pattern(token 是 randomBytes,存 Session),
  // 不需要 CSRF secret。詳見 foundation/07-csrf.md 與 decisions/auth-session-csrf.md。
  SESSION_SECRET:        z.string().min(32),
  SESSION_TTL_SECONDS:   posIntStr("2592000"), // 30d，對齊 backend JWT_REFRESH_TTL；sliding window
  VISITOR_COOKIE_SECRET: z.string().min(32),
  VISITOR_TTL_SECONDS:   posIntStr("2592000"), // 30d

  // ── BFF ↔ Backend ─────────────────────────────────
  // 注意:access JWT refresh 時機由 lib/bff.ts 內部用 JWT iat/exp 算「剩 5% lifetime」決定,
  // 不需要 env;詳見 decisions/jwt-refresh-relative-ratio.md。
  BFF_PROXY_TIMEOUT_MS:          posIntStr("5000"),  // BFF→Backend fetch timeout

  // ── Logging ───────────────────────────────────────
  LOG_LEVEL: z.enum(["debug", "info", "warn", "error"]).default("info"),
});

const parsed = serverSchema.safeParse({
  NODE_ENV:                      process.env.NODE_ENV,
  BACKEND_URL:                   process.env.BACKEND_URL,
  REDIS_URL:                     process.env.REDIS_URL,
  REDIS_OP_TIMEOUT_MS:           process.env.REDIS_OP_TIMEOUT_MS,
  SESSION_SECRET:                process.env.SESSION_SECRET,
  SESSION_TTL_SECONDS:           process.env.SESSION_TTL_SECONDS,
  VISITOR_COOKIE_SECRET:         process.env.VISITOR_COOKIE_SECRET,
  VISITOR_TTL_SECONDS:           process.env.VISITOR_TTL_SECONDS,
  BFF_PROXY_TIMEOUT_MS:          process.env.BFF_PROXY_TIMEOUT_MS,
  LOG_LEVEL:                     process.env.LOG_LEVEL,
});

if (!parsed.success) {
  throw new Error(
    `[env] server env validation failed:\n${parsed.error.toString()}`
  );
}

export const serverEnv = parsed.data;
```

### 為什麼用 `zod` 而非手寫驗證

| 比較項 | 手寫 | zod |
|--------|------|-----|
| 型別安全 | 需手動加 `as string` | `parsed.data` 自帶型別 |
| 錯誤訊息 | 自己拼 | `error.toString()` 已格式化 |
| transform | 自己 parseInt | `.transform(Number)` 一行 |
| 學習成本 | 0 | 已是專案 dependency（Route Handler body 驗證也用） |

複用同一個工具，不額外引入。

---

## 為何不直接讀 `process.env`

Next.js 對 `process.env` 處理有特殊規則：

1. **Build time inline**：任何在 client component 內 `process.env.NEXT_PUBLIC_*` 都會被 inline 到 bundle 字串裡 —— 若拼錯字會得到 `undefined`，**不會**報錯
2. **Server runtime**：在 Server Component / Route Handler 內讀 `process.env.SECRET` 是 runtime lookup，但散落各處時驗證困難
3. **Edge runtime 限制**：某些 env 在 Edge runtime 不可用

集中管理 + zod 驗證在 cold-start 一次抓出所有問題，**避免「某個頁面才會炸」的延遲錯誤**。

---

## .env 檔規範

| 檔案 | 環境 | 是否進版控 |
|------|------|-----------|
| `.env.local` | 本地開發 | ✗（`.gitignore`） |
| `.env.test`  | Vitest 測試 | ✓ 提供範本（不含真實密碼） |
| `.env`       | production / Docker 內注入 | ✗ |
| `.env.example` | 範本 | ✓ 所有 key 列齊，敏感欄位留空 |

### `.env.example` 範本

```env
# ─── Public（NEXT_PUBLIC_）會被 inline 進 browser bundle ───────
NEXT_PUBLIC_API_URL=http://localhost:3000/api      # 同源時為 /api
NEXT_PUBLIC_WS_URL=ws://localhost:8080              # production 必須 wss://

# Chat WS timing：與 backend WS_PING_INTERVAL（=30s）/ WS_READ_TIMEOUT（=60s）對齊
NEXT_PUBLIC_CHAT_HEARTBEAT_MS=30000                 # 對應 backend WS_PING_INTERVAL
NEXT_PUBLIC_CHAT_DEAD_AFTER_MS=60000                # >= backend WS_READ_TIMEOUT * 1000
NEXT_PUBLIC_CHAT_RECONNECT_INITIAL_MS=1000          # 指數退避起點
NEXT_PUBLIC_CHAT_RECONNECT_MAX_MS=30000             # 指數退避上限
NEXT_PUBLIC_CHAT_MAX_RETRY=5                        # 最大重連次數
NEXT_PUBLIC_CHAT_ACK_TIMEOUT_MS=10000               # 訊息未 echo 顯示「未送達」

# REST API client retry（5xx 才退避；GET 才 retry）
NEXT_PUBLIC_API_RETRY_MAX=3
NEXT_PUBLIC_API_RETRY_BASE_MS=200

# ─── Server-only（禁止加 NEXT_PUBLIC_ 前綴）────────────────────
NODE_ENV=development

BACKEND_URL=http://localhost:8080
REDIS_URL=redis://localhost:6379
REDIS_OP_TIMEOUT_MS=500             # 單次 Redis 操作 timeout

SESSION_SECRET=                     # min 32 chars，random
SESSION_TTL_SECONDS=2592000         # 30 天，對齊 backend JWT_REFRESH_TTL；sliding window
VISITOR_COOKIE_SECRET=              # min 32 chars，與 backend VISITOR_COOKIE_SECRET 一致
VISITOR_TTL_SECONDS=2592000         # 30 天

BFF_PROXY_TIMEOUT_MS=5000           # BFF → Backend fetch timeout
# (沒有 refresh threshold env — 用 JWT 自身 iat/exp 算「剩 5% lifetime」即可)

LOG_LEVEL=info                      # debug / info / warn / error
```

---

## 環境變數一覽

### Public

| 變數 | 必填 | 預設 | 說明 |
|------|------|------|------|
| `NEXT_PUBLIC_API_URL` | ✗ | `/api` | BFF API base — 絕對 URL 或根相對路徑;同源部署可省略 |
| `NEXT_PUBLIC_WS_URL` | ✓ | — | Backend WS 直連 URL；production 必須 wss |
| `NEXT_PUBLIC_CHAT_HEARTBEAT_MS` | ✗ | `30000` | WS 心跳間隔（ms），對應 backend `WS_PING_INTERVAL` |
| `NEXT_PUBLIC_CHAT_DEAD_AFTER_MS` | ✗ | `60000` | 無訊息視為斷線（ms），必 >= backend `WS_READ_TIMEOUT * 1000` |
| `NEXT_PUBLIC_CHAT_RECONNECT_INITIAL_MS` | ✗ | `1000` | 指數退避起點（ms） |
| `NEXT_PUBLIC_CHAT_RECONNECT_MAX_MS` | ✗ | `30000` | 指數退避上限（ms） |
| `NEXT_PUBLIC_CHAT_MAX_RETRY` | ✗ | `5` | WS 最大重連次數 |
| `NEXT_PUBLIC_CHAT_ACK_TIMEOUT_MS` | ✗ | `10000` | 訊息送出未 echo 顯示「未送達」（ms） |
| `NEXT_PUBLIC_API_RETRY_MAX` | ✗ | `3` | REST API client 5xx 重試上限（含首次） |
| `NEXT_PUBLIC_API_RETRY_BASE_MS` | ✗ | `200` | REST API client 退避起點（ms） |

### Server-only

| 變數 | 必填 | 預設 | 說明 |
|------|------|------|------|
| `NODE_ENV` | ✓ | — | `development` / `test` / `production` |
| `BACKEND_URL` | ✓ | — | Go Backend 內部 URL |
| `REDIS_URL` | ✓ | — | Redis 連線字串 |
| `REDIS_OP_TIMEOUT_MS` | ✗ | `500` | 單次 Redis 操作 timeout（ms） |
| `SESSION_SECRET` | ✓ | — | Session ID 簽署 / Cookie 加密，min 32 chars |
| `SESSION_TTL_SECONDS` | ✗ | `2592000` | Session 有效期（秒），sliding window；對齊 backend `JWT_REFRESH_TTL` |
| `VISITOR_COOKIE_SECRET` | ✓ | — | Visitor cookie HMAC secret，min 32 chars；**與 backend 同值** |
| `VISITOR_TTL_SECONDS` | ✗ | `2592000` | Visitor cookie 有效期（秒） |
| `BFF_PROXY_TIMEOUT_MS` | ✗ | `5000` | BFF → Backend fetch timeout（ms） |
| `LOG_LEVEL` | ✗ | `info` | BFF 結構化 log 等級 |

> Access JWT refresh 時機**不需要 env**:由 `lib/bff.ts` 內部用 JWT `iat`/`exp` 算「剩 5% lifetime」即觸發。詳見 [decisions/jwt-refresh-relative-ratio.md](../../decisions/jwt-refresh-relative-ratio.md)。

### 跨服務同步契約

下列 BFF env 與 backend env 為「成對配置」，**必須同步變更**（同一 PR、同一部署視窗）。BFF 不從 backend response 動態讀取這些值（避免 in-band 隱式契約），改由運維紀律保證一致。

| BFF env | Backend env | 不同步的後果 |
|---------|-------------|-------------|
| `SESSION_TTL_SECONDS` | `JWT_REFRESH_TTL` | BFF Session 過期早於 backend refresh token → 使用者在 refresh token 仍有效時被強制重登；反之則出現「Session 活但 refresh 已死」的窗口（由 [bff-auth-spec 的 refresh 失敗清 Session 規則](../bff-auth-spec.md#token-規格bff--go-backend) 自動消化，但會多一次失敗的代理請求） |
| `VISITOR_COOKIE_SECRET` | `VISITOR_COOKIE_SECRET` | HMAC 簽章互不認可，訪客 cookie 兩邊都驗不過 |
| `NEXT_PUBLIC_CHAT_HEARTBEAT_MS` | `WS_PING_INTERVAL` | 心跳節奏錯位，輕則多餘流量，重則被誤判斷線 |
| `NEXT_PUBLIC_CHAT_DEAD_AFTER_MS` | `WS_READ_TIMEOUT * 1000` | Browser 端死亡判定早於 backend，導致無謂重連 |

> 此清單為 single source — 若新增任何「BFF 配置必須對齊 backend」的欄位，請更新本表並在對應 spec 的 env 表加註腳指回此處。

> **刻意不在此表的相關項**:`JWT_REFRESH_THRESHOLD_SECONDS`(原本與 backend `JWT_ACCESS_TTL` 必須滿足 `threshold < TTL` 關係)已**從設計上消除** — BFF 改用 JWT 自身 `iat`/`exp` 算「剩 5% lifetime」推導 refresh 時機,不再需要 env 或同步。詳見 [decisions/jwt-refresh-relative-ratio.md](../../decisions/jwt-refresh-relative-ratio.md)。

---

## 使用範例

### Browser / Universal

```ts
import { env } from "@/lib/env";

const ws = new WebSocket(`${env.NEXT_PUBLIC_WS_URL}/api/v1/ws/customer?...`);
```

### Route Handler / Server Component

```ts
import "server-only";
import { serverEnv } from "@/lib/env.server";

const redis = new Redis(serverEnv.REDIS_URL);
```

---

## 測試策略

`lib/env.ts` / `lib/env.server.ts` 本身只在 cold-start 載入。測試方式：

- **正向路徑**：以 `vi.stubEnv("NEXT_PUBLIC_API_URL", "http://x")` 設定後動態 `await import("@/lib/env")`，斷言型別 / default 行為
- **負向路徑**：missing required 必填 → import 應 throw `"public env validation failed"` 或 `"server env validation failed"`
- **transform**：`NEXT_PUBLIC_CHAT_HEARTBEAT_MS="abc"` → throw（zod regex 擋掉）
- **預設值**：未設環境變數時各 `posIntStr(...)` 欄位回對應預設值（型別為 `number`，不是 `string`）
- **`VISITOR_COOKIE_SECRET` 必填**：未設 → server env throw；< 32 chars → throw
- **WS timing 一致性 lint**：跑一個專測「`NEXT_PUBLIC_CHAT_DEAD_AFTER_MS >= NEXT_PUBLIC_CHAT_HEARTBEAT_MS * 2`」的健全性測試，避免心跳設太長被誤判斷線
- 每個測試 reset module cache：`vi.resetModules()` 才會重新跑 schema

> Vitest 預設模組會 cache，env spec 的測試必須 explicitly reset，否則第一個用例的結果會「卡住」後續用例。

---

## 與其他模組的關係

| 模組 | 依賴 |
|------|------|
| [04-api-client](./04-api-client.md) | `env.NEXT_PUBLIC_API_URL` / `NEXT_PUBLIC_API_RETRY_MAX` / `NEXT_PUBLIC_API_RETRY_BASE_MS` |
| [05-redis](./05-redis.md) | `serverEnv.REDIS_URL` / `REDIS_OP_TIMEOUT_MS` |
| [06-session](./06-session.md) | `serverEnv.SESSION_SECRET` / `SESSION_TTL_SECONDS` |
| [07-csrf](./07-csrf.md) | (無 env 依賴 — token 是 `randomBytes`,不需 secret) |
| [08-bff-proxy](./08-bff-proxy.md) | `serverEnv.BACKEND_URL` / `BFF_PROXY_TIMEOUT_MS`(refresh 時機由 JWT `iat`/`exp` 推導,不依賴 env) |
| [chat-spec](../chat-spec.md) / [ws-ticket-spec](../ws-ticket-spec.md) | `env.NEXT_PUBLIC_CHAT_*` 全套、`serverEnv.VISITOR_COOKIE_SECRET` / `VISITOR_TTL_SECONDS` |
| [11-logging](./11-logging.md) | `serverEnv.LOG_LEVEL` |
