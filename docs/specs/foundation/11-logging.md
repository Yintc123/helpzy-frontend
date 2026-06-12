# 11 — Logging

## 目的

兩端的 logging 策略：

- **BFF（server）**：結構化 logger，輸出到 stdout，由容器 / log aggregator 收集
- **Browser（client）**：未捕捉錯誤的回報與必要的 debug log；**禁止**輸出個資與 token

> 不引入第三方 APM（Sentry / Datadog 等）作為強制依賴。spec 介面預留，可由部署環境加掛。

---

## BFF Logger（`lib/logger.ts`）

### 介面

```ts
// lib/logger.ts
import "server-only";
import { serverEnv } from "@/lib/env.server";

export interface Logger {
  debug(msg: string, fields?: Record<string, unknown>): void;
  info(msg: string, fields?: Record<string, unknown>): void;
  warn(msg: string, fields?: Record<string, unknown>): void;
  error(msg: string, fields?: Record<string, unknown>): void;
  with(fields: Record<string, unknown>): Logger; // 衍生帶上下文的 logger
}

/**
 * 取得 logger。可選傳入 NextRequest 自動帶 request_id。
 */
export function logger(req?: NextRequest): Logger;
```

### 實作（最小版）

```ts
import { randomUUID } from "node:crypto";

const levelOrder = { debug: 0, info: 1, warn: 2, error: 3 } as const;
const minLevel = levelOrder[serverEnv.LOG_LEVEL];

class JsonLogger implements Logger {
  constructor(private base: Record<string, unknown> = {}) {}

  private emit(level: keyof typeof levelOrder, msg: string, fields?: Record<string, unknown>) {
    if (levelOrder[level] < minLevel) return;
    const line = JSON.stringify({
      level,
      msg,
      ts: new Date().toISOString(),
      ...this.base,
      ...redact(fields ?? {}),
    });
    // 直接 console，由 container runtime 收 stdout
    (level === "error" ? console.error : console.log)(line);
  }

  debug(m: string, f?: Record<string, unknown>) { this.emit("debug", m, f); }
  info (m: string, f?: Record<string, unknown>) { this.emit("info",  m, f); }
  warn (m: string, f?: Record<string, unknown>) { this.emit("warn",  m, f); }
  error(m: string, f?: Record<string, unknown>) { this.emit("error", m, f); }

  with(fields: Record<string, unknown>): Logger {
    return new JsonLogger({ ...this.base, ...fields });
  }
}

export function logger(req?: NextRequest): Logger {
  if (!req) return new JsonLogger();
  const rid =
    req.headers.get("x-request-id") ??
    `bff-${randomUUID()}`;
  return new JsonLogger({ request_id: rid });
}
```

### 為什麼自寫而非 pino / winston

- 需求只有 JSON + level + redact，自寫 < 50 行
- 避免相依 native modules（部分 logger lib 不相容 Edge / Vercel）
- 與 backend slog 格式對齊（key 名一致：`level` / `msg` / `ts`）

---

## 敏感資訊過濾（`redact`）

任何 logging 路徑必須過濾敏感欄位。採**雙層防禦**:

1. **Key blacklist**(主):已知敏感的欄位名,O(1) 命中
2. **Value-shape detection**(備):換變數名(`userToken`、`bearerStr` 等)時的兜底,避免黑名單漏網

```ts
// lib/logger.ts
const SENSITIVE_KEYS = new Set([
  "password",
  // Token 欄位:snake_case(backend response)與 camelCase(Session interface)兩種變體並存,
  // redact() 比對時已 toLowerCase(),但 camelCase 拿掉底線後仍是不同字串,須兩種都列。
  "jwt",
  "access_token", "accesstoken",
  "refresh_token", "refreshtoken",
  "session", "sessionid", "csrf", "csrftoken",
  "ticket",       // WS ticket 全文不入 log
  "authorization",
  "cookie", "set-cookie",
  "vid", "sid",   // visitor/session id 縮寫(常見於內部 log)
  "cookievalue",  // visitor identity.cookieValue
]);

/**
 * 偵測「看起來像憑證」的字串。命中即按 prefix-then-mask 處理。
 *
 * 不求精確、只求兜底:寧可誤遮普通 base64 字串,也不要漏掉新加的 token 欄位。
 */
function looksLikeSecret(v: string): boolean {
  if (v.length < 20) return false;            // 短字串通常不是憑證
  // JWT: header.payload.sig,三段 base64url + 兩個點,長度通常 > 100
  if (/^ey[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}$/.test(v)) return true;
  // Bearer 前綴
  if (/^Bearer\s+/i.test(v)) return true;
  // visitor / session cookie:id.sig(兩段 base64url)
  if (/^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}$/.test(v)) return true;
  // 純 base64url 長字串(>= 32 char,對應 randomBytes(24)+)
  if (/^[A-Za-z0-9_-]{32,}$/.test(v)) return true;
  return false;
}

function mask(v: unknown): string {
  return typeof v === "string" && v.length > 0 ? `${v.slice(0, 4)}***` : "***";
}

function redact(obj: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(obj)) {
    if (SENSITIVE_KEYS.has(k.toLowerCase())) {
      out[k] = mask(v);
    } else if (typeof v === "string" && looksLikeSecret(v)) {
      out[k] = mask(v);
    } else if (v && typeof v === "object" && !Array.isArray(v)) {
      out[k] = redact(v as Record<string, unknown>);
    } else {
      out[k] = v;
    }
  }
  return out;
}
```

**慣例**:

| 場景 | 處理 |
|------|------|
| 新增 token / 憑證類欄位 | 同步加入 `SENSITIVE_KEYS`(blacklist 命中比 regex 快) |
| 從 backend 透傳的 response 含未知欄位 | `looksLikeSecret` 兜底;不確定就保守遮 |
| 必須 log 完整 ID(如 user UUID,用於除錯) | 在呼叫端先 `id.toString()` 並改名為 `userIdHash` 或人工調整 — 不依賴 redact 不遮 |
| IP 位址 | 不在 `SENSITIVE_KEYS`(便於 debug),但**不可寫完整**,只寫 `/24` 前綴或 hash |

---

## Log Level 規範

| Level | 用途 | 範例 |
|-------|------|------|
| `debug` | 開發追蹤，不該在 production 啟用 | 「JWT 還剩 N 秒」 |
| `info` | 重要正常事件 | 登入成功、Session 建立、ticket 發行 |
| `warn` | 異常但可恢復 | Redis timeout 後 retry 成功、CSRF 不符、`touchSession` 失敗(sliding window 對本次失效但 response 已成功) |
| `error` | 需要介入 | Backend 不可達、未預期 throw、Session HMAC 驗證失敗 |

### 已知的 fail-soft 路徑(必為 `warn`,不可升級為 `error`)

| 路徑 | 訊息 | 為何 warn | 出處 |
|------|------|----------|------|
| `withAuth` 內 `touchSession` 失敗 | `"touchSession failed; sliding window skipped for this request"` | 本次 response 已成功;sliding 失效對單次請求零影響,下次請求會再嘗試 | [09-route-handler.md](./09-route-handler.md#touch-失敗為何-fail-soft-而非-fail-hard) |
| `link-visitor` proxy 失敗 | `"link-visitor skipped"` / `"link-visitor failed"` | login 已成功,link-visitor 是 best-effort | [bff-auth-spec.md](../bff-auth-spec.md#link-visitor-子流程) |
| Logout 階段 backend 失敗 | `"backend logout failed; clearing local session anyway"` | 本地仍須清 session 避免使用者卡在「未真正登出」 | [06-session.md](./06-session.md#登出) |

> 共通慣例:fail-soft 的 warn log 必帶能定位失敗源頭的欄位(`err`、`sid` / `vid` 的前 4 碼遮罩)。若該路徑改為 fail-hard,該升級為 `error` 並同步更新此表。

### Route Handler 內慣例

```ts
import { logger } from "@/lib/logger";

export async function POST(req: NextRequest) {
  const log = logger(req);
  try {
    const session = await requireSession(req);
    log.info("login attempt", { userId: session.userId });
    // ...
  } catch (e) {
    if (isApiError(e) && e.status >= 500) {
      log.error("login failed", { err: e.message, kind: e.kind });
    }
    return writeError(e);
  }
}
```

---

## Browser 端 Logging

### 預設：不主動 log

Browser console 是使用者可見的；任何 log 都可能洩漏資訊或造成困擾。**production 預設只 log 未捕捉錯誤**：

```ts
// lib/logger.client.ts
export function reportError(err: unknown, context?: Record<string, unknown>): void {
  if (process.env.NODE_ENV !== "production") {
    console.error("[helpzy]", err, context);
  }
  // production：呼叫 BFF endpoint 回報，或塞到 APM SDK
  // beacon 用於不阻塞頁面切換
  navigator.sendBeacon?.(
    "/api/client-errors",
    JSON.stringify({
      message: err instanceof Error ? err.message : String(err),
      stack:   err instanceof Error ? err.stack : undefined,
      context,
    }),
  );
}
```

### 接點

| 來源 | 處理 |
|------|------|
| 未捕捉 promise rejection | `window.addEventListener("unhandledrejection", e => reportError(e.reason))` |
| 未捕捉錯誤 | `window.addEventListener("error", e => reportError(e.error))` |
| React Error Boundary | 在 `app/error.tsx` 內呼叫 `reportError` |
| 業務邏輯顯式回報 | `reportError(new Error("..."))` |

### `app/api/client-errors/route.ts`

```ts
export async function POST(req: NextRequest) {
  const log = logger(req);
  const body = await req.json().catch(() => null);
  if (!body) return new NextResponse(null, { status: 400 });
  log.warn("client error report", {
    message: body.message,
    // stack 可選；若太長截斷
    stack: typeof body.stack === "string" ? body.stack.slice(0, 4000) : undefined,
  });
  return new NextResponse(null, { status: 204 });
}
```

> 注意：此 endpoint 不需要 CSRF（純記錄，無副作用），但**必須 rate-limit**，否則攻擊者可以塞爆 log。Rate limit 機制由部署層處理（nginx / CDN），spec 階段先不在 BFF 內實作。

---

## 與 Backend 的 correlation

Backend 已支援 `request_id` middleware（見 [backend/09-middleware.md](../../../../backend/docs/specs/foundation/09-middleware.md)）。BFF 在 proxy 時必須**透傳或注入** request id,規範如下:

1. Route Handler 入口呼叫 `logger(req)`,helper 內部會讀取 `X-Request-ID` header,否則生成 `bff-{uuid}`
2. Caller 在呼叫 `proxy` / `proxyWithJwt` 時,把同一個 rid 透過 `requestId` 欄位傳入(見 [08-bff-proxy.md `ProxyOptions`](./08-bff-proxy.md))
3. `proxy` 內部把 `requestId` 寫到 `X-Request-ID` header;未傳則 fallback 自動生成,但會與 Route Handler 的 logger rid 脫鉤

為支援上述流程,`lib/route-helpers.ts` 提供 `getRequestId(req)`(見 [09-route-handler.md](./09-route-handler.md#共用-helper)),Route Handler 慣用樣板:

```ts
import { getRequestId } from "@/lib/route-helpers";

export async function POST(req: NextRequest) {
  const log = logger(req);                       // ① logger 從 header 帶 rid 或自動生成
  const requestId = getRequestId(req);            // ② helper 解析同一個 rid

  try {
    const session = await requireSession(req);
    const result = await proxyWithJwt(session.id, {
      method: "POST",
      path: "/api/v1/...",
      body: {...},
      requestId,                                  // ③ 顯式透傳 → backend 看見同一 rid
    });
    return NextResponse.json(result);
  } catch (e) {
    log.error("proxy failed", { err: e });
    return writeError(e);
  }
}
```

> `withAuth` helper 已在 ctx 內提供 `requestId`,handler 不必每次手動解析(見 [09-route-handler.md](./09-route-handler.md#withauth-helper))。

---

## 守則

| 守則 | 理由 |
|------|------|
| 任何 log 都過 `redact` | 防 token / pass 洩漏 |
| 5xx 才記 `error`，4xx 一律 `warn` 或不記 | 不污染 alert |
| Browser log 不主動發送，除非確定要 | 隱私與 cost |
| Production 不開 `debug` | log 量爆炸 |
| 不在 log 內含個資（email、phone） | 預設遮蔽；確有需要時用 `email_hash` |

---

## 測試策略

| 對象 | 案例 |
|------|------|
| `redact` key blacklist | 各個敏感 key 大小寫、巢狀物件、陣列;**`accessToken` / `refreshToken` (camelCase) 也命中**(toLowerCase 後 = `accesstoken` / `refreshtoken`) |
| `redact` value-shape | 換變數名(`userToken=eyJ...`)仍被遮;短字串、純字母字串不誤遮 |
| `looksLikeSecret` | JWT(三段)、bearer、`id.sig` 兩段、純 base64url 32+ 命中;`"hello world"`、`"abc"`、URL、UUID 不命中 |
| `JsonLogger` level filter | `LOG_LEVEL=warn` 時 debug/info 不輸出 |
| `logger(req)` | request_id 來自 header、缺則自動生成 |
| `reportError` (test mode) | console.error 被呼叫 |
| `reportError` (production mode) | `sendBeacon` 被呼叫且 body 已序列化 |

工具：`vi.spyOn(console, "log")` / `vi.stubGlobal("navigator", { sendBeacon: vi.fn() })`。

---

## 相關文件

- [03-error.md](./03-error.md) — Error 與 logging 的關係（5xx 才寫）
- [02-config.md](./02-config.md) — `LOG_LEVEL`
- [backend/09-middleware.md](../../../../backend/docs/specs/foundation/09-middleware.md) — Backend RequestID
- [backend/03-logger.md](../../../../backend/docs/specs/foundation/03-logger.md) — Backend logger
