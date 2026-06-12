# 架構決策：WebSocket Ticket Pattern

**決定**：WebSocket 不走 BFF 全程代理；改採「BFF 簽發短期一次性 ticket、瀏覽器以 ticket 直連 backend」的 Ticket Pattern。

```
REST：  Browser ──cookie──► BFF ──JWT──► Backend     （沿用既有 BFF 代理）
WS  ：  Browser ──cookie──► BFF ──JWT──► Backend     （申請 ticket）
        Browser ──ticket──► Backend                  （直連 WS，BFF 不參與）
```

## 採用的理由

1. **避免 Next.js 長連線負擔**：WS 平均 30 分鐘以上；全程代理會讓 Next.js 進程握住 N 條連線，記憶體與 connection limit 線性成長
2. **不需要 custom server**：Next.js Route Handler 原生不支援 WS upgrade；改用直連即可繼續使用 Route Handler 與標準部署模式
3. **保留核心不變式「瀏覽器不持有長期 JWT」**：Ticket 是 30 秒、單次、僅能升 WS 的 opaque token，洩漏成本可控
4. **CSRF 保護不退化**：ticket 申請走 BFF，仍受 Session + CSRF 保護；只有「升級這一刻」直連 backend

## 不採用的替代方案

| 方案 | 不採用理由 |
|------|----------|
| WS 全程透過 BFF 代理 | 長連線數量、Next.js 部署限制、額外延遲；BFF 在 WS 上沒有實質安全增益 |
| 把 JWT 透過 WS subprotocol header 傳給瀏覽器 | 破壞「JWT 不外洩」不變式；JWT TTL 數小時，洩漏成本遠高於 ticket |
| Cookie 帶 JWT 由瀏覽器直連 | 同上；且 cross-origin cookie 處理複雜 |
| Backend 直接受 Session cookie | Backend 必須認識 Next.js Session schema、與 Redis 共享；破壞「Backend 無 Session 狀態」原則 |

## 安全性質

| 屬性 | 設計 |
|------|------|
| TTL | 30 秒 |
| 使用次數 | 一次性（Redis GETDEL 原子消費） |
| 是否可解析 | 不可（opaque random token） |
| Family 撤銷影響 | 立即生效（Consume 時檢查 `family_revoked`） |
| 角色綁定 | Ticket 內含 `origin`（customer / agent），Consume 時校驗 |
| IP 綁定（可選） | Issue 時記 `sha256(ip + secret)`，Consume 時比對 |

## 相關規格

- [ws-ticket-spec.md](../specs/ws-ticket-spec.md) — 前端 ticket 取得流程與 Route Handler
- [chat-spec.md](../specs/chat-spec.md) — 前端 chat UI 與 WS 使用方式
- [bff-auth-spec.md](../specs/bff-auth-spec.md) — BFF 不變式與 WS 例外條款
- [backend/foundation/15-auth.md](../../../backend/docs/specs/foundation/15-auth.md) — Backend ticket Redis schema
