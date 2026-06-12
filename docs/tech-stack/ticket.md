# Ticket（一次性短期令牌）

> **本文件聚焦在「ticket 是什麼、如何運作、本專案如何使用」。**
> 「為何選擇 ticket 模式而非 BFF 全程代理 WS」的選型理由見 [`decisions/websocket-ticket-pattern.md`](../decisions/websocket-ticket-pattern.md)。

## 介紹

Ticket 是一種**短期、單次使用、不可解析**的令牌（opaque token），用來授權某個特定的「一次性敏感動作」，而**不暴露長期憑證**。在前端的角度，它是一個「拿了就用、用完就丟」的字串，瀏覽器只負責正確取得、不檢查內容、不快取、不重用。

### 為什麼前端需要這個概念？

本專案採用 [BFF 架構](../specs/bff-auth-spec.md)：

- 瀏覽器只持有 Session Cookie，**永遠不持有 JWT**
- REST 請求由 BFF 透明代理時注入 `Authorization: Bearer <jwt>`

這個模型在 REST 上完美運作，但 **WebSocket 升級時瀏覽器無法請 BFF 注入 header**（若 WS 全程走 BFF 代理，Next.js 需要長連線握住每條 socket，部署與資源都不划算 —— 詳見 [WebSocket Ticket Pattern](../decisions/websocket-ticket-pattern.md)）。

矛盾來了：
- WS 升級時瀏覽器必須帶**某個** credential
- 該 credential 不能是長期 JWT（會破壞 BFF 不變式）
- 該 credential 必須**極短壽命** + **單次使用**，否則洩漏成本太高

Ticket 正好補上這個缺口：BFF 簽發一張 30 秒、單次、僅能升 WS 的 opaque 字串給瀏覽器持有，用完即廢。

### 前端「使用 ticket」的標準模式

```ts
// 1. 申請（走 BFF，受 Session + CSRF 保護）
const { ticket } = await fetch("/api/chat/ws-ticket", {
  method: "POST",
  credentials: "same-origin",
  headers: { "X-CSRF-Token": csrf },
  body: JSON.stringify({ origin: "customer" }),
}).then(r => r.json());

// 2. 立即使用（直連 backend WS）
const ws = new WebSocket(
  `${WS_URL}/api/v1/ws/customer?ticket=${encodeURIComponent(ticket)}`
);

// 3. 不快取、不重用；丟失後重新申請
```

**三條鐵則**：拿到立即用、不寫進 storage、斷線重連重新申請。

---

## 這個專案用在哪裡

目前單一用途：**WebSocket 升級**。涉及兩個層次：BFF Route Handler 端與 Browser 端。

### 元件對照

| 角色 | 路徑 | 責任 |
|------|------|------|
| BFF helper | `lib/ws-ticket.ts` | 包裝「Session → 用 JWT 向 backend 換 ticket」邏輯 |
| BFF Route Handler | `app/api/chat/ws-ticket/route.ts` | `POST /api/chat/ws-ticket`，驗 Session + CSRF 後委派 helper |
| Browser 連線 helper | `lib/chat/connect.ts`（或 `useChatSocket` 內部） | 申請 ticket → 開 WS |
| WS hook | `lib/chat/socket.ts` `useChatSocket(...)` | 重連時自動重新申請 |

### 完整流程

```
Browser              Next.js BFF                Go Backend
  │                       │                          │
  │ POST /api/chat/ws-ticket                         │
  │ Cookie + X-CSRF-Token │                          │
  │ { origin: "customer" }│                          │
  │──────────────────────►│                          │
  │                       │ POST /api/v1/auth/ws-ticket
  │                       │ Authorization: Bearer <jwt>
  │                       │ { origin: "customer" }   │
  │                       │─────────────────────────►│
  │                       │                          │
  │                       │   { ticket, expires_in } │
  │                       │◄─────────────────────────│
  │ { ticket, expiresIn } │                          │
  │◄──────────────────────│                          │
  │                       │                          │
  │ WSS /api/v1/ws/customer?ticket=...&conversation_id=...
  │──────────────────────────────────────────────────►
  │                                       Backend GETDEL ws_ticket:{token}
  │                                       驗 origin / IP / family revocation
  │                                       通過 → Upgrade
  │◄──────────────────────────────────────────────────
```

詳細契約見 [ws-ticket-spec.md](../specs/ws-ticket-spec.md)。

### Browser 端使用範例

```ts
// lib/chat/connect.ts
export async function connectChat(
  conversationId: string,
  origin: "customer" | "agent",
): Promise<WebSocket> {
  // 1. 申請 ticket（短壽、用完即廢）
  const res = await fetch("/api/chat/ws-ticket", {
    method: "POST",
    credentials: "same-origin",
    headers: {
      "Content-Type": "application/json",
      "X-CSRF-Token": getCsrfToken(),
    },
    body: JSON.stringify({ origin }),
  });
  if (!res.ok) throw new ChatAuthError(res.status);
  const { ticket } = await res.json();

  // 2. 立即用於升級
  const url = new URL(`${process.env.NEXT_PUBLIC_WS_URL}/api/v1/ws/customer`);
  url.searchParams.set("ticket", ticket);
  url.searchParams.set("conversation_id", conversationId);
  return new WebSocket(url.toString());
}
```

### BFF Route Handler 範例

```ts
// app/api/chat/ws-ticket/route.ts
export async function POST(req: NextRequest) {
  const session = await requireSession(req);
  if (!session) return NextResponse.json({ code: "unauthorized" }, { status: 401 });
  if (!verifyCsrf(req, session)) return NextResponse.json({ code: "csrf_invalid" }, { status: 403 });

  const { origin } = await req.json();
  if (origin !== "customer" && origin !== "agent") {
    return NextResponse.json({ code: "bad_request" }, { status: 400 });
  }

  const clientIp = (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim();
  const ticket = await issueWSTicket(session.id, origin, clientIp);
  return NextResponse.json(ticket);
}
```

BFF 不存任何 ticket、不快取、不在 response 額外帶 cookie 內容。**只是中繼**。

### 重連時的處理

```ts
// lib/chat/socket.ts（useChatSocket 內節錄）
async function reconnect(attempt: number) {
  const delay = Math.min(1000 * 2 ** attempt, 30000);
  await sleep(delay);
  // 每次重連都呼叫 connectChat（內部會申請新 ticket）
  return connectChat(conversationId, origin);
}
```

舊 ticket **不**保留、不重試。WS 一旦關閉，記憶體中的 ticket 變數立即離開作用域。

---

## 為什麼使用這個技術

### 1. 保留 BFF 核心不變式

| 不變式 | 是否仍成立 | 替代手段 |
|--------|----------|--------|
| 瀏覽器永遠不持有長期 JWT | ✅ | Ticket 是 30s/單次/不可解析 |
| 瀏覽器不持有 Session 內容 | ✅ | Ticket 是 opaque 字串 |
| Mutating action 受 CSRF 保護 | ✅ | 「申請 ticket」本身就是 mutating，走 BFF + CSRF |

只用 BFF 代理 WS 撐不住長連線；只用瀏覽器持有 JWT 撐不住安全；兩者組合（BFF for REST + Ticket for WS upgrade）才完整。

### 2. URL query 安全性可接受

Ticket 在 WS 升級時放 query string。配合 wss：
- **不會** 出現在 `Referer` 給第三方（WS 沒 referrer）
- **不會** 被 service worker / `fetch` 攔截到（WS 是獨立 transport）
- **可能** 留在伺服器 access log → 由 backend 規範不寫 ticket 全文

長度短（43 字元）也降低 log 噪音與意外被截圖機率。

### 3. 即使被瀏覽器擴充竊取，影響可控

惡意擴充能讀 `fetch` response body。Ticket 雖然會被讀到，但攻擊者拿到後：
- 必須在 30 秒內用掉
- 必須匹配發行時的 origin（customer / agent）
- 若啟用 IP binding，還必須在相同 IP

對比若瀏覽器持有 JWT 的話，攻擊者得到的是「數小時可任意呼叫所有 API」的權限。

### 4. 與 React 19 / Next.js 模式相容

- BFF Route Handler 標準 `POST` endpoint，沿用既有 Session + CSRF 中介層
- Browser 端用 `fetch` 申請、`new WebSocket()` 連線，沒有任何特殊 API
- `useChatSocket` 內部封裝後，React component 只需呼叫 hook，不需要意識到 ticket 的存在

### 5. 不需要前端管理 token 生命週期

Browser 拿到 ticket 立即用，「過期 / 撤銷 / refresh」全在 backend Redis 處理。對比若用短期 JWT，前端需要解析 `exp`、考慮時鐘漂移、安排提前 refresh —— ticket 模式徹底避免這些。

---

## 注意事項

### 1. 絕對不要寫入 `localStorage` / `sessionStorage` / `IndexedDB`

```ts
// ✗ 嚴禁
localStorage.setItem("wsTicket", ticket);

// ✗ 嚴禁
useState(ticket);  // 留在 React state 跨 component 共享
```

Ticket 只該存在於「即將建立 WS 連線的那行程式碼」的區域變數內。一旦 WebSocket 物件建立，**ticket 變數立即離開作用域，被 GC 回收**。

### 2. 不要在 console.log / Sentry breadcrumb 輸出完整 ticket

開發 debug 時也要忍住。需要追蹤改記 `ticket.slice(0, 8) + "..."` 即可，或乾脆只 log boolean「拿到 / 沒拿到」。

### 3. 不要透過 URL hash 或 query 傳給子頁面 / iframe

```ts
// ✗ 危險：瀏覽歷史會保留
location.search = `?ticket=${ticket}`;

// ✗ 危險：iframe 拿到後可外洩
iframe.src = `/embed?ticket=${ticket}`;
```

Ticket 的合法目的地**只有一個**：`new WebSocket(...)`。

### 4. 不要重用：每次重連申請新 ticket

WS `onclose` 觸發後，舊 ticket 視同失效（即使 30s 內），**不能**用於重連。`useChatSocket` 內部必須呼叫 `connectChat()` 重新走完「申請 → 連線」流程。

### 5. 失敗錯誤碼處理

| Backend 回應 | 前端處理 |
|--------------|---------|
| 401 `unauthorized` | Session 過期 → 跳轉登入 |
| 403 `csrf_invalid` | CSRF token 失效 → 重新拉 CSRF 後重試一次 |
| 403 `origin_role_mismatch` | 角色不符 → 顯示錯誤，不重試 |
| 401 `session_revoked` | Session 已被撤銷 → 跳轉登入 |
| 502 `upstream_unavailable` | Backend 短暫不可達 → 指數退避重試 |

### 6. HTTPS 必備

開發環境可用 `ws://localhost`，**production 嚴禁明文 `ws://`**：query 內的 ticket 會在任何中間網路節點上以明文流通。

### 7. 區分 ticket 與其他 token

專案內可能會出現多種短期 token（未來：file download、magic link、OTP）。**不要把它們混用同一 helper 或 storage**。每種 ticket 各自的範圍、TTL、目的地不同，混用會讓「使用範圍」被悄悄擴大。

---

## 相關文件

- [ws-ticket-spec.md](../specs/ws-ticket-spec.md) — Browser ↔ BFF 端契約與 Route Handler 規格
- [chat-spec.md](../specs/chat-spec.md) — Chat UI 與 `useChatSocket` 整合
- [bff-auth-spec.md](../specs/bff-auth-spec.md) — BFF 不變式與 WS 例外條款
- [decision: websocket-ticket-pattern](../decisions/websocket-ticket-pattern.md) — 為何採用此架構
- [backend/tech-stack/ticket.md](../../../backend/docs/tech-stack/ticket.md) — 後端 ticket 實作（Redis schema、原子消費）
