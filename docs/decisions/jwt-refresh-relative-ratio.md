# 決策:Access JWT Refresh 門檻採「相對 lifetime 比例」而非絕對秒數

**決定**:BFF 判斷 access JWT 是否該 refresh,用 **「剩餘比例 < 常數比率(5%)」**(由 JWT 自身的 `iat` / `exp` 推導),而非「剩餘秒數 < 絕對門檻」(env 設定)。

→ 對應 **移除 `JWT_REFRESH_THRESHOLD_SECONDS` 環境變數**。

## 背景

草案 `lib/bff.ts` 的 refresh 判定:

```ts
const JWT_REFRESH_THRESHOLD_SECONDS = 3600;  // env

function needsRefresh(jwt: string): boolean {
  return jwtSecondsLeft(jwt) < JWT_REFRESH_THRESHOLD_SECONDS;
}
```

「3600 秒」這個值是 BFF 自己定的,**但其正確性完全取決於 backend 的 `JWT_ACCESS_TTL`**。預設關係:

```
backend JWT_ACCESS_TTL = 86400 (1 天)
BFF JWT_REFRESH_THRESHOLD_SECONDS = 3600 (1 小時) = 1/24 ≈ 4.2% 的 lifetime
```

## 問題

這個設計是**隱式跨服務耦合**:

```
不變式(沒文件、沒護欄):
  backend JWT_ACCESS_TTL > BFF JWT_REFRESH_THRESHOLD_SECONDS
```

### 失敗模式

| 變動 | 後果 |
|------|------|
| Backend 縮短 `JWT_ACCESS_TTL` 至 1800s | BFF threshold (3600s) 大於 token 整個壽命 → **每個請求都觸發 refresh** → backend `/auth/refresh` 流量爆 |
| BFF 拉高 threshold 至 90000s | `needsRefresh` 永遠為 true → refresh token 0 秒生命期 → reuse detection 觀察區暴大 |

兩者都是 **silent failure**:使用者體驗無變化,只能靠 backend metric 觀察 refresh 流量異常才會發現。可能 production 跑半年無人察覺。

## 觀察:JWT 本身已含足夠資訊

Backend 簽發的 access JWT payload(見 [backend/jwt-auth-spec.md](../../../backend/docs/specs/jwt-auth-spec.md)):

```json
{
  "sub": "...",
  "role": "customer",
  "fid": "...",
  "iat": 1700000000,    ← 簽發時間
  "exp": 1700086400     ← 到期時間 = iat + JWT_ACCESS_TTL
}
```

→ BFF 解 token 即可得到 **完整 lifetime**(`exp - iat`)**與當下進度**(`now - iat`),不需要任何外部 env 告訴它 backend 的 TTL 設多少。

## 替代方案

| 方案 | 是否需要 env | 跨服務耦合 | 適應 backend TTL 變更 | 防呆 |
|------|------------|-----------|-------------------|------|
| **本案:相對比例 (`remaining/lifetime < 5%`)** | ❌ | 無 | ✅ 自動 | 天然安全 |
| a'. 保留絕對 threshold + 文件不變式 | ✅ | 有 | ❌ 需手動 | 弱(靠文件 + review) |
| a''. 絕對 threshold + cold-start 護欄(< 21600s 上限) | ✅ | 仍有 | 部分 | 中 |

## 選擇本案的理由

1. **完全消除跨服務耦合**:backend 改 access TTL → BFF 自動跟上,零協調成本
2. **零 env**:少一個 production env 漏設的可能、少一個 12-testing 的 `stubEnv`
3. **行為一致**:不論 token TTL 是 1 天 / 1 小時 / 30 分鐘,永遠在「剩 5% lifetime」refresh
4. **與原設計精神對齊**:原本 3600s / 86400s ≈ 4.2%,新設計用 5% 是相同數量級
5. **失敗模式變保險**:malformed token / 缺欄位 → 回 `true`(refresh aggressively),這是 safe failure

## 不採用其他方案的理由

**a'(保留 absolute + 文件)**:文件會被忽略,review 會漏。「不變式靠人類記得」是 production 系統大忌。

**a''(absolute + cold-start 護欄)**:護欄要設多高?BFF 不該硬編碼 backend 的 TTL。若設「< 21600 為合理範圍」也只是把人造耦合移到另一個層級。

## 比例常數(`REFRESH_AT_REMAINING_RATIO = 0.05`)為何不放 env

`0.05`(剩 5% 才 refresh)是**設計常數**,不是運維參數。類比:TCP RTO multiplier、HTTP retry exponential base 都是 hardcoded 常數,沒人把它做成 env。

- **真要調**:這是 spec 級決策(影響整個 cluster 行為),改 code 比改 env 適當 — 強迫走 PR review
- **真有運維需要**:幾乎不存在;若哪天出現,再加 env 並寫新的 decision doc

## 實作

```ts
// lib/bff.ts

// Refresh access JWT when less than 5% of its lifetime remains.
// Matches the original absolute threshold (3600s for 86400s TTL ≈ 4.2%),
// but adaptive to whatever TTL backend issues.
const REFRESH_AT_REMAINING_RATIO = 0.05;

function needsRefresh(jwt: string): boolean {
  const { iat, exp } = parseJwtPayload(jwt);

  // Defensive: malformed → refresh aggressively (safe failure)
  if (typeof iat !== "number" || typeof exp !== "number" || exp <= iat) {
    return true;
  }

  const now = Math.floor(Date.now() / 1000);
  const lifetime = exp - iat;
  const remaining = exp - now;

  // Clock skew: token "from future" → treat as freshly issued
  if (remaining > lifetime) return false;

  return remaining / lifetime < REFRESH_AT_REMAINING_RATIO;
}
```

## 影響

### 移除的環境變數

`JWT_REFRESH_THRESHOLD_SECONDS` 從 `lib/env.server.ts` schema、`.env.example`、env 表、依賴表全部清除。

### 跨服務同步契約

`JWT_REFRESH_THRESHOLD_SECONDS` ↔ `backend JWT_ACCESS_TTL` 的同步契約**完全消失**(不再列入 02-config.md 的跨服務同步表)。

### 行為差異

| 場景 | 原行為(absolute 3600s) | 新行為(relative 5%) |
|------|------------------------|---------------------|
| Backend TTL 86400s(預設) | 剩 < 3600s refresh ≈ 剩 4.2% | 剩 < 5% = 剩 < 4320s | 幾乎相同 |
| Backend TTL 縮成 1800s | **每次請求都 refresh**(broken) | 剩 < 90s refresh | 自動正確 |
| Backend TTL 拉成 604800s(7 天) | 剩 < 3600s refresh(threshold 過小) | 剩 < 5% = 剩 < 30240s | 自動正確 |
| 登入後立即 link-visitor(剩 ~99% lifetime) | needsRefresh = false ✅ | needsRefresh = false ✅ | 相同 |

### Backend 契約要求

**Backend 簽發 access JWT 必須包含 `iat` 與 `exp` 欄位**(已在 [backend/jwt-auth-spec.md](../../../backend/docs/specs/jwt-auth-spec.md) 規範)。BFF 解析失敗時 fall back 到 `refresh aggressively`(safe failure)。

## 相關規格

- [foundation/08-bff-proxy.md](../specs/foundation/08-bff-proxy.md) — `needsRefresh` 實作
- [foundation/02-config.md](../specs/foundation/02-config.md) — 跨服務同步契約表(已移除此項)
- [bff-auth-spec.md](../specs/bff-auth-spec.md) — Refresh 策略
- [backend/jwt-auth-spec.md](../../../backend/docs/specs/jwt-auth-spec.md) — JWT payload 含 `iat` / `exp`
