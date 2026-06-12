# 決策:Session 過期時間以 Redis TTL 為單一真相

**決定**:Session 的「是否過期 / 還剩多久過期」由 **Redis key 的 TTL** 唯一決定;Session struct 內**不存任何過期時間欄位**(無 `expiresAt`、無 `expireAt`、無 `validUntil` 等);需要查詢剩餘時間時呼叫 `redis.ttl(key)`。

## 背景

Session 存於 Redis 時,「過期時間」會被記在**兩個獨立的地方**:

1. **Redis TTL**:`SET ... EX 2592000`,Redis 自動 DEL 過期 key
2. **Session JSON 內的欄位**(草案曾有 `expiresAt`):序列化進 value 內,讀出時可比對 `Date.now()`

原始 `lib/session.ts` 草案在 `readSession` 同時檢查兩者:

```ts
async function readSession(id: string): Promise<Session | null> {
  const raw = await withRedisTimeout(redis.get(key(id)));
  if (!raw) return null;
  const s = JSON.parse(raw) as Session;
  if (s.expiresAt < Date.now()) return null;  // ← double-check
  return s;
}
```

意圖是「雙保險」,但與 sliding window 設計撞牆。

## 問題

`touchSession` 的職責是 sliding window — 每次成功請求就重設 TTL:

```ts
await redis.expire(key(sid), SESSION_TTL_SECONDS);
```

但 touch 只動 Redis TTL,**沒有更新 JSON 內的 `expiresAt`**(那需要 `GET → 修改 → SET` 兩 round trip,且會與 `updateTokens` 競態覆蓋 fresh tokens)。

→ 結果:Session 被持續使用、Redis TTL 一直在 30 天後,但 JSON 內的 `expiresAt` 永遠是**登入那一刻 + 30 天**。

→ 過了原始 `expiresAt` 那天,double-check 永遠 `s.expiresAt < Date.now()` 成立 → `readSession` 永遠回 null → **sliding window 形同失效,使用者每 30 天必重登**。

## 替代方案

| 方案 | 描述 | 取捨 |
|------|------|------|
| **本案:Redis TTL 為真相 + 移除欄位** | 移除 double-check;**`expiresAt` 欄位整個拿掉** | 從根源消除誤用可能;Session struct 純化 |
| a'. 保留欄位 informational | 移除 double-check,但欄位留著做顯示 | 認知陷阱仍在 — reader 看到欄位仍可能寫 `if (s.expiresAt < ...)` |
| b. 強同步 + Lua 原子腳本 | `touchSession` 用 Lua GET-modify-SET 同步更新 JSON 與 TTL | 多 1 個要維護 / 測試的 Lua script;`ioredis-mock` 對 cjson 支援不完整;沒有對應收益 |
| c. JSON 為真相 | `readSession` 仍以 JSON 判定,Redis TTL 加 buffer 當 GC 兜底 | 多餘的雙寫;Redis 是 storage 卻不信任,設計反直覺 |

## 選擇本案的理由

1. **Redis 已是 Session 的 single storage**:再加一個閘門等於把同一份資訊存兩份,維護成本高、易分歧
2. **GC 模型一致**:Redis 自動 DEL 過期 key 是業界共識,信任它最自然
3. **sliding window 才有效**:不會被「JSON 欄位沒跟著 touch」噎死(就是原始草案撞到的問題)
4. **從根源消除誤用**:沒有欄位就沒辦法寫出 `if (session.expiresAt < Date.now())` 這種會壞掉的程式碼。比「欄位留著但靠註解警告」更可靠 — 文件不會被執行,型別會
5. **時鐘漂移風險可接受**:BFF 與 Redis 都在同一 VPC,NTP 同步下漂移以毫秒計
6. **失敗模式無資安後果**:萬一 Redis bug 放行過期 session,backend 端的 access JWT 仍會在 1 天內過期 → 觸發 refresh → backend 撤銷已失效的 family → 自動回到 unauthorized 路徑

## 不採用其他方案的理由

**a'(保留欄位 informational)**:reader 看到 `Session.expiresAt: number` 仍會合理推測它能用,需要靠 code review / 註解擋。但 review 會漏、註解會被忽略 — 移除欄位是更強的保證。

**b(Lua 強同步)**:解了並發但加了測試與維護成本,且收益僅是「保留一個沒人用的欄位」。

**c(JSON 為真相)**:Redis 是 storage,卻在 storage 外再加一層判定,違反 SRP。

## 為何保留 `createdAt` 卻移除 `expiresAt`

兩者性質不同:

| 欄位 | 性質 | 是否會撒謊 |
|------|------|----------|
| `createdAt` | **事實**(登入那一刻,不可變) | 永遠正確 ✅ |
| `expiresAt` | **預測**(deadline,但 sliding 會延展) | 隨時間越來越錯 ❌ |

`createdAt` 留著作觀測欄位(session lifetime metric 在 destroy 時可用);`expiresAt` 移除避免認知陷阱。

## 影響

### `Session` 結構

```diff
interface Session {
  id: string;
  userId: string;
  email: string;
  role: "customer" | "agent";
  accessToken: string;
  refreshToken: string;
  csrfToken: string;
- expiresAt: number;  // 移除
  createdAt: number;  // 保留(觀測用)
}
```

### `readSession` / `getSessionById`

```ts
async function readSession(id: string): Promise<Session | null> {
  const raw = await withRedisTimeout(redis.get(key(id)));
  if (!raw) return null;
  return JSON.parse(raw) as Session;
  // 沒有 expiresAt 欄位可比對 — Redis 還能 GET 到就代表 TTL 未到
}
```

### `touchSession`

仍只呼叫 `redis.expire(key, SESSION_TTL_SECONDS)`;由於 Session struct 已無時間欄位,**沒有 JSON 需要同步更新**,設計上不存在「兩個來源」問題。

### Cookie MaxAge

仍取 `SESSION_TTL_SECONDS`(env),與 Redis TTL 對齊。Cookie 與 Redis TTL 是「兩端同步延展」。

### 想知道 session 何時過期?

`redis.ttl(\`bff:session:${id}\`)` 永遠回正確答案:

| 回傳值 | 意義 |
|--------|------|
| `> 0` | 還剩 n 秒過期 |
| `-2` | key 不存在(已過期或從未存在) |
| `-1` | key 存在但沒設 TTL(本系統不該發生) |

若需要常用,可在 `lib/session.ts` 加 `getSessionExpiry(id) => Promise<number | null>` helper,但 YAGNI 預設不加。

## 觀測

- **Session 年齡**:`Date.now() - session.createdAt`,在 destroy / 自然 expire 時 log,可拿來算 p50 / p99 session lifetime
- **過期判定**:永遠靠 `getSessionById(id)` 回 null,不要自行算

## 相關規格

- [foundation/06-session.md](../specs/foundation/06-session.md) — Session 介面與實作要點
- [foundation/02-config.md](../specs/foundation/02-config.md) — `SESSION_TTL_SECONDS` 與 backend `JWT_REFRESH_TTL` 的同步契約
- [bff-auth-spec.md](../specs/bff-auth-spec.md) — Session 跨服務契約
