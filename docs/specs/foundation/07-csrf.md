# 07 — CSRF（`lib/csrf.ts`）

## 目的

Synchronizer Token Pattern：

- BFF 在登入時產生 CSRF Token，存進 Session、同時以 non-HttpOnly Cookie 暴露給 browser
- Browser 在每個 mutating request 從 Cookie 讀 token 放進 `X-CSRF-Token` Header
- BFF 對 Session 內的副本比對

> 與 Session 為兄弟模組：Session 管「我是誰」、CSRF 管「這個請求是不是這個我發的」。

---

## 為什麼需要 CSRF Token

Session Cookie 是 HttpOnly + SameSite=Lax，已能擋下大部分跨站攻擊：

| 攻擊 | SameSite=Lax 是否擋 |
|------|---------------------|
| `<img src="/api/transfer">` | ✓ 擋 |
| `<form method=POST>` 從第三方 submit | ✓ 擋 |
| `fetch("/api/...", { credentials: "include" })` 跨 origin | ✓ 擋（Cookie 不會帶） |
| **同站 sub-domain 上的 XSS 帶 cookie** | ✗ 不擋 |
| **使用者點外站連結（GET）然後 BFF 重導觸發 POST** | ✗ Edge case |

CSRF Token 作為**額外一道防線**，確保即使有以上邊緣情境，攻擊者也拿不到 Token（因為它需要透過 JS 從 cookie 讀出）。**Defense in depth**，不是備援。

---

## Token 規格

| 屬性 | 值 |
|------|----|
| 長度 | 32 byte 隨機，`base64url` 編碼（43 字元） |
| 演算法 | `crypto.randomBytes(32)` |
| TTL | 與 Session 同步 |
| Header 名稱 | `X-CSRF-Token` |
| Cookie 名稱 | `helpzy.csrf` |
| Cookie 屬性 | **non-HttpOnly**、Secure（prod）、SameSite=Lax、Path=/ |

### 為什麼 CSRF Cookie 是 non-HttpOnly

需要被 browser JS 讀取後送進 Header。**這是 Synchronizer Token Pattern 的標準做法，不是漏洞**：即使被 XSS 讀到，攻擊者要發起跨站請求仍需把 token 送到自己控制的端點 — 但 SameSite Cookie 跨站不帶 → 沒 Session ID → backend 拒絕。兩者必須同時被竊取才能組合攻擊。

---

## CSRF Cookie 擁有規則(Active 軌道擁有)

`helpzy.csrf` 是**單一**共享 cookie,被 Session 與 Visitor 兩條身分軌道共用。為避免互相覆蓋,規範**唯一擁有者**:

```
sid 存在? → Session 擁有 csrf(verifyCsrf 走 session-bound 比對)
sid 不存在?
  ├─ vid 存在 → Visitor 擁有 csrf(verifyCsrfStateless 走 double-submit 比對)
  └─ 兩者皆無 → 無擁有者(ensureVisitor 觸發後 visitor 取得擁有權)
```

| 操作 | 寫 csrf? | 清 csrf? |
|------|----------|---------|
| `createSession`(login) | ✅ 寫 session csrf | — |
| `destroySession`(logout) | — | ❌ 不清 csrf(由 caller 依 vid 決定 swap / 清) |
| `ensureVisitor`(sid 在) | ❌ 不寫 csrf(session 擁有) | — |
| `ensureVisitor`(sid 不在) | ✅ 寫 visitor csrf | — |
| `clearVisitorCookies`(sid 在) | — | ❌ 不清 csrf(session 擁有) |
| `clearVisitorCookies`(sid 不在) | — | ✅ 清 csrf |

完整推理見 [decisions/csrf-cookie-ownership.md](../../decisions/csrf-cookie-ownership.md)。實作細節在 [06-session.md](./06-session.md)、[14-visitor.md](./14-visitor.md)。

### 為何 verify 路徑分流

雖然 cookie 共用,但**比對方式不同**:

| 軌道 | Verify 函式 | 比對 |
|------|------------|------|
| Session active | `verifyCsrf(req, session)` | header === `session.csrfToken`(Redis 內副本) |
| Visitor only | `verifyCsrfStateless(req)` | header === cookie 值(stateless double-submit) |

→ Route Handler 必須依擁有者選對 verify 函式。一般 endpoint 由 `withAuth` 自動走 `verifyCsrf`;雙模式端點(`/api/chat/ws-ticket`)依「優先 sid」規則分流。

---

## 介面

```ts
// lib/csrf.ts
import "server-only";

/**
 * 產生新 CSRF Token。在 createSession 時呼叫。
 */
export function generateCsrfToken(): string;

/**
 * 組 Set-Cookie 字串。
 */
export function csrfCookie(token: string, ttlSec: number): string;

/**
 * 清除 CSRF Cookie（登出時）。
 */
export function clearCsrfCookie(): string;

/**
 * 從 NextRequest 取出 Header 中的 token，與 session.csrfToken 比對。
 * - 比對方式：timingSafeEqual
 * - 不符 → 拋 ApiErrors.csrfInvalid()
 * - 用於：已登入身分（有 Session）
 */
export function verifyCsrf(req: NextRequest, session: Session): void;

/**
 * 訪客模式的 double-submit 驗證：
 * - Cookie 中的 helpzy.csrf 與 Header 的 X-CSRF-Token 必須相符
 * - 不符 → 拋 ApiErrors.csrfInvalid()
 * - 用於：匿名訪客身分（無 Session）
 */
export function verifyCsrfStateless(req: NextRequest): void;
```

---

## 實作要點

### 1. Token 產生

```ts
import { randomBytes } from "node:crypto";
export function generateCsrfToken(): string {
  return randomBytes(32).toString("base64url");
}
```

### 2. Cookie 字串組裝

```ts
import { serverEnv } from "@/lib/env.server";

export function csrfCookie(token: string, ttlSec: number): string {
  const secure = serverEnv.NODE_ENV === "production" ? "; Secure" : "";
  return `helpzy.csrf=${token}; Path=/; Max-Age=${ttlSec}; SameSite=Lax${secure}`;
}

export function clearCsrfCookie(): string {
  return "helpzy.csrf=; Path=/; Max-Age=0; SameSite=Lax";
}
```

> **特別注意**：不加 `HttpOnly`。

### 3. 驗證

```ts
import { timingSafeEqual } from "node:crypto";
import { ApiErrors } from "@/lib/error";

export function verifyCsrf(req: NextRequest, session: Session): void {
  // GET / HEAD / OPTIONS 不需要驗
  const method = req.method.toUpperCase();
  if (method === "GET" || method === "HEAD" || method === "OPTIONS") return;

  const header = req.headers.get("x-csrf-token") ?? "";
  if (!header) throw ApiErrors.csrfInvalid();

  const a = Buffer.from(header);
  const b = Buffer.from(session.csrfToken);
  if (a.length !== b.length || !timingSafeEqual(a, b)) {
    throw ApiErrors.csrfInvalid();
  }
}
```

### 4. 訪客模式：double-submit cookie

匿名訪客沒有 Session，無法走 Synchronizer Token Pattern。退而採用 **double-submit cookie**：

```ts
export function verifyCsrfStateless(req: NextRequest): void {
  const method = req.method.toUpperCase();
  if (method === "GET" || method === "HEAD" || method === "OPTIONS") return;

  const cookie = req.cookies.get("helpzy.csrf")?.value ?? "";
  const header = req.headers.get("x-csrf-token") ?? "";
  if (!cookie || !header) throw ApiErrors.csrfInvalid();

  const a = Buffer.from(header);
  const b = Buffer.from(cookie);
  if (a.length !== b.length || !timingSafeEqual(a, b)) {
    throw ApiErrors.csrfInvalid();
  }
}
```

**安全性權衡：**

| 性質 | Session-bound | Stateless（訪客） |
|------|---------------|------------------|
| 防 XSS 影響範圍 | 同 | 同（兩者都靠 SameSite + CSP） |
| 防 CSRF | ✅ 強（攻擊者需同時取得 Session 與 Token） | ✅ 中（配合 SameSite=Lax 足夠擋一般情境） |
| 操作複雜度 | 需要 Session store | 不需要 |

訪客本身是「身分弱」的場景（沒有實質後端資源可被攻擊），double-submit 的強度足夠匹配風險。

> Visitor 在 BFF 首次自簽時必須同步 set `helpzy.csrf` cookie（non-HttpOnly）— 由 [14-visitor.md](./14-visitor.md) 的 `ensureVisitor` / `issueVisitorCookie` 統一處理,呼叫端不必分開組合。

### 5. 為什麼不用 double-submit + HMAC

OWASP 也建議 **HMAC-based double-submit**（不存 server side、token 是 `HMAC(secret, sessionId)`）。本專案不採用，因為：

- Synchronizer Token Pattern 需要查 Session（本來就要查），多比對一個欄位幾乎零成本
- HMAC double-submit 在 secret 輪換時整體 token 失效，operational 風險較高
- 本專案已有 Redis 做 Session store，沒有「無狀態」需求

---

## Route Handler 慣用模式

```ts
import { requireSession } from "@/lib/session";
import { verifyCsrf } from "@/lib/csrf";

export async function POST(req: NextRequest) {
  try {
    const session = await requireSession(req);
    verifyCsrf(req, session);

    // ...業務邏輯
  } catch (e) {
    return writeError(e);
  }
}
```

### 包成 middleware-ish helper

進階用法：把「Session + CSRF」合成一個 `withAuth`，見 [09-route-handler.md](./09-route-handler.md#withauth-helper)。

---

## Browser 端的 Token 取用

由 [04-api-client.md](./04-api-client.md) 的 `lib/csrf-cookie.ts` 負責從 cookie 讀，送進 Header。client 不需要做其他事。

> CSRF 流程中 client 端的唯一責任：「每次 mutating fetch，從 cookie 抓 token 放進 header」。`apiFetch` 已自動處理。

---

## 守則

| 守則 | 理由 |
|------|------|
| CSRF Cookie 必須 non-HttpOnly | Synchronizer Token Pattern 需 JS 讀取 |
| GET / HEAD / OPTIONS 不驗 | 這些 method 不該有副作用，CSRF 不適用 |
| 用 `timingSafeEqual` 比對 | 防 timing attack |
| 失敗一律 throw `ApiErrors.csrfInvalid()` | 統一錯誤格式 |
| Cookie 寫 / 清前必查另一軌道擁有狀態 | 防止 ensureVisitor / clearVisitorCookies / destroySession 撞死活著的擁有者。詳見 [decisions/csrf-cookie-ownership.md](../../decisions/csrf-cookie-ownership.md) |

---

## 測試策略

| 對象 | 案例 |
|------|------|
| `generateCsrfToken` | 長度 43、兩次呼叫不重複 |
| `csrfCookie` | production: 含 Secure；development: 不含 |
| `clearCsrfCookie` | Max-Age=0 |
| `verifyCsrf` GET | 不驗，不拋錯 |
| `verifyCsrf` POST + header 與 session 匹配 | OK |
| `verifyCsrf` POST + header 缺 | throw csrfInvalid |
| `verifyCsrf` POST + header 不符 | throw csrfInvalid |
| `verifyCsrf` 攻擊：超長 header → length mismatch | throw csrfInvalid（不 panic） |

---

## 相關文件

- [bff-auth-spec.md](../bff-auth-spec.md) — CSRF 在跨服務契約中的位置
- [06-session.md](./06-session.md) — Session 內存 CSRF Token
- [14-visitor.md](./14-visitor.md) — 訪客模式 stateless CSRF cookie 與 vid 配對發放
- [04-api-client.md](./04-api-client.md) — Browser 端 `X-CSRF-Token` 自動注入
- [09-route-handler.md](./09-route-handler.md) — Route Handler 使用慣例
