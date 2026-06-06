# Helpzy Frontend

Helpzy 前端，使用 Next.js 15（App Router）+ TypeScript 開發。

後端 API：[helpzy-backend](../backend)

## 技術棧

| 項目 | 技術 |
|------|------|
| 框架 | Next.js 15 (App Router) |
| 語言 | TypeScript |
| 套件管理 | npm |

## 專案結構

```
frontend/
├── app/                # 頁面與 Layout（App Router）
│   ├── layout.tsx
│   └── page.tsx
├── components/         # 可複用 React 元件
├── lib/
│   └── api.ts          # API 工具函式（統一呼叫後端）
├── public/             # 靜態資源
├── .env.example
├── next.config.ts      # Next.js 設定（含 API proxy）
├── package.json
└── tsconfig.json
```

## 快速開始

### 前置需求

- Node.js 20+

### 安裝與啟動

```bash
# 安裝依賴
npm install

# 複製環境變數
cp .env.example .env.local

# 啟動開發伺服器
npm run dev
```

開啟 [http://localhost:3000](http://localhost:3000)

### 其他指令

```bash
npm run build   # 建置 production
npm run start   # 啟動 production server
npm run lint    # 執行 ESLint
```

## 環境變數

複製 `.env.example` 為 `.env.local` 後修改：

| 變數 | 說明 | 預設值 |
|------|------|--------|
| `NEXT_PUBLIC_API_URL` | 後端 API 基底網址 | `http://localhost:8080/api` |

> 開發時 `next.config.ts` 已設定 `/api/*` → `localhost:8080/api/*` proxy，可不設定此變數。

## API 呼叫

統一使用 `lib/api.ts` 的 `apiFetch`：

```ts
import { apiFetch } from "@/lib/api";

const data = await apiFetch<{ status: string }>("/health");
```

## Docker

```bash
docker build -t helpzy-frontend .
docker run -p 3000:3000 helpzy-frontend
```
