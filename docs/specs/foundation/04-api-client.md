# 04 — API Client（`lib/api.ts`）

## 目的

Browser 端與 BFF Route Handler 之間的唯一 fetch 進出口。負責：

- 型別安全的 request / response
- 自動帶 `same-origin` credentials（Session Cookie）
- 自動附 CSRF Token（mutating method）
- 統一錯誤映射為 [`ApiError`](./03-error.md)
- JSON 編碼 / 解碼

**單一進出口讓「忘記帶 CSRF」「忘記檢查 status」等錯誤在 review 階段就被擋下**。

---

## 簽章

```ts
// lib/api.ts
import { env } from "@/lib/env";
import { ApiError, isApiErrorBody } from "@/lib/error";
import { readCsrfToken } from "@/lib/csrf-cookie"; // 讀 non-HttpOnly cookie 內的 CSRF

export interface ApiFetchOptions<TBody = unknown> {
  method?: "GET" | "POST" | "PUT" | "PATCH" | "DELETE";
  body?: TBody;
  headers?: Record<string, string>;
  signal?: AbortSignal;
  /**
   * 若為 true，遇到 5xx 自動退避重試（最多 2 次）。預設 false。
   * GET 才可用；其他方法 throw（避免 mutating retry 帶來的副作用）。
   */
  retryOn5xx?: boolean;
}

export async function apiFetch<TResponse, TBody = unknown>(
  path: string,
  opts: ApiFetchOptions<TBody> = {},
): Promise<TResponse>;
```

### 為什麼回傳 `TResponse` 而非 `Response`

呼叫端最常見的需求是「拿 JSON、出錯就丟」。讓 `apiFetch` 內部處理 status / parse，呼叫端用 `.then` 拿到的就是型別化的資料。極少數需要 streaming / non-JSON 的場景另外開 `apiFetchRaw`（目前無需求）。

---

## 內部行為

### 1. URL 組裝

```ts
const url = path.startsWith("http")
  ? path
  : `${env.NEXT_PUBLIC_API_URL}${path}`;
```

預設 `NEXT_PUBLIC_API_URL = /api`，所以 `apiFetch("/auth/login")` → `/api/auth/login`。

### 2. Headers

```ts
const headers: Record<string, string> = {
  Accept: "application/json",
  ...opts.headers,
};

const hasBody = opts.body !== undefined;
if (hasBody) headers["Content-Type"] = "application/json";

const mutating = ["POST", "PUT", "PATCH", "DELETE"].includes(opts.method ?? "GET");
if (mutating) {
  const csrf = readCsrfToken();
  if (!csrf) throw new ApiError("csrf_invalid", "請重新整理頁面再試", 403);
  headers["X-CSRF-Token"] = csrf;
}
```

### 3. Fetch + Credentials

```ts
const res = await fetch(url, {
  method: opts.method ?? "GET",
  headers,
  body: hasBody ? JSON.stringify(opts.body) : undefined,
  credentials: "same-origin",   // 確保 Session Cookie 帶上
  signal: opts.signal,
});
```

### 4. Status 處理

```ts
if (res.status === 204) return undefined as TResponse;

const text = await res.text();
const json = text ? safeJsonParse(text) : undefined;

if (!res.ok) {
  // BFF 統一回 ApiErrorBody（見 03-error.md）
  if (isApiErrorBody(json)) {
    throw new ApiError(json.kind, json.message, res.status, json.details);
  }
  // 非預期格式 → 一律 internal
  throw new ApiError("internal", "系統錯誤", res.status);
}

return json as TResponse;
```

### 5. 5xx Retry（選用）

```ts
import { env } from "@/lib/env";

if (opts.retryOn5xx && opts.method !== "GET") {
  throw new Error("retryOn5xx only valid for GET");
}

let attempt = 0;
const maxAttempts = opts.retryOn5xx ? env.NEXT_PUBLIC_API_RETRY_MAX : 1;

while (attempt < maxAttempts) {
  try {
    return await doFetch();
  } catch (e) {
    if (
      opts.retryOn5xx &&
      e instanceof ApiError && e.status >= 500 &&
      attempt < maxAttempts - 1
    ) {
      await new Promise(r => setTimeout(r, backoff(attempt))); // inline:1 個使用點不抽 helper
      attempt++;
      continue;
    }
    throw e;
  }
}

// backoff base 來自 env，避免 hard-code
function backoff(attempt: number): number {
  const base = env.NEXT_PUBLIC_API_RETRY_BASE_MS; // 預設 200
  const jitter = Math.floor(Math.random() * base * 0.3);
  return base * Math.pow(3, attempt) + jitter;    // 例：200, 600, 1800
}
```

退避序列（`NEXT_PUBLIC_API_RETRY_BASE_MS=200` 時）：`200ms / 600ms / 1.8s`（含 0–30% jitter）。Retry 總次數由 `NEXT_PUBLIC_API_RETRY_MAX`（預設 3 = 首次 + 2 次重試）控制。

---

## Utility helpers

### `safeJsonParse`(`lib/json.ts`)

Browser 與 BFF 兩端解析 response body 的安全 parse — JSON 失敗回 `undefined`(**永不 throw**),讓 `isApiErrorBody` 判斷與 fallback 錯誤分類路徑正常運作。

```ts
// lib/json.ts(無 "server-only" — browser 與 server 皆可 import)
export function safeJsonParse(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}
```

| 契約 | 理由 |
|------|------|
| 失敗一律回 `undefined`,**永不 throw** | Upstream 回非 JSON(HTML 503 頁、純文字 panic)時讓 `isApiErrorBody(undefined) → false`,落回 fallback `internal` 路徑;throw 會被外層 catch 誤判為 `upstream_unavailable`,錯誤分類就漂了 |
| 不開泛型 `safeJsonParse<T>(text): T \| undefined` | 呼叫端用 `as TResponse` 或 `isApiErrorBody` narrow;helper 保持 `unknown` 防止假信任 |

測試:table-driven(合法 JSON / 空字串 / 純文字 / 截斷 JSON / 巢狀物件)→ 全部不 throw、失敗回 `undefined`。

### `sleep`:不自定義 helper

**禁止新建 `lib/util.ts`** — util 雜物抽屜是技術債起點。1 行的東西不抽:

| 場景 | 寫法 |
|------|------|
| Browser 端(本檔 5xx Retry) | inline `await new Promise(r => setTimeout(r, ms))` |
| Server 端(`lib/refresh-lock.ts` 等) | `import { setTimeout as sleep } from "node:timers/promises"`(Node 18+ stdlib) |

Browser 端只此一處使用,inline 比 import 一個 1 行 helper 更清楚;Server 端用 stdlib 不重新發明輪子。

---

## 使用範例

### GET（typed response）

```ts
interface User { id: string; email: string }

const user = await apiFetch<User>("/users/me");
```

### POST（typed body + response）

```ts
interface LoginBody { email: string; password: string }
interface LoginRes  { user: User }

const { user } = await apiFetch<LoginRes, LoginBody>("/auth/login", {
  method: "POST",
  body: { email, password },
});
```

### Cancel（AbortController）

```tsx
useEffect(() => {
  const ac = new AbortController();
  apiFetch<User>("/users/me", { signal: ac.signal })
    .then(setUser)
    .catch(e => {
      if (e.name === "AbortError") return;
      handleError(e);
    });
  return () => ac.abort();
}, []);
```

---

## CSRF 與 `lib/csrf-cookie.ts`

CSRF Token 本身存在 **non-HttpOnly cookie**（讓 JS 可讀），實際驗證由 BFF 端依 active 身分軌道分流：

- Session active → BFF 對 Session 內副本比對（Synchronizer Token Pattern）
- Visitor only → BFF 對 cookie 自身值比對（Stateless Double-Submit）

**前端不需感知差異** — 永遠讀同一個 `helpzy.csrf` cookie:

```ts
// lib/csrf-cookie.ts
export function readCsrfToken(): string | null {
  const m = document.cookie.match(/(?:^|;\s*)helpzy\.csrf=([^;]+)/);
  return m ? decodeURIComponent(m[1]) : null;
}
```

> Server 端的 CSRF 規格與軌道分流見 [07-csrf.md](./07-csrf.md)。Cookie 擁有規則見 [decisions/csrf-cookie-ownership.md](../../decisions/csrf-cookie-ownership.md)。前端只負責「讀並送進 Header」。

### 為何**每次送出時重讀**(不快取在 React state)

身分軌道會在使用者操作中切換,csrf cookie 值會跟著變(login / logout / 跨 tab):

| 跨 tab 場景 | csrf cookie 值的變化 |
|------------|--------------------|
| Tab A 訪客模式 → Tab B 登入 | Tab A 下次發送時 cookie 已被換成 session 的 csrf |
| Tab A 已登入 → Tab B 登出 | Tab A 下次發送時 cookie 已被 swap 成新 visitor csrf 或被清除 |

→ 若前端把 `readCsrfToken()` 的結果**快取在 React state 或 module-level 變數**,跨 tab 切換後該 tab 會送出**過期值**,BFF 比對失敗回 403。

**慣例**:`apiFetch` 內部在**每次**呼叫時重讀 cookie,**不接受** caller 傳入的 csrf 值,也**不快取**結果。

---

## 為什麼不引入 SWR / TanStack Query

- 目前 React 19 提供 `use()` + Suspense + Actions 已能處理多數 fetch 場景
- WS 才是即時資料的主要來源（chat），REST 多為一次性動作
- 引入大型 fetch library 增加學習成本與 bundle 體積

**未來若出現大量 GET-then-cache 場景**（顧客個資、訂單清單等），可再評估引入 TanStack Query；首版不引入。

---

## 守則

| 守則 | 理由 |
|------|------|
| `apiFetch` 是唯一進出 BFF 的方式，禁止散落 `fetch("/api/...")` | 漏寫 CSRF / credentials 都會在 review 階段擋下 |
| Mutating 必須能讀到 CSRF cookie | 沒 cookie → throw `csrf_invalid`，提示前端應檢查登入流程 |
| Mutating 必須**每次**重讀 cookie,**禁止**快取在 React state / module 變數 | 跨 tab 身分切換會讓快取值失效;由 `apiFetch` 在發送瞬間 `readCsrfToken()`。詳見 [decisions/csrf-cookie-ownership.md](../../decisions/csrf-cookie-ownership.md) |
| 不在 `apiFetch` 內處理 401 跳轉 | 由 caller / Component 端依情境決定（避免在 hook 內副作用） |
| Body 必須序列化前 stringify | 防止 caller 不小心傳 FormData（目前 spec 限定 JSON） |
| Response 缺 body（204）回 `undefined` | 不要硬塞 `{}`，型別會混亂 |

---

## 測試策略

| 對象 | 案例 |
|------|------|
| GET 200 | 回 typed JSON |
| GET 204 | 回 undefined |
| GET 401 with body | throw `ApiError(code="unauthorized", status=401)` |
| GET 500 retryOn5xx=true | `NEXT_PUBLIC_API_RETRY_MAX=3` 時兩次 500 後第三次 200 → 成功；3 次 500 → throw |
| `NEXT_PUBLIC_API_RETRY_MAX=2` 時 GET 500 | 一次 500 後第二次 200 → 成功 |
| `backoff(0/1/2)` 在 `BASE_MS=200` 時 | 介於 `[200, 260)` / `[600, 660)` / `[1800, 1860)` |
| POST 缺 CSRF cookie | throw `csrf_invalid`，沒實際發出 fetch |
| POST 含 CSRF | header 含 `X-CSRF-Token` |
| AbortController abort | promise reject with `AbortError` |

工具：`vi.stubGlobal("fetch", ...)` 或 `msw`（建議 msw，更可組合）。

---

## 相關文件

- [03-error.md](./03-error.md) — `ApiError` 與 `mapBackendError`
- [07-csrf.md](./07-csrf.md) — CSRF 整體機制
- [02-config.md](./02-config.md) — `NEXT_PUBLIC_API_URL`
- [12-testing.md](./12-testing.md) — msw / fetch mock 設定
