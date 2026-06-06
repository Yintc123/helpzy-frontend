# 測試工具決策：Vitest + React Testing Library

**決定**：使用 Vitest 取代 Jest，搭配 React Testing Library。

## 比較

| | Vitest | Jest |
|---|---|---|
| 速度 | 快（基於 Vite） | 較慢 |
| ESM 支援 | 原生 | 需設定 |
| Next.js 相容 | 好 | 需較多設定 |
| API 相容性 | 與 Jest 相同 | — |

## 選擇 Vitest 的理由

1. 原生支援 ESM，與 Next.js 15 相容性佳
2. 速度快，watch mode 即時回饋，適合 TDD
3. API 與 Jest 幾乎相同，學習成本低
4. `jsdom` 環境模擬瀏覽器，搭配 React Testing Library 測試元件行為

## 測試指令

```bash
npm test              # watch mode（TDD 開發時使用）
npm run test:run      # 執行一次
npm run test:coverage # 覆蓋率報告
```
