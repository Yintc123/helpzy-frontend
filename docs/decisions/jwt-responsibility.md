# 決策：JWT 職責分配

**決定**：JWT 由 Go Backend 產生與驗證，BFF 只負責儲存（Redis）與轉發。

## 職責表

| 責任 | 負責方 |
|------|--------|
| 產生 JWT | Go Backend |
| 驗證 JWT 簽章 | Go Backend |
| 儲存 JWT | BFF（Redis） |
| 轉發 JWT | BFF |

## 理由

- `JWT_SECRET` 只需在 Backend 設定，降低金鑰暴露面
- BFF 不需要了解 JWT 內容，職責更單純
