# Helpzy Frontend

Next.js 15 (App Router) + TypeScript 專案。

## 開發流程：TDD

嚴格遵守 **Red → Green → Refactor** 循環：

1. **Red**：先寫一個會失敗的測試
2. **Green**：寫最少量的程式碼讓測試通過
3. **Refactor**：重構，確保測試仍然通過

**禁止先寫實作再補測試。**

## 測試工具

- 測試框架：[Vitest](https://vitest.dev/) + [React Testing Library](https://testing-library.com/react)
- E2E：[Playwright](https://playwright.dev/)（視需求使用）

## 測試指令

```bash
npm test          # 執行所有測試（watch mode）
npm run test:run  # 執行一次後結束
npm run test:ui   # 開啟 Vitest UI
```

## 測試檔案規範

- 單元 / 元件測試放在與原始檔同層，命名為 `*.test.ts` 或 `*.test.tsx`
- E2E 測試放在 `e2e/` 目錄

```
components/
└── Button/
    ├── index.tsx
    └── index.test.tsx
lib/
└── api.ts
└── api.test.ts
```

## 測試命名規範

```ts
describe("元件或模組名稱", () => {
  it("should 預期行為", () => { ... });
});
```

## 每次新增功能的步驟

1. 建立測試檔，寫出描述預期行為的測試（此時測試應失敗）
2. 執行 `npm run test:run` 確認紅燈
3. 實作最少程式碼讓測試通過
4. 執行 `npm run test:run` 確認綠燈
5. 重構，確認測試仍為綠燈
