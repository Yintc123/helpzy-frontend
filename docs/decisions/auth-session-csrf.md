# 驗證機制決策：Session + CSRF Token

**決定**：Browser ↔ BFF 使用 Session Cookie + CSRF Token，不使用 JWT 直接暴露給瀏覽器。

## 比較

| 方案 | XSS 風險 | CSRF 風險 | 複雜度 |
|------|---------|---------|------|
| JWT in localStorage | 高 | 低 | 低 |
| JWT in Cookie | 中 | 需處理 | 中 |
| Session + CSRF（本方案） | 低 | 低 | 中 |

## 選擇的理由

1. **防 XSS**：Session ID 存於 HttpOnly Cookie，JS 無法讀取
2. **防 CSRF**：每個 mutating request 需附 CSRF Token，跨站請求無法取得
3. **JWT 隔離**：JWT 只存在 Redis，即使 Cookie 被竊也無法取得 JWT

## CSRF Token 模式

採用 **Synchronizer Token Pattern**：登入後由 BFF 產生，綁定至 Session，每次 mutating request 驗證。
