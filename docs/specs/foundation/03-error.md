# 03 — 錯誤模型

## 目的

統一三層之間的錯誤型別與回應格式：

1. **Backend** 已定義 `apperror.AppError`（見 [backend/04-apperror.md](../../../../backend/docs/specs/foundation/04-apperror.md)），透過 JSON `{kind, message}` 傳出
2. **BFF Route Handler** 需把 Backend 錯誤 / 自身錯誤統一回 client，**且不能洩漏 backend 內部訊息**
3. **Browser** 收到後須能依錯誤類型做不同 UI 反應（401 跳登入、403 顯示權限不足、5xx 顯示 retry）

---

## 統一回應格式（BFF → Browser）

無論 Route Handler 內部錯誤、轉發 backend 錯誤、validation 失敗，都回同一份 envelope：

```ts
// lib/error.ts
export interface ApiErrorBody {
  kind: string;       // 機器可讀的錯誤分類；同時也用作 i18n 表查詢 key
  message: string;    // 給使用者看的中文訊息（i18n 落地前直接顯示；之後降為 fallback / log 用）
  details?: unknown;  // 選填：欄位驗證細節
}
```

> **為什麼用 `kind`**：與 backend `apperror.AppError.Kind` 統一欄位名，避免三層之間「同義不同名」（backend `kind` ↔ BFF `code` ↔ browser `code`）增加心智負擔。引入 i18n 後，`kind` 直接作為 i18n table 的 key，不需要額外的命名空間翻譯。

範例：

```json
{ "kind": "unauthorized", "message": "請先登入" }
{ "kind": "csrf_invalid", "message": "請重新整理頁面再試一次" }
{ "kind": "validation_failed", "message": "輸入資料格式錯誤",
  "details": { "email": "格式不正確" } }
```

---

## Error 型別（`lib/error.ts`）

```ts
// lib/error.ts

// ErrorKind: BFF → Browser 的錯誤分類列舉(browser-facing vocabulary)。
// 與 backend kind 是不同 namespace —— browser 不需要 backend 的細分粒度,
// 由 mapBackendError 把 backend kind 翻譯成這套 vocabulary。
export type ErrorKind =
  // 通用
  | "unauthorized"            // 401 — Session 過期 / Backend 401 / 帳號密碼錯
  | "session_revoked"         // 401 — Family revoked / token reused
  | "invalid_visitor"         // 401 — 訪客 cookie 簽章不符;前端應清 vid 後重試
  | "forbidden"               // 403
  | "csrf_invalid"            // 403
  | "not_found"               // 404
  | "conflict"                // 409 — 例如 register email 重複
  | "rate_limited"            // 429
  | "validation_failed"       // 400 — body / param 驗證失敗
  | "bad_request"             // 400 — 其他
  | "upstream_unavailable"    // 502 — Backend 無回應
  | "internal"                // 500

  // WS Ticket
  | "ticket_invalid"
  | "ticket_origin_mismatch"
  | "ticket_ip_mismatch"
  | "origin_role_mismatch";

export class ApiError extends Error {
  constructor(
    public kind: ErrorKind,
    message: string,
    public status: number,
    public details?: unknown,
  ) {
    super(message);
    this.name = "ApiError";
  }

  toBody(): ApiErrorBody {
    return { kind: this.kind, message: this.message, details: this.details };
  }
}

// Constructors（每個 ErrorKind 都有對應工廠;測試與 route handler 一律走工廠,不要手刻 new ApiError）
export const ApiErrors = {
  // 通用
  unauthorized:         (msg = "請先登入")            => new ApiError("unauthorized", msg, 401),
  sessionRevoked:       (msg = "工作階段已結束")      => new ApiError("session_revoked", msg, 401),
  invalidVisitor:       (msg = "訪客身分已失效")      => new ApiError("invalid_visitor", msg, 401),
  forbidden:            (msg = "權限不足")            => new ApiError("forbidden", msg, 403),
  csrfInvalid:          (msg = "請重新整理頁面再試") => new ApiError("csrf_invalid", msg, 403),
  notFound:             (msg = "找不到資源")          => new ApiError("not_found", msg, 404),
  conflict:             (msg = "資料衝突")            => new ApiError("conflict", msg, 409),
  rateLimited:          (msg = "操作過於頻繁")        => new ApiError("rate_limited", msg, 429),
  validationFailed:     (details: unknown)           => new ApiError("validation_failed", "輸入資料格式錯誤", 400, details),
  badRequest:           (msg = "請求格式錯誤")        => new ApiError("bad_request", msg, 400),
  upstreamUnavailable:  (msg = "服務暫時無法使用")    => new ApiError("upstream_unavailable", msg, 502),
  internal:             (msg = "系統錯誤")            => new ApiError("internal", msg, 500),

  // WS Ticket
  ticketInvalid:        (msg = "連線票券無效")        => new ApiError("ticket_invalid", msg, 401),
  ticketOriginMismatch: (msg = "票券來源不符")        => new ApiError("ticket_origin_mismatch", msg, 403),
  ticketIpMismatch:     (msg = "票券來源 IP 不符")    => new ApiError("ticket_ip_mismatch", msg, 403),
  originRoleMismatch:   (msg = "身分與請求類型不符")  => new ApiError("origin_role_mismatch", msg, 403),
};

export function isApiError(e: unknown): e is ApiError {
  return e instanceof ApiError;
}

/**
 * Type guard：判斷 unknown JSON 是不是 BFF 統一錯誤 envelope。
 * Browser 端 `lib/api.ts` 收到 non-2xx 後用此判斷,有就重組 ApiError、無就退回 internal。
 */
export function isApiErrorBody(v: unknown): v is ApiErrorBody {
  return (
    typeof v === "object" && v !== null &&
    typeof (v as Record<string, unknown>).kind === "string" &&
    typeof (v as Record<string, unknown>).message === "string"
  );
}
```

### 為什麼用 class 而不是 plain object

- 可被 `e instanceof ApiError` 判斷型別
- 可在 throw / catch 鏈中保留 stack
- `lib/bff.ts` 與 Route Handler 都能 catch 後 `.toBody()` 統一輸出

---

## Route Handler 統一錯誤寫入

每個 Route Handler 結尾用同一個 helper 寫回應，避免漏寫 status code 或洩漏 stack：

```ts
// lib/error.ts
import { NextResponse } from "next/server";
import { logger } from "@/lib/logger";

export function writeError(err: unknown): NextResponse<ApiErrorBody> {
  if (isApiError(err)) {
    if (err.status >= 500) {
      logger().error("route handler error", { kind: err.kind, err });
    }
    return NextResponse.json(err.toBody(), { status: err.status });
  }
  // 未預期錯誤 → 500，不暴露細節
  logger().error("unexpected error", { err });
  const fallback = ApiErrors.internal();
  return NextResponse.json(fallback.toBody(), { status: fallback.status });
}
```

範例 Route Handler：

```ts
import { writeError, ApiErrors } from "@/lib/error";

export async function POST(req: NextRequest) {
  try {
    const session = await requireSession(req);
    if (!session) throw ApiErrors.unauthorized();
    // ... 業務邏輯
    return NextResponse.json({ ok: true });
  } catch (e) {
    return writeError(e);
  }
}
```

### 守則

| 守則 | 理由 |
|------|------|
| 任何錯誤一律 throw `ApiError`，不直接 `NextResponse.json(..., {status})` | 統一處理路徑，避免格式漂移 |
| 5xx 才寫 server log | 4xx 屬於 client 端責任，正常營運會有，不該污染告警 |
| 不暴露 backend 原始錯誤訊息 | 內部 message 可能含 SQL 片段 / 內部端點名 |
| `details` 只裝結構化資料（欄位錯誤對應） | 不裝 stack 或內部 ID |

---

## Backend 錯誤 → BFF 錯誤的映射

Backend 與 BFF 兩端的錯誤分類欄位**同名（皆為 `kind`）**，但**值列舉不同**：
- backend kind：細粒度（如 `invalid_token` / `refresh_invalid` / `refresh_reused` / `token_reused`）—— 服務內部分流、metrics、告警用
- browser kind：粗粒度（如 `session_revoked` / `unauthorized`）—— UX 分支決策用

由 `mapBackendError` 做 backend kind → browser kind 的翻譯：

```ts
// lib/error.ts
const backendKindToBrowserKind: Record<string, ErrorKind> = {
  // Auth — token / session
  missing_token:        "unauthorized",
  invalid_token:        "session_revoked",   // BFF 側遇到代表 Session 已死
  invalid_token_format: "unauthorized",
  token_expired:        "unauthorized",
  session_revoked:      "session_revoked",
  refresh_invalid:      "session_revoked",
  refresh_reused:       "session_revoked",
  missing_claims:       "unauthorized",

  // Auth — login / register
  invalid_credentials:  "unauthorized",
  user_exists:          "conflict",

  // Visitor — invalid_visitor 保留獨立 kind,讓前端可條件處理(清 vid 重試 vs 跳登入)
  invalid_visitor:      "invalid_visitor",
  missing_visitor:      "bad_request",

  // WS Ticket
  ticket_invalid:         "ticket_invalid",
  ticket_origin_mismatch: "ticket_origin_mismatch",
  ticket_ip_mismatch:     "ticket_ip_mismatch",
  origin_role_mismatch:   "origin_role_mismatch",
  invalid_origin:         "bad_request",

  // 通用
  forbidden:    "forbidden",
  not_found:    "not_found",
  rate_limited: "rate_limited",
};

export function mapBackendError(status: number, backendKind: string | undefined, msg: string): ApiError {
  const browserKind = (backendKind && backendKindToBrowserKind[backendKind]) ?? defaultByStatus(status);
  return new ApiError(browserKind, friendlyMessage(browserKind, msg), status);
}

function defaultByStatus(s: number): ErrorKind {
  if (s === 401) return "unauthorized";
  if (s === 403) return "forbidden";
  if (s === 404) return "not_found";
  if (s === 409) return "conflict";
  if (s === 429) return "rate_limited";
  if (s >= 500)  return "upstream_unavailable";
  return "bad_request";
}
```

> 完整 backend `kind` 列表見 [backend/foundation/15-auth-mechanism.md#機制層錯誤回應對應](../../../../backend/docs/specs/foundation/15-auth-mechanism.md#機制層錯誤回應對應) 與 [backend/features/auth-feature-spec.md#政策層錯誤回應對應](../../../../backend/docs/specs/features/auth-feature-spec.md#政策層錯誤回應對應)。新增 backend kind 必須同步加進上表。

`lib/bff.ts` 收到 backend non-2xx response 時呼叫 `mapBackendError` 並 throw。

---

## Browser 端錯誤分類

`lib/api.ts` 統一將 BFF 回應的 non-2xx 包成 `ApiError` re-throw。Component 端：

```tsx
import { useState } from "react";
import { isApiError } from "@/lib/error";

function LoginForm() {
  const [error, setError] = useState<string | null>(null);

  async function submit(email: string, pwd: string) {
    try {
      await apiFetch("/auth/login", { method: "POST", body: { email, pwd } });
    } catch (e) {
      if (isApiError(e)) {
        switch (e.kind) {
          case "unauthorized":
            setError(e.message);
            break;
          case "rate_limited":
            setError("操作過於頻繁，請稍候再試");
            break;
          default:
            setError(e.message);
        }
      } else {
        setError("網路錯誤，請稍後重試");
      }
    }
  }
  // ...
}
```

---

## Error Boundary 策略

| 層級 | 處理對象 | 動作 |
|------|---------|------|
| Component 內 try/catch | 預期錯誤（form submit、API 失敗） | 顯示 inline 錯誤 |
| `app/error.tsx`（Next.js Error Boundary） | 未預期 render 錯誤 | 顯示「發生錯誤」+ retry 按鈕 |
| `app/global-error.tsx` | 連 layout 都壞 | 最低限度 fallback |

### `app/error.tsx` 骨架

```tsx
"use client";
export default function ErrorPage({ error, reset }: { error: Error; reset: () => void }) {
  return (
    <div role="alert">
      <h2>發生錯誤</h2>
      <p>請重試或回到首頁</p>
      <button onClick={reset}>重試</button>
    </div>
  );
}
```

**不要**顯示 `error.message` 給使用者 —— 內容可能含開發訊息。

---

## 測試策略

| 對象 | 案例 |
|------|------|
| `ApiErrors` 工廠完整性 | 每個 `ErrorKind` 都有對應工廠;每個工廠回傳的 `.kind` / `.status` 與表格定義一致(table-driven,鎖住「列舉 ↔ 工廠」不變式) |
| `ApiError.toBody()` | kind / message / details 正確輸出 |
| `isApiErrorBody` | 合法 envelope → true;缺欄位 / 型別錯 / null / 字串 → false |
| `mapBackendError` | 每個 backend kind 對應到正確 browser kind(table-driven);status 500 → upstream_unavailable;409 → conflict |
| `mapBackendError` refresh_reused | kind = `session_revoked`(不是 unauthorized) |
| `mapBackendError` invalid_credentials | kind = `unauthorized`(login 用) |
| `mapBackendError` invalid_visitor | kind = `invalid_visitor`(訪客 cookie 簽章不符;前端清 vid 重試) |
| `writeError` | `ApiError` → 對應 status;非 `ApiError` → 500 + internal kind;5xx 必呼叫 logger.error |
| Route Handler 整合 | 模擬 throw `ApiErrors.unauthorized()` → 401 body 含 kind |

---

## 相關文件

- [backend/04-apperror.md](../../../../backend/docs/specs/foundation/04-apperror.md) — Backend 錯誤型別
- [04-api-client.md](./04-api-client.md) — Browser 端如何 throw / catch `ApiError`
- [09-route-handler.md](./09-route-handler.md) — Route Handler 慣例
- [11-logging.md](./11-logging.md) — 5xx logging 規範
