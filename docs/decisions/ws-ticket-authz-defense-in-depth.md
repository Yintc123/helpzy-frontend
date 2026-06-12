# 決策:WS Ticket `role × origin` 採用雙層 Defense in Depth

**決定**:`POST /api/chat/ws-ticket` 對「JWT role 必須等於 body.origin」這條 authz 規則,**BFF 與 Backend 都要檢查**:

- **BFF**(Next.js Route Handler):快速失敗,改善 UX,在收到請求那一刻就擋下顯而易見的 mismatch
- **Backend**(Go service):權威性檢查,絕對不依賴 BFF 是否預擋過

兩層**必須維持相同規則**,任何規則變動同 PR 改兩邊。

## 背景

`/api/chat/ws-ticket` 是 Helpzy 唯一同時支援 Session(會員 / 客服)與 Visitor(訪客)兩條軌道的端點:

| 身分 | 該要的 `body.origin` |
|------|---------------------|
| 訪客 | `customer` |
| 會員(`session.role = "customer"`) | `customer` |
| 客服人員(`session.role = "agent"`) | `agent` |

任何身分與 origin 不匹配的組合(例如會員送 `origin = "agent"`、客服送 `origin = "customer"`)都應該擋下 — 前者是權限提升的安全問題,後者是業務語意錯誤。

## 問題

在收到 mismatch 請求時,該由 BFF 還是 Backend 擋,spec 沒明文。導致實作者開 Route Handler 時不知道要不要寫這條 check。

## 替代方案

| 方案 | 描述 | 取捨 |
|------|------|------|
| **本案:雙層 defense in depth** | BFF 預擋 + Backend 兜底 | BFF 快速失敗、UX 好;兩層必須同步維護 |
| a'. 純透傳給 Backend | BFF 不檢查,Backend 唯一權威 | 維護成本低(規則只一處);失敗多 1 個 round trip;沒有兜底層 |
| a''. 只 BFF 擋,Backend 不檢查 | BFF 預擋 + Backend 信任 BFF | **錯誤** — Backend 不該信任任何 client(包括 BFF)在 authz 層的判斷 |

## 選擇本案的理由

### 為何 *這條規則* 適合 defense in depth

通用原則「authz 集中於 backend」適用大多數場景,但**這條規則的性質讓 BFF 預擋是淨收益**:

| 規則特性 | 評估 | Defense in depth 適用嗎? |
|---------|------|---------------------|
| 複雜度 | 極簡(1 行 `session.role === body.origin`) | ✅ 簡單規則 sync 風險極低 |
| 變動頻率 | 極低(role 對應 origin 是業務語意,幾乎不變) | ✅ sync drift 機率極低 |
| 失敗後果 | **高**(顧客拿到 agent ticket = 權限提升) | ✅ 高風險 check 該多一層 |
| 加新 role 時的同步成本 | 低(本來就要 backend / BFF coordinate) | ✅ 不是 sync drift,是 coordinated change |

→ 業界對「角色不可僭越」這類 **simple-but-critical** 規則一致採雙層擋(OWASP API Security Top 10、Google BeyondCorp 對核心提權檢查仍預擋)。

### 為何不能只擋 BFF(a''被排除)

Backend 是內部服務,但**絕對不可假設請求一定經過 BFF**:

- 跨 region / canary 部署:不同 BFF 版本可能 enforce 不同規則
- 內部測試 / 工具直連 backend
- 未來開放第三方 client(API 公開化)

→ Backend 對 authz 必須權威,不依賴邊界層。

### 為何不只擋 Backend(a' 被排除)

- 多 1 個 round trip 才知道錯,UX 差(尤其權限提升攻擊回應應立即清楚)
- BFF 已經有 `session.role` 資訊(從 Redis Session 讀出),擋下成本極低
- Defense in depth 對 critical authz 是業界共識

## 規則(兩層必須相同)

```
session.role === body.origin
```

### Layer 1:BFF 預擋(`app/api/chat/ws-ticket/route.ts`)

```ts
const session = await getSession(req);

// Authn:訪客不能進 agent 軌道(必須登入)
if (!session && body.origin === "agent") {
  throw ApiErrors.unauthorized();
}

// Authz:已登入時 role 必須等於 origin(defense in depth)
if (session && session.role !== body.origin) {
  throw ApiErrors.originRoleMismatch();
}
```

### Layer 2:Backend 兜底(`internal/services/auth/service.go`)

```go
// IssueWSTicket 內:
role, err := ParseRole(claims.Role)
if err != nil { return "", apperror.Internal(err) }
if !originMatchesRole(origin, role) {
    return "", apperror.Forbidden("origin_role_mismatch", "未授權")
}

// IssueAnonymousWSTicket 內:訪客只能 customer origin
if origin != WSOriginCustomer {
    return "", apperror.Forbidden("origin_role_mismatch", "未授權")
}
```

## 同步維護的兩條防線

| 防線 | 機制 |
|------|------|
| **規格契約** | 本 decision doc + backend `auth-feature-spec.md#wsticketorigin-與-role-匹配` 互相引用;任何規則變動必須同 PR 改兩邊 |
| **合約測試** | BFF 與 Backend 各自的 test suite 必須覆蓋完整的 4 種 role × origin 組合(2 種 session role × 2 種 origin);任一邊改規則漏改另一邊,測試紅 |

## 行為矩陣(權威表)

| 身分 | `session.role` | `body.origin` | BFF 行為 | Backend 行為 | Frontend 收到 |
|------|---------------|---------------|---------|-------------|--------------|
| 會員 | `customer` | `customer` | 透傳 | issue ticket | 200 + ticket |
| 會員 | `customer` | `agent` | **403 originRoleMismatch(預擋)** | 不會被呼叫 | 403 `origin_role_mismatch` |
| 客服 | `agent` | `customer` | **403 originRoleMismatch(預擋)** | 不會被呼叫 | 403 `origin_role_mismatch` |
| 客服 | `agent` | `agent` | 透傳 | issue ticket | 200 + ticket |
| 訪客 | — | `customer` | 走 anonymous 軌道 | issue anonymous ticket | 200 + ticket |
| 訪客 | — | `agent` | **401 unauthorized(預擋,authn 層)** | 不會被呼叫 | 401 `unauthorized` |

> Backend 在「BFF 不會被呼叫」的 row 也**仍須**有對應規則 — 假設請求直接打到 backend(繞過 BFF),backend 必須擋下。BFF 預擋只是讓正常路徑提早失敗。

## 與「authz 集中 backend」一般原則的關係

本決策**不違反**「BFF 一般不做 authz 判斷」的原則 — 它是**該原則的例外**,適用條件:

1. 規則極簡(1 行)
2. 失敗後果嚴重(權限提升)
3. 兩層同步維護成本可控

新加的 authz check 若不滿足這 3 個條件,**預設仍走 backend 集中**。

## 相關規格

### Frontend
- [ws-ticket-spec.md](../specs/ws-ticket-spec.md) — Route Handler 完整偽碼
- [foundation/15-ws-ticket.md](../specs/foundation/15-ws-ticket.md) — Layer 1 與 Layer 2 對應守則
- [foundation/14-visitor.md](../specs/foundation/14-visitor.md) — Session × origin 矩陣

### Backend
- [auth-feature-spec.md `WSTicketOrigin 與 role 匹配`](../../../backend/docs/specs/features/auth-feature-spec.md#wsticketorigin-與-role-匹配) — Backend authoritative 實作
- [auth-feature-spec.md `IssueWSTicket`](../../../backend/docs/specs/features/auth-feature-spec.md#issuewsticket已登入) — Layer 2 enforcement
