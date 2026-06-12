# 01 — 專案概覽

## 相關規格文件索引

見 [frontend-foundation-spec.md](../frontend-foundation-spec.md)。

---

## 技術棧

| 項目 | 技術 | 說明 |
|------|------|------|
| 框架 | Next.js 15（App Router） | React Server Components、Route Handlers |
| 語言 | TypeScript 5（`strict`） | `strict: true`、`isolatedModules` |
| UI | React 19 | `useOptimistic`、`use`、`Suspense` |
| 樣式 | Tailwind CSS 4（PostCSS plugin） | utility-first 為主；複雜場景才退回 CSS Modules（見 [10-components.md](./10-components.md#樣式策略)） |
| BFF Session Store | Redis 7（`ioredis`） | Session、CSRF、JWT 暫存 |
| WebSocket（browser） | 原生 `WebSocket` API | 不引入 Socket.IO |
| Testing | Vitest + React Testing Library | 見 [12-testing.md](./12-testing.md) |
| E2E（選用） | Playwright | 見 [12-testing.md](./12-testing.md) |

---

## BFF vs UI 邊界

Next.js 同時扮演 BFF（Backend for Frontend）與 UI 兩個角色，**檔案層級必須明確分離兩種職責**，避免 server-only secrets 被 bundle 進 browser。

```
┌────────────────────────────────────────────────────┐
│                    Browser                          │
│  ┌──────────────────────────────────────────────┐  │
│  │  app/**/page.tsx, components/**             │  │
│  │  use client / server component               │  │
│  │  允許 import: lib/api.ts、@/components/**    │  │
│  │  禁止 import: lib/session.ts、lib/bff.ts、    │  │
│  │              lib/redis.ts、lib/csrf.ts        │  │
│  └──────────────────────────────────────────────┘  │
└────────────────────────────────────────────────────┘
                       │ fetch
                       ▼
┌────────────────────────────────────────────────────┐
│                Next.js Server                       │
│  ┌──────────────────────────────────────────────┐  │
│  │  app/api/**/route.ts（Route Handlers）        │  │
│  │  allowed to use server-only modules          │  │
│  └──────┬───────────────────────────────────────┘  │
│         ▼                                          │
│  ┌──────────────────────────────────────────────┐  │
│  │  lib/session.ts、lib/csrf.ts                  │  │
│  │  lib/bff.ts、lib/redis.ts                     │  │
│  │  → 一律 'server-only' 標記                     │  │
│  └──────┬───────────────────────────────────────┘  │
└─────────┼──────────────────────────────────────────┘
          │
          ▼ HTTP（JWT in Authorization）
       Go Backend
```

### Server-only 強制機制

`lib/session.ts` / `lib/csrf.ts` / `lib/bff.ts` / `lib/redis.ts` 檔頂必須：

```ts
import "server-only";
```

任何 client component 誤引入會在 build 時報錯。**這是最便宜的安全護欄，必做**。

### 公開 vs 私有 lib

| 路徑 | 可被 Browser 引入 | 內容 |
|------|------------------|------|
| `lib/api.ts` | ✅ | Browser ↔ BFF 的 typed fetch |
| `lib/csrf-cookie.ts` | ✅ | Browser 從 `helpzy.csrf` cookie 讀 token |
| `lib/error.ts` | ✅ | `ApiError` / `isApiErrorBody`(universal) |
| `lib/env.ts` | ✅ | `NEXT_PUBLIC_*` 集中匯出 |
| `lib/logger.client.ts` | ✅ | Browser 未捕捉錯誤回報 |
| `lib/chat/*` | ✅（部分） | UI 用的 WS hook、reducer |
| `lib/env.server.ts` | ❌ | server-only env(secrets) |
| `lib/session.ts` | ❌ | BFF Session 存取 |
| `lib/csrf.ts` | ❌ | CSRF Token 產生 / 驗證 |
| `lib/bff.ts` | ❌ | Backend proxy + JWT 注入 |
| `lib/refresh-lock.ts` | ❌ | Redis 分散鎖,防並發 refresh |
| `lib/redis.ts` | ❌ | Redis client singleton |
| `lib/ws-ticket.ts` | ❌ | 與 backend 換 ticket(auth + anonymous) |
| `lib/visitor.ts` | ❌ | `helpzy.vid` 簽發 / 解析 / 並存 helper |
| `lib/logger.ts` | ❌ | BFF 結構化 logger |
| `lib/route-helpers.ts` | ❌ | `withAuth` / `getClientIp` / `getRequestId` helpers |

---

## 專案結構

```
frontend/
├── app/                              # Next.js App Router
│   ├── layout.tsx
│   ├── page.tsx                      # 首頁
│   ├── chat/                         # 顧客 chat 入口
│   │   ├── page.tsx
│   │   └── [conversationId]/
│   │       └── page.tsx
│   ├── agent/
│   │   └── dashboard/
│   │       └── page.tsx              # 客服 dashboard
│   └── api/                          # Route Handlers（BFF）
│       ├── auth/
│       │   ├── login/route.ts
│       │   ├── register/route.ts
│       │   └── logout/route.ts        # refresh 由 BFF proxy 自動觸發，browser 不需端點
│       └── chat/
│           └── ws-ticket/route.ts
│
├── components/                       # 可複用 React 元件
│   ├── Chat/
│   │   ├── ChatWindow/
│   │   ├── MessageList/
│   │   ├── MessageBubble/
│   │   ├── Composer/
│   │   └── SystemBanner/
│   └── Agent/
│       ├── HandoffQueue/
│       └── ConversationTabs/
│
├── lib/
│   ├── api.ts                        # Browser → BFF typed fetch
│   ├── api.test.ts
│   ├── csrf-cookie.ts                # Browser:從 cookie 讀 CSRF token
│   ├── error.ts                      # Error 型別與 helper(universal)
│   ├── env.ts                        # NEXT_PUBLIC env 集中匯出
│   ├── env.server.ts                 # 'server-only' server env
│   ├── logger.client.ts              # Browser:未捕捉錯誤回報
│   │
│   ├── session.ts                    # 'server-only' BFF Session CRUD
│   ├── csrf.ts                       # 'server-only' CSRF Token 產生 / 驗證
│   ├── bff.ts                        # 'server-only' Backend proxy + JWT
│   ├── refresh-lock.ts               # 'server-only' Redis 分散鎖,防並發 refresh
│   ├── redis.ts                      # 'server-only' Redis singleton
│   ├── ws-ticket.ts                  # 'server-only' WS ticket helper(auth + anonymous)
│   ├── visitor.ts                    # 'server-only' helpzy.vid 簽發 / 解析
│   ├── logger.ts                     # 'server-only' BFF 結構化 logger
│   ├── route-helpers.ts              # 'server-only' withAuth helper
│   │
│   └── chat/                         # WS client(browser)
│       ├── socket.ts                 # useChatSocket hook
│       ├── envelope.ts               # 訊息 envelope 型別
│       └── reducer.ts
│
├── docs/
│   ├── specs/
│   │   ├── frontend-foundation-spec.md
│   │   ├── foundation/
│   │   ├── bff-auth-spec.md
│   │   ├── chat-spec.md
│   │   └── ws-ticket-spec.md
│   ├── decisions/
│   └── tech-stack/
│
├── public/
├── next.config.ts
├── tsconfig.json
├── package.json
├── vitest.config.ts
└── vitest.setup.ts
```

---

## 套件清單

```jsonc
// package.json 預期 dependencies / devDependencies
{
  "dependencies": {
    "next":      "^15.3",
    "react":     "^19",
    "react-dom": "^19",

    // ── BFF 用（server-only）─────────────────────────────
    "ioredis":     "^5",       // Redis client
    "server-only": "^0.0.1",   // 防止 server 模組被 browser bundle
    "zod":         "^3",       // 環境變數與 request body 驗證

    // ── UI ───────────────────────────────────────────────
    "clsx":         "^2"       // className 條件組合
  },
  "devDependencies": {
    // ── 樣式 ─────────────────────────────────────────────
    "tailwindcss":          "^4",
    "@tailwindcss/postcss": "^4",
    "postcss":              "^8",

    // ── Testing ──────────────────────────────────────────
    "vitest":                       "^4",
    "@vitejs/plugin-react":         "^6",
    "jsdom":                        "^29",
    "@testing-library/react":       "^16",
    "@testing-library/jest-dom":    "^6",
    "@testing-library/user-event":  "^14",
    "mock-socket":                  "^9",     // WS mock
    // E2E
    "@playwright/test":             "^1",

    // ── Types & 工具 ─────────────────────────────────────
    "typescript":          "^5",
    "@types/react":        "^19",
    "@types/react-dom":    "^19",
    "@types/node":         "^20",
    "eslint":              "^9",
    "eslint-config-next":  "15.3.3"
  }
}
```

---

## 與 Backend 的介面

| 介面 | 規格 |
|------|------|
| 認證契約 | [bff-auth-spec.md](../bff-auth-spec.md) |
| Chat API（REST + WS） | [backend/api-spec.md](../../../../backend/docs/specs/api-spec.md) |
| WS Ticket 契約 | [ws-ticket-spec.md](../ws-ticket-spec.md) |
| Chat 訊息 envelope | [backend/chat-spec.md](../../../../backend/docs/specs/chat-spec.md) |

---

## 路徑別名

`tsconfig.json` 已設 `"@/*": ["./*"]`，import 一律用 `@/` 開頭：

```ts
import { apiFetch } from "@/lib/api";
import { ChatWindow } from "@/components/Chat/ChatWindow";
```

**禁止**深層相對路徑（`../../../`）。

---

## TDD 強制原則

依 [frontend/CLAUDE.md](../../../CLAUDE.md)，所有功能必須先寫測試。foundation 模組亦同：

1. 寫測試 → 紅
2. 寫最小實作 → 綠
3. 重構 → 仍綠

各模組的測試範圍見對應 spec 末尾的「測試策略」節，以及 [12-testing.md](./12-testing.md)。
