# 08 — BFF Proxy（`lib/bff.ts`）

## 目的

BFF 對 Go Backend 的唯一進出口。負責：

- 從 Session 取 access JWT 並注入 `Authorization` Header
- Access JWT 即將過期時自動呼叫 backend `/api/v1/auth/refresh`，**原子更新 Session 中的 access + refresh token**
- Backend 錯誤 → `ApiError` 映射（見 [03-error](./03-error.md)）
- Timeout、network error 統一處理

> Backend 的 refresh **同時 rotate 兩個 token**:新 access + 新 refresh,舊 refresh token 進入 reuse detection 觀察區。若 BFF 只更新 access 不更新 refresh,下次 refresh 會帶舊 refresh → backend 偵測為 reuse → 撤銷整個 family。Token 結構與 family 機制見 [backend/jwt-auth-spec.md](../../../../backend/docs/specs/jwt-auth-spec.md)。

> Browser ↔ BFF 的 fetch helper 是 [`lib/api.ts`](./04-api-client.md)；本檔是 **BFF ↔ Backend**。職責不同。

---

## 介面

```ts
// lib/bff.ts
import "server-only";

export interface ProxyOptions<TBody = unknown> {
  method?: "GET" | "POST" | "PUT" | "PATCH" | "DELETE";
  path: string;                  // 例 "/api/v1/auth/ws-ticket"
  body?: TBody;
  headers?: Record<string, string>;

  /**
   * 透傳的 X-Forwarded-For。預設由 caller 傳入；用於 backend 的 IP fingerprint。
   */
  forwardedFor?: string;

  /**
   * 透傳的 X-Request-ID,讓 BFF 與 backend log 可串聯。
   * - 由 caller(Route Handler)從 `logger(req)` 取得 rid 後傳入
   * - 未傳則自動生成 `bff-{uuid}`,但會與 Route Handler 的 logger rid 脫鉤
   */
  requestId?: string;

  /**
   * Timeout 覆寫(毫秒)。
   * 未指定時使用 serverEnv.BFF_PROXY_TIMEOUT_MS(預設 5000)。
   * 跨 region / VPC 部署延遲高的端點可在 caller 端短期覆寫。
   */
  timeoutMs?: number;
}

/**
 * 不需要 JWT 的請求（登入、refresh 本身）。
 */
export async function proxy<TResponse, TBody = unknown>(
  opts: ProxyOptions<TBody>,
): Promise<TResponse>;

/**
 * 從 Session 取 JWT、必要時 refresh、注入 Authorization Header 後轉發。
 * Caller 必須先 requireSession() 確保 sessionId 有效。
 */
export async function proxyWithJwt<TResponse, TBody = unknown>(
  sessionId: string,
  opts: ProxyOptions<TBody>,
): Promise<TResponse>;
```

---

## 內部行為

### 1. Access JWT Refresh 門檻

從 JWT payload 解析 `iat` 與 `exp`(不驗證簽章 — 那是 backend 的責任,BFF 信任自己存的 token)。Refresh 時機是「**剩餘 lifetime 比例 < 5%**」,**不需要任何 env 設定**:

```ts
// Refresh access JWT when less than 5% of its lifetime remains.
// Matches the original absolute threshold (3600s for 86400s TTL ≈ 4.2%),
// but adaptive to whatever TTL backend issues.
const REFRESH_AT_REMAINING_RATIO = 0.05;

function parseJwtPayload(jwt: string): { iat?: unknown; exp?: unknown } {
  const [, payloadB64] = jwt.split(".");
  return JSON.parse(Buffer.from(payloadB64, "base64url").toString());
}

function needsRefresh(jwt: string): boolean {
  const { iat, exp } = parseJwtPayload(jwt);

  // Defensive: malformed / missing claims → refresh aggressively (safe failure)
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

### 為何用「相對比例」而非「絕對秒數」

完整推理見 [decisions/jwt-refresh-relative-ratio.md](../../decisions/jwt-refresh-relative-ratio.md)。摘要:

- **零跨服務耦合**:Backend 改 `JWT_ACCESS_TTL`(1 天 / 30 分 / 7 天皆可),BFF 自動跟上,**不需要同步任何 env**
- **零 env**:消除原 `JWT_REFRESH_THRESHOLD_SECONDS` 與 backend `JWT_ACCESS_TTL` 的隱式不變式 (`threshold < TTL`)
- **失敗模式變保險**:malformed JWT / 缺欄位 → refresh aggressively,而非靜默用壞 token
- **`0.05` 是 hardcoded 設計常數**,不是運維參數;類比 TCP RTO multiplier,不放 env

### 2. Refresh 流程

```ts
import { updateTokens, destroySession } from "@/lib/session";
import { ApiErrors, isApiError } from "@/lib/error";

async function doRefresh(session: Session): Promise<string> {
  let res: { access_token: string; refresh_token: string };
  try {
    res = await proxy<{ access_token: string; refresh_token: string }>({
      method: "POST",
      path: "/api/v1/auth/refresh",
      body: { refresh_token: session.refreshToken },
    });
  } catch (e) {
    // backend 回 401 `token_reused` / `invalid_token` → Session 已死,本地清乾淨
    if (isApiError(e) && e.status === 401) {
      await destroySession(session.id);
      throw ApiErrors.sessionRevoked();
    }
    throw e;
  }

  // 關鍵:原子寫入 access + refresh,缺一不可
  await updateTokens(session.id, res.access_token, res.refresh_token);
  return res.access_token;
}
```

> Backend `/auth/refresh` **rotate 後新舊 refresh 都會換**:回傳新的 `refresh_token`,舊的進入 `refresh_used:` 觀察區。若 BFF 沒寫回新的 refresh,下次 refresh 會帶舊 refresh → backend 判定為 reuse → 整個 family 撤銷。

### 3. proxyWithJwt 完整流程

```ts
import { acquireRefreshLock, releaseRefreshLock, waitForRefresh } from "@/lib/refresh-lock";

export async function proxyWithJwt<TResponse, TBody = unknown>(
  sessionId: string,
  opts: ProxyOptions<TBody>,
): Promise<TResponse> {
  const session = await getSessionById(sessionId);
  if (!session) throw ApiErrors.unauthorized();

  let accessToken = session.accessToken;
  if (needsRefresh(accessToken)) {
    accessToken = await refreshAccess(session);
  }

  return proxy<TResponse, TBody>({
    ...opts,
    headers: {
      ...opts.headers,
      Authorization: `Bearer ${accessToken}`,
    },
  });
}

async function refreshAccess(session: Session): Promise<string> {
  const lockId = await acquireRefreshLock(session.id);

  if (!lockId) {
    // 別人正在 refresh,等他寫完後重讀 Session 拿新 token
    await waitForRefresh(session.id);
    const fresh = await getSessionById(session.id);
    if (!fresh) throw ApiErrors.unauthorized();
    // 防衛性檢查:理論上 fresh.accessToken 是新的,但若 holder 寫入失敗則 needsRefresh 仍 true
    if (needsRefresh(fresh.accessToken)) {
      throw ApiErrors.upstreamUnavailable("refresh did not produce a fresh token");
    }
    return fresh.accessToken;
  }

  try {
    return await doRefresh(session); // 內含 updateTokens
  } finally {
    await releaseRefreshLock(session.id, lockId);
  }
}
```

### 4. proxy 內部 fetch

```ts
import { safeJsonParse } from "@/lib/json";

async function proxy<TResponse, TBody = unknown>(opts: ProxyOptions<TBody>): Promise<TResponse> {
  const url = `${serverEnv.BACKEND_URL}${opts.path}`;
  const headers: Record<string, string> = {
    Accept: "application/json",
    ...opts.headers,
  };
  if (opts.body !== undefined) headers["Content-Type"] = "application/json";
  if (opts.forwardedFor)        headers["X-Forwarded-For"] = opts.forwardedFor;

  // 與 Route Handler 的 logger(req) 對齊的 rid;未傳時 fallback
  headers["X-Request-ID"] = opts.requestId ?? `bff-${randomUUID()}`;

  const ac = new AbortController();
  const timeoutMs = opts.timeoutMs ?? serverEnv.BFF_PROXY_TIMEOUT_MS;
  const timer = setTimeout(() => ac.abort(), timeoutMs);

  try {
    const res = await fetch(url, {
      method: opts.method ?? "GET",
      headers,
      body: opts.body !== undefined ? JSON.stringify(opts.body) : undefined,
      signal: ac.signal,
    });

    if (res.status === 204) return undefined as TResponse;

    const text = await res.text();
    const json = text ? safeJsonParse(text) : undefined;

    if (!res.ok) {
      throw mapBackendError(res.status, (json as any)?.kind, (json as any)?.message ?? "");
    }
    return json as TResponse;
  } catch (e) {
    if (e instanceof ApiError) throw e;
    if ((e as any)?.name === "AbortError") throw ApiErrors.upstreamUnavailable("Backend timeout");
    throw ApiErrors.upstreamUnavailable("Backend unreachable");
  } finally {
    clearTimeout(timer);
  }
}
```

---

## Refresh 的並發保護（`lib/refresh-lock.ts`）

### 為何必要

多個請求(同瀏覽器的並發 API、跨 tab、跨裝置、跨 BFF instance)同時抵達、各自發現 access 即將過期 → 並發呼叫 `/auth/refresh { OLD }` → backend 第一個成功 rotate、其餘觸發 **token reuse detection** → **撤銷整個 family** → **使用者被登出**。

這個情境**單一使用者單一裝置就會撞**:現代 SPA 開頁面就會 fan-out 多個並發 API,只要其中至少兩個落到不同 BFF instance 且當下處於 refresh window,就會發生。**這是 production correctness bug,不是 nice-to-have**。

> in-process `Map<sessionId, Promise>` 不適用:多 instance(K8s 多 pod、Vercel serverless cold start、deploy / scale 期間)各 process 的 Map 互不知情;sticky session 也只能降低機率,deploy / scale 期間仍有死角。

### 解法:Redis 分散鎖

所有 BFF instance 共享 Redis,以 sessionId 為 key 用 `SET NX EX` 達成 cross-instance single-flight:

```ts
// lib/refresh-lock.ts
import "server-only";
import { randomUUID } from "node:crypto";
import { setTimeout as sleep } from "node:timers/promises";
import { redis, withRedisTimeout } from "@/lib/redis";
import { ApiErrors } from "@/lib/error";

const LOCK_KEY = (sid: string) => `bff:refresh-lock:${sid}`;
const LOCK_TTL_SEC  = 10;   // refresh p99 < 2s,留 5x 給 instance crash 後自動釋放
const WAIT_POLL_MS  = 50;
const WAIT_MAX_MS   = 5000;

/**
 * 嘗試取得 refresh lock。
 * 回傳:
 *   - 成功 → 鎖的 ownership id(release 時驗證用)
 *   - 失敗 → null,代表別人持有
 */
export async function acquireRefreshLock(sessionId: string): Promise<string | null> {
  const lockId = randomUUID();
  const res = await withRedisTimeout(
    redis.set(LOCK_KEY(sessionId), lockId, "EX", LOCK_TTL_SEC, "NX"),
  );
  return res === "OK" ? lockId : null;
}

/**
 * 等待別人完成 refresh(lock 消失)。timeout 後 throw upstream_unavailable。
 */
export async function waitForRefresh(sessionId: string): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < WAIT_MAX_MS) {
    const exists = await withRedisTimeout(redis.exists(LOCK_KEY(sessionId)));
    if (!exists) return;
    await sleep(WAIT_POLL_MS);
  }
  throw ApiErrors.upstreamUnavailable("refresh lock wait timeout");
}

/**
 * 釋放鎖。用 Lua 確保 GET + DEL 原子,只刪自己持有的鎖。
 *
 * 為什麼必要:若 A 持鎖、TTL 過期、B 搶到、A 才寫完不該再去 DEL B 的鎖。
 */
const RELEASE_SCRIPT = `
if redis.call("GET", KEYS[1]) == ARGV[1] then
  return redis.call("DEL", KEYS[1])
end
return 0
`;

export async function releaseRefreshLock(sessionId: string, lockId: string): Promise<void> {
  await withRedisTimeout(
    redis.eval(RELEASE_SCRIPT, 1, LOCK_KEY(sessionId), lockId),
  );
}
```

### 行為流程

```
N 個請求 → 各自抵達不同 BFF instance → 各自呼叫 refreshAccess(session)
         ↓
   acquireRefreshLock:Redis SET NX EX
         ↓
   ┌─────┴─────┐
   ↓           ↓
"OK"(贏家)  null(輸家)
   ↓           ↓
doRefresh    waitForRefresh polling(50ms 一輪)
   ├─ POST /auth/refresh         ↓
   ├─ updateTokens(原子)         lock 消失 → 跳出
   └─ releaseRefreshLock         ↓
                              重讀 Session 拿新 access
   ↓                              ↓
   └────────── 兩邊都用新 access 繼續代理原請求 ──────────┘
   ↓
backend 只收到 1 次 /refresh,沒撞 reuse,family 完整保留
```

### 設計抉擇

| 議題 | 抉擇 | 理由 |
|------|------|------|
| Lock TTL = 10s | 比 refresh p99 長 5× | Instance crash 後最差等 10s 自動釋放 |
| Polling 50ms | 簡單夠用 | Pub/Sub 更優雅但複雜;refresh < 2s,polling 開銷小 |
| Wait timeout = 5s | 短於 lock TTL | 等不到代表 holder 真的死了,讓 client retry |
| Single Redis,非 Redlock | 對我們規模夠 | Redlock(多節點 + clock drift)是 HA 級複雜性,單 Redis 撐得起 |
| Key 用 sessionId,不用 userId | 多裝置不互相阻塞 | 同使用者多裝置各自獨立 session |
| `randomUUID()` 為 lockId | 防止「TTL 過期後別人搶到、原 holder 又 DEL 別人的鎖」 | Lua 比對 ownership,只刪自己的 |
| 等到後重讀 Session(不信任搶到前的副本) | Holder 已 `updateTokens`,Session 內已是新 token | 不重讀就會用舊的 |

### 不變式

| 不變式 | 後果 |
|--------|------|
| 同一 sessionId 任一時刻最多一個 instance 真的呼叫 backend `/refresh` | 永遠不撞 reuse detection |
| `doRefresh` 成功 → 必先 `updateTokens` 寫回 Session,才 `releaseRefreshLock` | 等候者重讀必拿到新 token |
| `doRefresh` 失敗(例如 backend 401)→ `destroySession`(由 `doRefresh` 內處理)→ `releaseRefreshLock` | 等候者重讀 Session 為 null → throw unauthorized |
| Lock holder process crash | TTL 自動釋放,等候者最差等 10s |

---

## 錯誤映射範例

```
Backend 401 {kind: "session_revoked"} → ApiError("session_revoked", 401)
Backend 401 {kind: "token_reused"}     → ApiError("session_revoked", 401) + BFF 清 Session
Backend 401 {kind: "invalid_token"}    → ApiError("session_revoked", 401) + BFF 清 Session
Backend 401 {kind: "invalid_credentials"} → ApiError("unauthorized", 401)（login 用）
Backend 403 {kind: "origin_role_mismatch"} → ApiError("origin_role_mismatch", 403)
Backend 409 {kind: "user_exists"}      → ApiError("conflict", 409)（register 用）
Backend 500 (no body) → ApiError("internal", 500)（由 mapBackendError 兜底）
Timeout (5s) → ApiError("upstream_unavailable", 502)
DNS 解析失敗 → ApiError("upstream_unavailable", 502)
```

具體 mapping 表在 [03-error.md](./03-error.md)。

---

## 守則

| 守則 | 理由 |
|------|------|
| `import "server-only"` 必加 | 防止 client bundle |
| 任何 BFF → Backend fetch 必走此模組 | 集中 timeout / refresh / 錯誤映射 |
| 不在 Component 內呼叫 `proxy*` | 違反 BFF 邊界，且會在 build 階段失敗（server-only） |
| 不暴露 `BACKEND_URL` 給 browser | 透過 BFF 代理，browser 永遠看不到 backend 真實位置 |
| Refresh 必須走 `lib/refresh-lock.ts` 的 Redis 分散鎖 | 防 family 被並發 refresh 誤撤銷;單 instance / in-process Map 不夠 |
| `doRefresh` 內失敗(401)必先 `destroySession` 再 throw | 等候者重讀 Session 為 null,自然走回 unauthorized 路徑 |
| Caller(Route Handler)應從 `logger(req)` 取 rid 後填入 `requestId` | 讓同一原始請求在 BFF log 與 backend log 帶相同 `request_id`,可在 log aggregator 串聯 |
| `sleep` 用 `node:timers/promises`(stdlib),不自定義 helper、不建 `lib/util.ts` | Node 18+ 已內建 Promise 版 `setTimeout`;1 行的東西不抽,避免雜物抽屜 |
| `safeJsonParse` 從 `@/lib/json` 引入,失敗回 `undefined` 不 throw | 讓 `mapBackendError` 對非 JSON 5xx body 走 fallback `internal` 路徑,而非被外層 catch 誤判為 `upstream_unavailable` |

---

## 測試策略

| 對象 | 方式 |
|------|------|
| `jwtSecondsLeft` | 各種 `exp` 值的解析 |
| `needsRefresh` | 上下邊界、剛好等於 threshold |
| `proxy` | 200 / 204 / 401 / 500 / timeout / DNS fail;mapBackendError 整合 |
| `proxyWithJwt` 正常 | Session 有效、access 未過期 → 注入 Authorization |
| `proxyWithJwt` refresh | access 即將過期 → 呼叫 refresh → Session 兩個 token 都更新、Authorization 用新 access |
| `proxyWithJwt` refresh 失敗 401 | backend 回 401 → 呼叫 `destroySession` → throw `sessionRevoked` |
| `proxyWithJwt` refresh 失敗 500 | throw `upstreamUnavailable`,Session 保留(下次重試) |
| **`acquireRefreshLock` round-trip** | 第一次回非 null lockId、第二次同 sid 立刻回 null |
| **`releaseRefreshLock` 只刪自己的鎖** | A 釋放後 key 消失;A 拿著舊 lockId 嘗試釋放 B 的鎖 → 不影響 B |
| **`waitForRefresh` lock 仍在** | polling 直到 `WAIT_MAX_MS` 後 throw `upstream_unavailable` |
| **`waitForRefresh` lock 消失** | 立刻 resolve |
| **`refreshAccess` 並發(多 instance 模擬)** | 兩個 instance 並發呼叫 → 只有一個進入 `doRefresh`、另一個走 waitForRefresh + 重讀 Session → backend 只收到一次 `/refresh` 呼叫 |
| **`refreshAccess` lock holder crash 模擬** | 手動 set 一個 lock + 不釋放 → 等候者撐到 lock 自然 TTL 過期 → 在 wait timeout 內成功取得新鎖 |
| **`refreshAccess` lock holder 寫入失敗** | doRefresh throw,等候者重讀 Session 為 null → throw unauthorized |

工具：`msw` 攔截 backend fetch，較自然。

---

## 相關文件

- [bff-auth-spec.md](../bff-auth-spec.md) — Token 職責表
- [06-session.md](./06-session.md) — Session 內存 access + refresh token；`updateTokens` 原子更新
- [05-redis.md](./05-redis.md) — Redis client、`withRedisTimeout`、key 命名空間 `bff:`
- [03-error.md](./03-error.md) — 錯誤映射
- [02-config.md](./02-config.md) — `BACKEND_URL` / `BFF_PROXY_TIMEOUT_MS`
- [decisions/jwt-refresh-relative-ratio.md](../../decisions/jwt-refresh-relative-ratio.md) — `needsRefresh` 為何用相對比例
- [backend/jwt-auth-spec.md](../../../../backend/docs/specs/jwt-auth-spec.md) — Token rotation、family 機制
- [backend/features/auth-feature-spec.md](../../../../backend/docs/specs/features/auth-feature-spec.md) — `/auth/refresh` 政策層流程、reuse detection
