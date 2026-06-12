# 14 — Visitor（`lib/visitor.ts`）

## 目的

匿名訪客身分管理：

- 簽發 / 解析 `helpzy.vid` cookie（HMAC，與 backend `pkg/auth/signedid.go` 共用 secret）
- 與 [07-csrf](./07-csrf.md) 的 stateless double-submit pattern 配對寫入
- 提供「兩種身分軌道（Session + Visitor）」並存時的 helper

> 跨服務契約見 [bff-auth-spec.md#匿名訪客（visitor）例外](../bff-auth-spec.md#匿名訪客visitor例外)。本檔規範 BFF 端的實作介面。

---

## 設計原則

| 原則 | 實踐 |
|------|------|
| **Stateless** | Visitor 不查 Redis，不存 server side state；身分完全寫在 HMAC 簽章的 cookie 內 |
| **BFF 自簽** | BFF 已持有 `VISITOR_COOKIE_SECRET`（與 backend 同值），自簽免一次 RTT |
| **不在 middleware 自動發** | 避免「使用者只是看一下首頁」就被植入 cookie，降低 GDPR 風險；改在實際需要訪客身分的 endpoint 內發 |
| **同步發 CSRF cookie** | 訪客模式採 stateless double-submit，需 `helpzy.csrf` cookie；發 vid 時順帶發 csrf，避免分散 |
| **登出 vid 預設保留** | 讓登出後仍能延續舊對話（`conversations.visitor_id` 還在） |

### 為何兩種身分軌道可並存

```
                      ┌──────────────────────┐
                      │   Browser             │
                      │                       │
   ┌─ helpzy.sid ─────│  ↑                   │
   │  (Session)       │  ├─ 已登入：兩個都有   │
   │                  │  │                   │
   └─ helpzy.vid ─────│  ↓                   │
      (Visitor)       │  └─ 未登入：只有 vid  │
                      └──────────────────────┘
```

| 身分 | Cookie | 用於 |
|------|--------|------|
| Session | `helpzy.sid`（HttpOnly、HMAC） | 已登入功能（REST proxy、agent 端點、auth ws-ticket） |
| Visitor | `helpzy.vid`（HttpOnly、HMAC） | 匿名訪客的 chat（anonymous ws-ticket） |
| Session + Visitor 並存 | 兩者皆有 | 已登入但還沒清除舊 visitor；登入時觸發 link-visitor 後 vid 預設保留 |

---

## Cookie 規格

| 屬性 | 值 |
|------|----|
| 名稱 | `helpzy.vid` |
| 內容 | `base64url(visitorId).base64url(hmac)` — 與 backend `pkg/auth/signedid.go` 簽章相容 |
| HttpOnly | `true` |
| Secure | production 必 `true` |
| SameSite | `Lax` |
| Path | `/` |
| MaxAge | `serverEnv.VISITOR_TTL_SECONDS`（預設 2592000 秒 = 30 天） |

> `VISITOR_COOKIE_SECRET` 與 backend 同值，雙方對等驗章。詳見 [02-config.md](./02-config.md)。

### 為何 Visitor 也用 HttpOnly

訪客的 `helpzy.vid` 沒有 CSRF 風險（CSRF 防護由配對的 `helpzy.csrf` 雙提交負責），純粹是身分識別 cookie。設為 HttpOnly 可以擋下 XSS 偷走 visitor id 的場景。

---

## 介面

```ts
// lib/visitor.ts
import "server-only";
import type { NextRequest } from "next/server";

export interface VisitorIdentity {
  /** 解開後的 visitor ID(unsigned),用於 logging、conversation join key */
  vid: string;
  /** 原始簽名 cookie 值 "id.sig",用於透傳給 backend(backend 同 secret 驗章) */
  cookieValue: string;
}

/**
 * 從 Request 讀取 visitor cookie 並驗 HMAC。
 * - 找不到 / 簽章錯誤 → null
 * - 成功 → { vid, cookieValue }
 */
export function readVisitorCookie(req: NextRequest): VisitorIdentity | null;

/**
 * 簽發新 visitor cookie(低階,**不查 ownership**)。
 * - 內部:`randomBytes(32)` → base64url → HMAC SHA256
 * - 回傳 setCookies 含 `helpzy.vid` + 配對的 stateless `helpzy.csrf`
 *
 * ⚠️ 直接呼叫會無條件覆蓋 `helpzy.csrf`,可能撞死活著的 session csrf。
 * 一般情況下走 `ensureVisitor(req)`,它會檢查 sid 後決定是否寫 csrf。
 */
export function issueVisitorCookie(): {
  identity: VisitorIdentity;
  setCookies: string[];
};

/**
 * 確保 request 有 visitor 身分(高階,**會查 ownership**):
 * - 已有有效 vid → 直接回,setCookies 為空陣列
 * - 缺 / 簽章錯 → 自簽新 vid,並依 sid 狀態決定是否同時發 csrf:
 *     - sid 存在 → 只發 vid(session 擁有 csrf,不可覆蓋)
 *     - sid 不存在 → 同時發 visitor csrf
 *
 * 一定回 identity(不會 throw),caller 拿 setCookies 寫進 response 即可。
 *
 * 詳見 decisions/csrf-cookie-ownership.md。
 */
export function ensureVisitor(req: NextRequest): {
  identity: VisitorIdentity;
  setCookies: string[];
};

/**
 * 產生「清除 visitor 相關 cookies」的 Set-Cookie 字串(Max-Age=0)。
 * 用於 backend 回 `invalid_visitor` 時主動清掉舊 cookie,讓下次請求自簽新的。
 *
 * 依 sid 狀態決定清的範圍:
 *   - sid 存在 → 只清 vid(session 擁有 csrf,不可清)
 *   - sid 不存在 → 清 vid + 清 csrf
 *
 * 詳見 decisions/csrf-cookie-ownership.md。
 */
export function clearVisitorCookies(req: NextRequest): string[];
```

---

## 實作要點

### 1. HMAC 簽章 / 驗章

```ts
import { createHmac, timingSafeEqual, randomBytes } from "node:crypto";
import type { NextRequest } from "next/server";
import { serverEnv } from "@/lib/env.server";
import { generateCsrfToken, csrfCookie, clearCsrfCookie } from "@/lib/csrf";

function sign(id: string): string {
  return createHmac("sha256", serverEnv.VISITOR_COOKIE_SECRET)
    .update(id)
    .digest("base64url");
}

function verify(value: string): string | null {
  const [id, sig] = value.split(".");
  if (!id || !sig) return null;
  const expected = sign(id);
  const a = Buffer.from(sig);
  const b = Buffer.from(expected);
  if (a.length !== b.length) return null;
  return timingSafeEqual(a, b) ? id : null;
}
```

### 2. `readVisitorCookie`

```ts
export function readVisitorCookie(req: NextRequest): VisitorIdentity | null {
  const raw = req.cookies.get("helpzy.vid")?.value;
  if (!raw) return null;
  const vid = verify(raw);
  if (!vid) return null;
  return { vid, cookieValue: raw };
}
```

### 3. `issueVisitorCookie`

```ts
export function issueVisitorCookie(): {
  identity: VisitorIdentity;
  setCookies: string[];
} {
  const vid = randomBytes(32).toString("base64url");
  const cookieValue = `${vid}.${sign(vid)}`;

  const secure = serverEnv.NODE_ENV === "production" ? "; Secure" : "";
  const ttl = serverEnv.VISITOR_TTL_SECONDS;
  const vidCookie = `helpzy.vid=${cookieValue}; Path=/; Max-Age=${ttl}; HttpOnly; SameSite=Lax${secure}`;

  // 同步發 stateless CSRF cookie(double-submit pattern)
  const csrfToken = generateCsrfToken();
  const csrfSetCookie = csrfCookie(csrfToken, ttl);

  return {
    identity: { vid, cookieValue },
    setCookies: [vidCookie, csrfSetCookie],
  };
}
```

### 4. `ensureVisitor`

```ts
export function ensureVisitor(req: NextRequest): {
  identity: VisitorIdentity;
  setCookies: string[];
} {
  const existing = readVisitorCookie(req);
  if (existing) return { identity: existing, setCookies: [] };

  // 簽發新 vid
  const vid = randomBytes(32).toString("base64url");
  const cookieValue = `${vid}.${sign(vid)}`;
  const secure = serverEnv.NODE_ENV === "production" ? "; Secure" : "";
  const ttl = serverEnv.VISITOR_TTL_SECONDS;
  const vidCookie = `helpzy.vid=${cookieValue}; Path=/; Max-Age=${ttl}; HttpOnly; SameSite=Lax${secure}`;

  // CSRF ownership 檢查:sid 在 → 不寫 csrf(session 擁有)
  const hasSid = !!req.cookies.get("helpzy.sid")?.value;
  const setCookies = hasSid
    ? [vidCookie]
    : [vidCookie, csrfCookie(generateCsrfToken(), ttl)];

  return { identity: { vid, cookieValue }, setCookies };
}
```

### 5. `clearVisitorCookies`

```ts
export function clearVisitorCookies(req: NextRequest): string[] {
  const vidClear = "helpzy.vid=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax";

  // CSRF ownership 檢查:sid 在 → 不清 csrf(session 擁有)
  const hasSid = !!req.cookies.get("helpzy.sid")?.value;
  return hasSid ? [vidClear] : [vidClear, clearCsrfCookie()];
}
```

---

## Route Handler 使用模式

### 訪客可走的 endpoint（如 `/api/chat/ws-ticket`）

```ts
import { ensureVisitor } from "@/lib/visitor";
import { verifyCsrfStateless } from "@/lib/csrf";
import { issueAnonymousWSTicket } from "@/lib/ws-ticket";

// 訪客流程
const { identity, setCookies } = ensureVisitor(req);
verifyCsrfStateless(req); // cookie vs header double-submit

const ticket = await issueAnonymousWSTicket({
  visitorCookieValue: identity.cookieValue,
  origin,
  clientIp,
});

const res = new NextResponse(JSON.stringify(ticket), {
  status: 200,
  headers: { "Content-Type": "application/json" },
});
for (const c of setCookies) res.headers.append("Set-Cookie", c);
return res;
```

> 完整 handler(含 sid 優先 / agent 必須登入 / 兩者皆無自簽)見 [ws-ticket-spec.md](../ws-ticket-spec.md#bff-route-handler)。

### Backend 回 `invalid_visitor` 時的恢復

```ts
// chat-spec 的「申請 ticket 401 含 invalid_visitor → 清 vid 後重試」
import { clearVisitorCookies } from "@/lib/visitor";

const res = new NextResponse(/* error body */, { status: 401 });
// 傳 req:clearVisitorCookies 會檢查 sid,sid 在就不清 csrf(session 擁有)
for (const c of clearVisitorCookies(req)) res.headers.append("Set-Cookie", c);
return res;
```

下次 request 進來時 `ensureVisitor` 會自簽新 vid。

---

## Session + Visitor 並存時的處理

`/api/chat/ws-ticket` 是唯一可能同時收到兩種 cookie 的端點。優先序：

| 情境 | BFF 處理 |
|------|---------|
| 同時有 sid + vid | **優先 sid**(走 auth ws-ticket),忽略 vid |
| 只有 vid | 走 anonymous ws-ticket |
| 兩者皆無 | `ensureVisitor` 自簽 vid → anonymous |
| 登入時 request 帶 vid | 觸發 [link-visitor 子流程](../bff-auth-spec.md#link-visitor-子流程);**vid cookie 保留**讓登出後能延續舊對話 |
| 登出 | 清 sid;vid 保留(除非顯式清除) |

---

## 並存的生命週期狀態機

兩條軌道 TTL 獨立(sid 30 天 sliding、vid 30 天 fixed),會出現「一個還活著、一個已死」的中間狀態。下表是 `/api/chat/ws-ticket` 收到請求時 BFF 的完整決策矩陣:

| Sid 狀態 | Vid 狀態 | BFF 行為 | 使用者感受 |
|---------|---------|---------|----------|
| Active(Redis hit) | Active(HMAC ok) | 走 `issueAuthWSTicket` + `touchSession`;忽略 vid | 已登入,正常使用 |
| Active | Missing / Invalid | 走 `issueAuthWSTicket` + `touchSession` | 已登入(訪客身分歷史不可達) |
| Missing / Invalid sig | Active | `ensureVisitor` 通過原 vid → 走 `issueAnonymousWSTicket` | 視為訪客,延續匿名對話 |
| Missing / Invalid sig | Missing / Invalid | `ensureVisitor` 自簽新 vid → 走 `issueAnonymousWSTicket` | 全新訪客,無歷史 |
| Expired(Redis miss,有 sid cookie) | Active | 同「Missing sid」分支;同 response 多帶 `Set-Cookie: helpzy.sid=; Max-Age=0` 清除殘 cookie | 視為訪客,前端下次受保護操作會收 `unauthorized` 引導登入 |
| Active | Expired vid cookie 但被 browser 視為已過期(瀏覽器不送出) | 等同 "Missing vid";不需特別處理 | 已登入,訪客歷史將透過下次 `ensureVisitor` 新簽脫鉤 |
| Active(`role` ≠ `body.origin`) | 任意 | **預擋 403 `originRoleMismatch`**(BFF defense in depth,不打 backend) | 收到 403,前端應顯示權限錯誤。詳見 [decisions/ws-ticket-authz-defense-in-depth.md](../../decisions/ws-ticket-authz-defense-in-depth.md) |

### 邊界規則

| 規則 | 後果 / 理由 |
|------|------------|
| Sid 簽章合法但 Redis miss(過期被 evict 或 manual delete) | `getSession` 回 null → 與「無 sid」同分支;**額外**送一條 `Max-Age=0` 清掉殘 cookie 避免下次重複 miss |
| Vid 簽章合法但 backend 回 `invalid_visitor`(secret 漂移 / DB 端 vid blacklist) | 上層 Route Handler 收 `ApiError("invalid_visitor")` → 呼叫 `clearVisitorCookies(req)` 回 401;前端重試時 `ensureVisitor` 簽新 vid → 匿名歷史脫鉤(預期行為,使用者重新成為「新訪客」) |
| Session active 期間 vid 過期 | 不主動處理;`touchSession` 只延 sid,**不延 vid**(兩軌獨立);使用者下次登出後若 vid 也死了,匿名歷史就拿不回(可接受 — 已登入帳號才是主軌) |
| Sid 與 vid 都 active,但 vid 已 link 到**另一個** user | Backend `link-visitor` 在 login 時是 `customer_id IS NULL` only;此情境下 link 會 no-op,backend 回 200 但 0 rows updated。BFF 不感知 |
| 同一 browser 重複登入(已有 sid 又走 `/api/auth/login`) | 視同新登入:覆蓋 sid cookie(舊 Session Redis key 自然 evict 或被新 Session 取代,但**不主動 destroy 舊 sid**);若 vid 在,照樣觸發 link-visitor |

### WS 連線進行中身分變化

| 變化 | WS 連線是否中斷 |
|------|----------------|
| Sid expired during open WS | **不中斷**(ticket 已 consume,WS 自主握住身分);下次申請新 ticket 才會 fail |
| Vid expired during open WS | **不中斷**(同上);下次匿名 ticket 申請會用新 vid → 等於新訪客 |
| 使用者在另一 tab 登出 | sid cookie 被清 → 此 tab 下次 ws-ticket 申請走 anonymous(若 vid 還在) |
| 使用者在另一 tab 登入 | sid cookie 被覆蓋 → 此 tab 下次 ws-ticket 申請走 auth(身分悄悄切換);UX 上前端應監聽 `helpzy.sid` 變化或在 WS reconnect 時重新探測 |

> 「使用者跨 tab 切換身分」 的 UX 處理屬於前端 chat 模組職責,本檔只規範 BFF 端的 cookie / Session 行為。詳見 [chat-spec.md](../chat-spec.md) reconnect 邏輯。

---

## 不變式：Visitor 不能做什麼

| 限制 | 理由 |
|------|------|
| 不能申請 `agent` origin 的 ws-ticket | Agent 必須登入(authn 層:route handler 在分流前 throw `unauthorized`);backend 仍兜底回 `origin_role_mismatch`,不依賴 BFF 預擋 |
| 不能呼叫除 chat / ws-ticket 以外的 REST endpoint | `requireSession` 會擋下 |
| 不能跨裝置同步(無 server side store) | 是設計的取捨;要跨裝置就註冊 |

完整 backend visitor 規格見 [backend/features/auth-feature-spec.md#visitorid-業務型別](../../../../backend/docs/specs/features/auth-feature-spec.md#visitorid-業務型別)。

---

## 守則

| 守則 | 理由 |
|------|------|
| `import "server-only"` 必加 | 防止 client bundle 看到 secret 或 sign 函式 |
| 用 `timingSafeEqual` 比簽章 | 防 timing attack |
| 不在 middleware 自動發 vid | GDPR / 隱私風險;只在實際需要的 endpoint 發 |
| 發 vid 必同時發 stateless csrf cookie(**僅在 sid 不存在時**) | 否則訪客的 mutating request 無 cookie 可比對;但 sid 在就由 session 擁有 csrf,不可覆蓋。詳見 [decisions/csrf-cookie-ownership.md](../../decisions/csrf-cookie-ownership.md) |
| 透傳給 backend 用 `cookieValue`(含簽章) | Backend 要驗章才能信任 |
| Logging / log 不寫完整 cookieValue | 含簽章視同憑證;最多寫 `vid.slice(0,4)+"***"`,redact 已涵蓋 |

---

## 測試策略

| 對象 | 案例 |
|------|------|
| `sign` / `verify` round-trip | 簽章一致;被竄改的 sig → null;空字串 → null;secret 不同 → null |
| `readVisitorCookie` | 缺 cookie → null;格式錯 → null;簽章錯 → null;正常 → `{vid, cookieValue}` |
| `issueVisitorCookie` | `vid` 長度 43;`setCookies` 含 helpzy.vid (HttpOnly) + helpzy.csrf (non-HttpOnly);production 兩者皆 Secure |
| `ensureVisitor` 已有 | 回原 identity、setCookies 空 |
| `ensureVisitor` 缺 / 簽錯,無 sid | 回新 identity、setCookies 兩條(vid + csrf) |
| `ensureVisitor` 缺 / 簽錯,**有 sid** | 回新 identity、setCookies **只含 vid**(不撞 session csrf) |
| `clearVisitorCookies` 無 sid | 兩條 Set-Cookie(vid + csrf)皆 `Max-Age=0` |
| `clearVisitorCookies` **有 sid** | **只含 vid clear**,不清 csrf(不撞 session csrf) |
| `cookieValue` 透傳格式 | 與 `id.sig` 一致,backend 用同 secret 能驗章(契約測試,可選) |

工具:`vi.stubEnv("VISITOR_COOKIE_SECRET", ...)` + 自製 `NextRequest` 工廠。

---

## 相關文件

- [bff-auth-spec.md#匿名訪客（visitor）例外](../bff-auth-spec.md#匿名訪客visitor例外) — 跨服務契約
- [ws-ticket-spec.md](../ws-ticket-spec.md) — Route Handler 整合
- [07-csrf.md](./07-csrf.md) — `verifyCsrfStateless`、`csrfCookie`、`generateCsrfToken`
- [decisions/csrf-cookie-ownership.md](../../decisions/csrf-cookie-ownership.md) — 為何 `ensureVisitor` / `clearVisitorCookies` 要看 sid 決定 csrf 處理
- [02-config.md](./02-config.md) — `VISITOR_COOKIE_SECRET` / `VISITOR_TTL_SECONDS`
- [13-security-headers.md](./13-security-headers.md#cookie-安全屬性回顧) — Cookie 安全屬性彙整
- [backend/features/auth-feature-spec.md](../../../../backend/docs/specs/features/auth-feature-spec.md) — Backend visitor 業務型別
