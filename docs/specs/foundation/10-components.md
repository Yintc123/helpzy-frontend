# 10 — 元件慣例

## 目的

規範 `components/` 與 `app/` 內 React 元件的結構、命名、檔案組織、Server / Client 邊界。

---

## 資料夾結構

**一個元件一個資料夾**，包含實作、測試（樣式以 Tailwind utilities 為主寫在 JSX 內）：

```
components/
└── Chat/
    └── ChatWindow/
        ├── index.tsx              # 元件本體（Tailwind className）
        ├── index.test.tsx         # 測試
        ├── types.ts               # 內部型別（若體量大）
        └── styles.module.css      # （選用）僅在 Tailwind 表達不便時補
```

匯入：

```ts
import { ChatWindow } from "@/components/Chat/ChatWindow";
```

### 為什麼一個資料夾

| 優點 | 說明 |
|------|------|
| 元件相關檔案集中 | 改一個元件不用跳三個目錄 |
| 測試與實作鄰近 | TDD 時兩個分頁切換無痛 |
| 易於移動 / 刪除 | 整個資料夾搬走，import 路徑全變 |

> 單檔元件（< 50 行、無 props 型別）允許直接 `components/Foo.tsx`，但**有測試立刻升格資料夾**。

---

## 命名規範

### 元件名稱

| 規則 | 範例 |
|------|------|
| PascalCase | `ChatWindow`, `MessageList`, `HandoffQueue` |
| 動詞前綴慣例 | `useChatSocket`（hook）、`withAuth`（HOC，盡量避免） |
| 不縮寫 | `UserSettings` not `UsrSet` |
| 與資料夾名一致 | `components/Chat/ChatWindow/index.tsx` export `ChatWindow` |

### 檔案

| 內容 | 檔名 |
|------|------|
| 元件 | `index.tsx`（給資料夾用） / `Foo.tsx`（單檔） |
| 元件測試 | `index.test.tsx` |
| Hook | `useXxx.ts`（資料夾內：`Chat/useChatSocket/index.ts`） |
| 純 helper | `utils.ts` / `format.ts` 等小寫描述性 |
| 型別 | `types.ts` |

---

## Server vs Client Component 邊界

React 19 / Next.js 15 預設**所有 component 是 Server Component**，需要 client 行為時才加 `"use client"`。

### Server Component（預設）

可以：
- 直接 `await` 資料（`use(...)` 或 async function）
- import `lib/session.ts` / `lib/redis.ts` 等 server-only 模組
- 讀環境變數中的 server-only secrets

不可以：
- 用 `useState` / `useEffect` 等 hooks
- 處理 `onClick` 等事件
- 用瀏覽器 API（`window` / `localStorage`）

### Client Component（`"use client"`）

可以：
- 用 hooks、事件處理、瀏覽器 API
- import `lib/api.ts` / `lib/chat/socket.ts` 等 universal 模組

不可以：
- import 任何 `server-only` 模組（會 build error）

### 判準

> 「**有互動 → client；只展示 → server。**」

```
Page (server, async)
 ├── DataPanel (server) ── 直接 fetch + render
 └── ChatWindow (client) ── 有 socket、輸入、滾動
      ├── MessageList (client) ── 因為被 client 包含、繼承 client
      └── MessageBubble (server-friendly，但實務上跟著 parent 變 client)
```

**設計提示**：把 client 邊界往葉節點推。`ChatWindow` 是 client，但它的 `<Header>` 可以是 server component 從外部 props 接資料 → 減少 hydration 負擔。

---

## Props 規範

### Type 定義

每個元件**必定**有 typed props，禁止 `any` / `unknown` 散落：

```tsx
// components/Chat/MessageBubble/index.tsx
export interface MessageBubbleProps {
  senderType: "customer" | "assistant" | "agent" | "system";
  text: string;
  ts: string;
  streaming?: boolean;
}

export function MessageBubble({ senderType, text, ts, streaming }: MessageBubbleProps) {
  // ...
}
```

### `children` 與 `className`

| 內容 | 慣例 |
|------|------|
| `children: React.ReactNode` | 顯式宣告，不靠隱式 |
| `className?: string` | 允許外部覆蓋，內部用 `clsx` / 模板字串組合 |
| `id?: string` | 允許 a11y / 測試使用 |

### Event handler 命名

```tsx
onSubmit, onChange, onSend, onHandoff
```

不要用 `submitHandler` / `handleSubmit`（那是 component 內部用，props 是對外的）。

### 不在 props 暴露內部狀態

```tsx
// ✗ 反例
<ChatWindow internalDispatcher={dispatcher} />

// ✓ 正解：把 dispatcher 包進 hook，元件只接純值
<ChatWindow conversationId={id} />
```

---

## State Management

### 預設策略

| 場景 | 工具 |
|------|------|
| 元件內單純狀態 | `useState` |
| 多步驟 / 衍生狀態 | `useReducer`（含 chat reducer，見 [chat-spec.md](../chat-spec.md)） |
| 表單 | `useState` + 自寫 / React 19 `useActionState` |
| Optimistic update | `useOptimistic` |
| 跨元件共享但生命週期短 | Context |
| 跨路由全域 | **目前無需求**；未來評估 Zustand / Jotai |

**不引入 Redux / Zustand 等 global store**，避免「為了一個共享狀態引入整個生態」。

---

## 樣式策略

**Tailwind utility-first 為主；CSS Modules 僅在 utility 寫不下時補上。**

### 為何 Tailwind 優先

| 優點 | 說明 |
|------|------|
| 樣式與結構同一處 | 改 padding / 色不用切檔 |
| 沒有命名負擔 | 不必想 `bubble` / `bubble-wrapper` / `bubble-inner` |
| 隨改隨刪不留 dead CSS | 沒人寫的 utility 不會打進 bundle |
| 與 design token 對齊 | `tailwind.config` / `@theme` 是設計系統的單一真相 |
| Server Components 友好 | 純 className，無 runtime CSS-in-JS hydration 問題 |

### Tailwind 基本用法

```tsx
// components/Chat/MessageBubble/index.tsx
import clsx from "clsx";

const senderStyles = {
  customer:  "bg-emerald-50 text-emerald-900",
  assistant: "bg-indigo-50 text-indigo-900",
  agent:     "bg-amber-50 text-amber-900",
  system:    "bg-zinc-100 text-zinc-700 italic",
} as const;

export function MessageBubble({ senderType, text }: MessageBubbleProps) {
  return (
    <div className={clsx(
      "rounded-xl px-3 py-2 text-sm leading-relaxed",
      senderStyles[senderType],
    )}>
      {text}
    </div>
  );
}
```

> 條件樣式一律用 `clsx`；不要用模板字串拼 `className`(易漏空格、無法靜態分析)。

### 何時退回 CSS Modules

Tailwind 不適合的場景才開 `styles.module.css`:

| 場景 | 為何 utility 不好寫 |
|------|--------------------|
| 多 keyframes / 複雜動畫 | `@keyframes` 在 inline 不雅,且常需要跨 keyframe 共享變數 |
| 深層 nested selector(`.parent:has(.child:hover) .grandchild`) | utility 沒有等效寫法,arbitrary variant 過長 |
| 第三方元件樣式覆蓋(`:global`) | 需要 escape Tailwind scope |
| 跨元件共享、語意過強的 token | 例如 `.chat-bubble-tail`(尾巴 SVG 對位),命名比 utility 清楚 |

**退回時保留結構不變**:仍放在元件資料夾內,以 `styles.module.css` 命名,只把該語意樣式抽進去,其他繼續用 utility:

```tsx
import styles from "./styles.module.css";
import clsx from "clsx";

<div className={clsx(
  "rounded-xl px-3 py-2",        // utility（多數）
  styles.bubbleWithTail,         // module（語意樣式）
)} />
```

### tailwind.config / theme

集中 design token(色票、字級、間距、shadow),元件不該 hardcode 顏色:

```css
/* app/globals.css — Tailwind 4 @theme 用法 */
@import "tailwindcss";

@theme {
  --color-brand-50:  #f0f9ff;
  --color-brand-500: #0ea5e9;
  --color-brand-900: #0c4a6e;

  --font-display: "Inter", system-ui, sans-serif;
}
```

→ JSX 直接 `className="bg-brand-500 text-brand-50 font-display"`。

### 守則(樣式)

| 守則 | 理由 |
|------|------|
| 顏色 / spacing / shadow 一律走 theme token | 避免散落 hex 與 magic number |
| Variant 用 object map(如 `senderStyles`) | 字串拼接會讓 Tailwind JIT 失效 |
| 條件 className 用 `clsx`,不要 `${a} ${b}` | 安全 + 可讀 |
| 不在元件內寫 inline `style={{}}`,除非是 dynamic 計算值(座標等) | utility 蓋過去後容易混亂 |
| Tailwind v4 — 走 `@theme` + PostCSS plugin,不用 v3 的 `tailwind.config.ts` | v4 是當前推薦 |

---

## 守則

| 守則 | 理由 |
|------|------|
| 元件單檔不超過 300 行 | 超過拆 child component 或 hook |
| 業務邏輯不放在元件內 | 抽到 hook / `lib/` |
| 不在 component 內呼叫 `fetch` 直連 backend | 必走 `apiFetch`（[04-api-client](./04-api-client.md)） |
| Props 一律 named export interface | 方便外部 import / 重用 |
| 一個檔案只 export 一個主元件 | 內部子元件可 export 給測試，但檔案職責單一 |

---

## 測試策略

| 對象 | 方式 |
|------|------|
| Pure presentational | RTL render → 斷言 ARIA / text |
| Interactive | `@testing-library/user-event` 觸發 click / type |
| Hook | `renderHook`（RTL）+ act |
| 整合（多 component） | RTL render 父 → 操作子 → 斷言副作用 |
| Server Component（async） | 直接 await call function、檢查 JSX 結構（不走 RTL）|

範例：

```tsx
// components/Chat/Composer/index.test.tsx
import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { Composer } from ".";

it("should call onSend with trimmed text", async () => {
  const onSend = vi.fn();
  render(<Composer onSend={onSend} />);
  await userEvent.type(screen.getByRole("textbox"), "  hi  ");
  await userEvent.click(screen.getByRole("button", { name: /送出/ }));
  expect(onSend).toHaveBeenCalledWith("hi");
});
```

---

## 相關文件

- [12-testing.md](./12-testing.md) — Vitest / RTL 配置
- [chat-spec.md](../chat-spec.md) — Chat 元件樹具體分工
- [04-api-client.md](./04-api-client.md) — 元件內如何呼叫 API
