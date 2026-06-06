# 架構決策：BFF（Backend for Frontend）

**決定**：Next.js Server 作為 BFF 層，瀏覽器不直接呼叫 Go Backend。

```
Browser ──(Session + CSRF)──► Next.js BFF ──(JWT)──► Go Backend
                                    │
                                  Redis
```

## 採用的理由

1. **安全性**：JWT 不暴露給瀏覽器，完全存在伺服器端（Redis）
2. **關注點分離**：瀏覽器只需處理 Session Cookie，不需了解 JWT 機制
3. **彈性**：BFF 可針對前端需求聚合多個 Backend API，減少前端請求次數
