# Frontend Foundation 規格索引

> Frontend 基礎建設規格——不含 feature 業務邏輯、所有 chat / agent dashboard 等功能共用的底層支援。
>
> 對應後端的 [backend-foundation-spec.md](../../../backend/docs/specs/backend-foundation-spec.md)，以 Next.js 15 + TypeScript 為基底。

| # | 模組 | 說明 |
|---|------|------|
| 01 | [概覽](./foundation/01-overview.md) | 技術棧、BFF vs UI 邊界、專案結構、套件清單 |
| 02 | [Config](./foundation/02-config.md) | 環境變數管理、`NEXT_PUBLIC_` 與 server-only 切分、runtime 驗證 |
| 03 | [錯誤模型](./foundation/03-error.md) | 統一錯誤型別、BFF 回應格式、Error Boundary 策略 |
| 04 | [API Client](./foundation/04-api-client.md) | `lib/api.ts`：typed fetch、CSRF 注入、錯誤映射、retry 策略 |
| 05 | [Redis（BFF）](./foundation/05-redis.md) | BFF 端 Redis client singleton、連線管理 |
| 06 | [Session](./foundation/06-session.md) | `lib/session.ts`：Session 結構、CRUD、Cookie 設定 |
| 07 | [CSRF](./foundation/07-csrf.md) | `lib/csrf.ts`：Token 產生 / 驗證、與 Session 綁定 |
| 08 | [BFF Proxy](./foundation/08-bff-proxy.md) | `lib/bff.ts`：proxyWithJwt、JWT 即將過期自動 refresh、錯誤映射 |
| 09 | [Route Handler](./foundation/09-route-handler.md) | App Router 慣例、錯誤回應、middleware-ish helpers |
| 10 | [元件](./foundation/10-components.md) | 元件資料夾結構、命名、props 慣例、server / client 邊界 |
| 11 | [Logging](./foundation/11-logging.md) | Browser 端錯誤回報、BFF 結構化 logger、敏感資訊過濾 |
| 12 | [Testing](./foundation/12-testing.md) | Vitest + RTL、WS mock、fake timers、Playwright 範圍 |
| 13 | [Security Headers](./foundation/13-security-headers.md) | CSP（nonce）、HSTS、Referrer-Policy、`middleware.ts` + `next.config.ts` 配置 |
| 14 | [Visitor](./foundation/14-visitor.md) | `lib/visitor.ts`:`helpzy.vid` HMAC 簽發 / 解析、與 stateless CSRF 配對、Session/Visitor 並存 |
| 15 | [WS Ticket Helper](./foundation/15-ws-ticket.md) | `lib/ws-ticket.ts`:auth(JWT 注入)與 anonymous(visitor cookie 透傳)兩條換票路徑 |
