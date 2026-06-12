# 即時客服對話 — 前端規格書

> 規範前端兩個入口（顧客 chat 與客服 dashboard）的 UI 結構、WebSocket client、訊息處理與重連策略。
>
> 對應 backend 規格見 [backend/chat-spec.md](../../../backend/docs/specs/chat-spec.md)。WS 取得方式見 [ws-ticket-spec.md](./ws-ticket-spec.md)。

---

## 兩個入口

| 路由 | 角色 | 認證 | 功能 |
|------|------|------|------|
| `/chat` 或 `/chat/[conversationId]` | 顧客 | **不要求登入**（允許訪客） | 與 AI / 客服對話 |
| `/agent/dashboard` | 客服 | 必須登入（role = agent） | 待接手清單、接手 / 旁觀 / 結束接手 |

兩個入口共用同一套 `useChatSocket` hook 與訊息渲染元件，差別在 envelope 處理與 UI shell。

### 匿名訪客進入流程

```
1. 使用者訪問 /chat（無登入）
2. Page 初始化 → 呼叫 useChatSocket(...)
3. useChatSocket 內部 POST /api/chat/ws-ticket
4. BFF 偵測無 sid、無 vid → 自簽 vid 並 Set-Cookie，同時 set helpzy.csrf cookie
5. BFF 走 anonymous/ws-ticket 流程 → 取 ticket
6. Browser 拿到 ticket → 直連 WS
7. Backend 建立 conversation，customer_id = NULL、visitor_id = "..."
```

整個過程使用者不需點任何「開始聊天」按鈕，直接進入對話介面。

### 訪客升級為登入帳號

使用者在訪客對話中點「註冊 / 登入」：

```
1. 開啟登入 / 註冊表單（modal 或側欄，不離開 /chat 路由）
2. 提交 → POST /api/auth/register 或 /api/auth/login
3. BFF 內部：
   a. 呼叫 backend /api/v1/auth/{register|login} 取 JWT、建 Session
   b. 若 request 帶 vid → 額外呼叫 backend /api/v1/auth/link-visitor 透傳 vid
4. BFF 回 200 + Set-Cookie helpzy.sid（vid 保留）
5. 前端：
   a. 更新 UI（顯示登入狀態）
   b. 觸發 WS 重連（舊 ticket / 連線釋放、申請新 ticket）
   c. 新 ticket 走 auth 流程，新 session 接手既有 conversation_id
```

> conversation_id 不變；customer_id 在 backend SQL UPDATE 後從 NULL 改為 user_id。對話歷史**無斷裂**。

---

## 元件結構

```
app/
├── chat/
│   ├── page.tsx                   # 顧客入口：自動建立或續舊對話
│   └── [conversationId]/
│       └── page.tsx               # 指定對話 ID 的續接
└── agent/
    └── dashboard/
        └── page.tsx               # 客服 dashboard

components/
├── Chat/
│   ├── ChatWindow/
│   │   ├── index.tsx              # 容器：管 socket + 渲染
│   │   └── index.test.tsx
│   ├── MessageList/
│   │   ├── index.tsx              # 訊息列表（含 streaming 中的 partial）
│   │   └── index.test.tsx
│   ├── MessageBubble/
│   │   ├── index.tsx              # 單一訊息泡泡（sender_type 決定樣式）
│   │   └── index.test.tsx
│   ├── Composer/
│   │   ├── index.tsx              # 輸入框
│   │   └── index.test.tsx
│   └── SystemBanner/
│       ├── index.tsx              # 「正在轉接客服...」「Mia 已加入」之類 system event
│       └── index.test.tsx
└── Agent/
    ├── HandoffQueue/
    │   ├── index.tsx              # 待接手清單
    │   └── index.test.tsx
    └── ConversationTabs/
        ├── index.tsx              # 已接手分頁
        └── index.test.tsx

lib/
├── chat/
│   ├── socket.ts                  # useChatSocket hook
│   ├── socket.test.ts
│   ├── envelope.ts                # Envelope 型別、type guard
│   ├── envelope.test.ts
│   ├── reducer.ts                 # Envelope → 訊息列表狀態
│   └── reducer.test.ts
└── ws-ticket.ts                   # 申請 ticket（見 ws-ticket-spec.md）
```

---

## Envelope 型別

對應 backend `chat-spec.md#訊息-envelope`，前端用判別聯合確保型別安全：

```ts
// lib/chat/envelope.ts

export type Envelope =
  | UserMessage
  | AssistantDelta
  | AssistantEnd
  | SystemEvent
  | HandoffEvent
  | ErrorEvent;

export interface EnvelopeBase {
  id: string;
  conversationId: string;
  ts: string; // ISO 8601
}

export interface UserMessage extends EnvelopeBase {
  type: "user_message";
  payload: { text: string };
}

export interface AssistantDelta extends EnvelopeBase {
  type: "assistant_delta";
  payload: { textDelta: string };
}

export interface AssistantEnd extends EnvelopeBase {
  type: "assistant_end";
  payload: { stopReason: string };
}

export interface SystemEvent extends EnvelopeBase {
  type: "system_event";
  payload:
    | { event: "handoff_pending"; queuePosition: number }
    | { event: "agent_joined"; agentName: string }
    | { event: "agent_left" }
    | { event: "conversation_resumed_by_ai" };
}

export interface HandoffEvent extends EnvelopeBase {
  type: "handoff";
  payload: {
    customerId: string;
    reason: string;
    historyPreview: AssistantEnd[];
  };
}

export interface ErrorEvent extends EnvelopeBase {
  type: "error";
  payload: { kind: string; message: string };  // kind 與 backend apperror.AppError.Kind 同源,見 backend/foundation/04-apperror.md
}

export function isEnvelope(v: unknown): v is Envelope {
  return typeof v === "object" && v !== null && "type" in v && "id" in v;
}
```

> 命名規範：**伺服器側 envelope 走 snake_case**，前端解析時用 helper 轉 camelCase（或在 `envelope.ts` 內封裝）。避免兩邊 case 風格污染彼此。

---

## `useChatSocket` Hook

統一封裝：取 ticket → 連 WS → 心跳 → reconnect → state 派發。

### Signature

```ts
// lib/chat/socket.ts
export interface UseChatSocketOptions {
  origin: "customer" | "agent";
  conversationId?: string;                 // customer 才用
  onEnvelope: (e: Envelope) => void;       // 派發給 reducer
  onStatusChange?: (s: SocketStatus) => void;
}

export type SocketStatus =
  | "idle"
  | "ticket_pending"
  | "connecting"
  | "open"
  | "reconnecting"
  | "closed"
  | "fatal"; // 401 / origin 不符等，不再嘗試

export function useChatSocket(opts: UseChatSocketOptions): {
  status: SocketStatus;
  send: (e: Envelope) => void;
  close: () => void;
};
```

### 行為要求

| 行為 | 規範 | 來源變數 |
|------|------|---------|
| **取 ticket** | 進入 `ticket_pending`，呼叫 `POST /api/chat/ws-ticket`；失敗 401 → `fatal` | — |
| **連 WS** | 用 ticket 直連 `NEXT_PUBLIC_WS_URL`；`open` 後即可 send | `env.NEXT_PUBLIC_WS_URL` |
| **送出** | `send` 前若 status 非 `open` → 將訊息暫存 outbound buffer，open 後 flush | — |
| **心跳** | 每 N 毫秒送 `{type:"ping"}`，超過閾值無任何訊息視同斷線 | `env.NEXT_PUBLIC_CHAT_HEARTBEAT_MS` / `_DEAD_AFTER_MS` |
| **斷線重連** | 指數退避，每次重新申請 ticket | `env.NEXT_PUBLIC_CHAT_RECONNECT_INITIAL_MS` / `_RECONNECT_MAX_MS` / `_MAX_RETRY` |
| **401 / origin_mismatch** | 不重連，狀態進 `fatal`，由上層導去登入頁 | — |
| **手動 close** | 停止 reconnect、關閉 socket、進 `closed` | — |

### Timing 對齊與不變式

| 不變式 | 為何 |
|--------|------|
| `NEXT_PUBLIC_CHAT_HEARTBEAT_MS` ≈ backend `WS_PING_INTERVAL * 1000` | 雙方協議的心跳節奏，差異過大會在 backend `WS_READ_TIMEOUT` 內被視為「掛了」 |
| `NEXT_PUBLIC_CHAT_DEAD_AFTER_MS` ≥ backend `WS_READ_TIMEOUT * 1000` | client 不能比 backend 更早判定死亡；否則明明連線還活著就重連，耗 ticket quota |
| `NEXT_PUBLIC_CHAT_DEAD_AFTER_MS` ≥ `NEXT_PUBLIC_CHAT_HEARTBEAT_MS * 2` | 至少容忍一次心跳遺漏，避免單純抖動觸發重連 |
| `NEXT_PUBLIC_CHAT_RECONNECT_MAX_MS` ≤ `NEXT_PUBLIC_WS_TICKET_TTL` 對應值 | 超過後 ticket 已過期，退避到頂沒意義；目前 backend ticket TTL 30s，cap 30s 剛好 |

實作端：`useChatSocket` 在 mount 時讀一次 env，不每次 reconnect 重讀（zod schema 已在 cold-start 驗）。

### 退避序列範例

`INITIAL=1000、MAX=30000、MAX_RETRY=5` 時：`1s → 2s → 4s → 8s → 16s → fail`。
`INITIAL=2000、MAX=10000` 時：`2s → 4s → 8s → 10s → 10s → fail`。

### 與 React 19 整合

- 使用 `useEffect` 管 socket 生命週期，cleanup 必呼叫 `close()`
- 訊息渲染配合 `useOptimistic`：使用者按送出立即顯示，等收到 server echo 再 reconcile（**用 envelope 的 `id` 為 key**）
- 嚴禁在 server component 使用此 hook（WS 是 client-only），檔頂 `"use client"`

---

## State 管理：reducer，不用第三方 store

對話狀態結構：

```ts
// lib/chat/reducer.ts
export interface ChatState {
  conversationId: string | null;
  mode: "ai" | "pending_handoff" | "human";
  messages: ChatMessage[];
  streaming: { msgId: string; buffer: string } | null;
  systemBanner: string | null;
  error: string | null;
}

export interface ChatMessage {
  id: string;
  senderType: "customer" | "assistant" | "agent" | "system";
  text: string;
  ts: string;
  streaming: boolean; // true 表示尚在累積
}

export type ChatAction =
  | { kind: "envelope"; envelope: Envelope }
  | { kind: "send_user"; tempId: string; text: string }
  | { kind: "reset" };

export function reducer(state: ChatState, action: ChatAction): ChatState;
```

**為何不用 Zustand / Redux**：對話狀態只在 ChatWindow scope 內、生命週期等同 socket，`useReducer` 就夠；引入 global store 反而要管 cleanup。

---

## 顧客 vs 客服差異

### 顧客（`/chat/[conversationId]`）

- 一條 socket，一個對話
- 送 `user_message`、收 `assistant_delta` / `assistant_end` / `system_event`
- 看不到 `handoff` envelope（這是給客服的）
- 切到 `human` 模式後 UI 換 header（顯示客服名字）但訊息流不變

### 客服 dashboard（`/agent/dashboard`）

- **一條 socket、多個對話**：socket 收到 envelope 後依 `conversationId` 分發
- 左欄 `HandoffQueue` 顯示所有 `handoff` envelope，按時間排序
- 點「接手」→ 呼叫 `POST /api/agent/conversations/{id}/takeover` → 該對話進入 `ConversationTabs`
- 同時可開多個對話 tab；每個 tab 共用同一 socket、用 `conversationId` 過濾訊息
- 切換 tab 不關 socket

---

## 錯誤與邊界處理

| 情況 | UI 表現 |
|------|--------|
| 顧客 chat 申請 ticket 401（含 `invalid_visitor`） | **不**跳轉登入；清除 vid cookie 後重試一次（讓 BFF 自簽新 vid） |
| Agent dashboard 申請 ticket 401 | 跳轉登入頁 |
| Ticket 申請 403 `origin_role_mismatch`（訪客請了 agent） | 顯示「請先登入客服帳號」 |
| WS open 後 1 分鐘內無任何訊息 | 視同斷線，觸發重連 |
| 連續 `NEXT_PUBLIC_CHAT_MAX_RETRY` 次重連失敗 | 顯示「無法連線」+ 手動重試按鈕 |
| 訊息送出超過 `NEXT_PUBLIC_CHAT_ACK_TIMEOUT_MS` 沒 echo | 在訊息泡泡顯示「未送達」icon |
| 收到 `error` envelope | 顯示 toast，依 `code` 決定是否要中斷對話 |
| 登入 / 註冊成功 | 觸發 WS 重連（取新 ticket）、UI 切登入態 |

---

## 測試策略

依 frontend CLAUDE.md，**先紅後綠**：

| 對象 | 工具 | 案例範例 |
|------|------|---------|
| `envelope.ts` type guards | Vitest | 各 envelope type 解析、未知 type 落入 default |
| `reducer.ts` | Vitest | `assistant_delta` 連續累積、`assistant_end` 收尾、`system_event` 切 banner |
| `useChatSocket` | Vitest + `mock-socket` 或自寫 WS mock | open / reconnect / fatal status 轉換 |
| `ChatWindow` | RTL | 送訊息後 optimistic 出現、收到 delta 漸進填字 |
| `HandoffQueue` | RTL | 多筆 handoff 排序、點接手呼叫對應 API |
| E2E（選用） | Playwright | 顧客送訊息 → AI 回應 → 觸發 handoff → 客服接手 |

### 注意事項

- WS mock 不要用真的 backend；用 `mock-socket` 或自寫 in-memory transport
- 測 `useChatSocket` 重連時用 fake timers 跳過 backoff

---

## 環境變數

| 變數 | 必填 | 預設 | 說明 |
|------|------|------|------|
| `NEXT_PUBLIC_WS_URL` | ✓ | — | Backend WS base URL（見 [ws-ticket-spec.md](./ws-ticket-spec.md)） |
| `NEXT_PUBLIC_CHAT_HEARTBEAT_MS` | ✗ | `30000` | 心跳間隔（對齊 backend `WS_PING_INTERVAL * 1000`） |
| `NEXT_PUBLIC_CHAT_DEAD_AFTER_MS` | ✗ | `60000` | 無訊息視為斷線（≥ backend `WS_READ_TIMEOUT * 1000`） |
| `NEXT_PUBLIC_CHAT_RECONNECT_INITIAL_MS` | ✗ | `1000` | 指數退避起點 |
| `NEXT_PUBLIC_CHAT_RECONNECT_MAX_MS` | ✗ | `30000` | 指數退避上限 |
| `NEXT_PUBLIC_CHAT_MAX_RETRY` | ✗ | `5` | 最大重連次數 |
| `NEXT_PUBLIC_CHAT_ACK_TIMEOUT_MS` | ✗ | `10000` | 訊息送出未 echo 顯示「未送達」 |

---

## 不在本規格範圍

- 多媒體（圖片、附件）— v2
- Push notification — 客服離線時通知；v2
- 對話歷史的分頁載入（無限上滾）— v2
- A11y 規範（鍵盤導覽、ARIA live region）— 屬通用元件規格，獨立文件

---

## 相關文件

- [ws-ticket-spec.md](./ws-ticket-spec.md) — Ticket 申請流程
- [bff-auth-spec.md](./bff-auth-spec.md) — Session / CSRF 基礎
- [backend/chat-spec.md](../../../backend/docs/specs/chat-spec.md) — 後端對話系統規格
- [backend/foundation/17-llm.md](../../../backend/docs/specs/foundation/17-llm.md) — LLM Provider 抽象
