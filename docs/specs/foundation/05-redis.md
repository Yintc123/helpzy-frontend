# 05 — Redis（BFF）

## 目的

Next.js BFF 端的 Redis client。用於：

- Session 儲存（[06-session](./06-session.md)）
- CSRF Token 副本（[07-csrf](./07-csrf.md)）
- 後端 JWT 暫存（[08-bff-proxy](./08-bff-proxy.md)）

> Backend 端的 Redis（refresh token、family revocation、ws-ticket）走獨立的 `REDIS_URL`，可能與 BFF 共用同一實例，但**不可共用 key**。

---

## 套件選擇：`ioredis`

| 比較 | `ioredis` | `node-redis`（v4+） |
|------|-----------|---------------------|
| 連線復用 | 內建 | 內建 |
| Cluster / Sentinel 支援 | 完善 | 較弱 |
| TypeScript 體驗 | 成熟 | 改善中 |
| Vercel / Edge runtime | Node runtime 才能用 | 同左 |
| 社群慣例 | Next.js 專案多用 ioredis | — |

**決定用 `ioredis`**。若未來 BFF 部署到 Edge runtime，需要改用 Upstash REST client（介面相近，可平滑替換）。

---

## Singleton 連線

Next.js dev mode 會 hot-reload，若每次 import 都建一條新連線會耗盡 Redis 連線池。標準做法是把 client 掛在 `globalThis`：

```ts
// lib/redis.ts
import "server-only";
import Redis from "ioredis";
import { serverEnv } from "@/lib/env.server";
import { logger } from "@/lib/logger";

declare global {
  // eslint-disable-next-line no-var
  var __helpzyRedis: Redis | undefined;
}

function createClient(): Redis {
  const r = new Redis(serverEnv.REDIS_URL, {
    lazyConnect: false,
    maxRetriesPerRequest: 3,
    enableReadyCheck: true,
    // production 啟用 TLS：rediss:// URL 自動切；以下選項僅針對自簽憑證情境
    // tls: serverEnv.NODE_ENV === "production" ? {} : undefined,
  });

  r.on("error", (err) => {
    logger().error("redis error", { err });
  });
  r.on("connect", () => {
    logger().info("redis connected");
  });

  return r;
}

export const redis: Redis = globalThis.__helpzyRedis ?? createClient();
if (serverEnv.NODE_ENV !== "production") {
  globalThis.__helpzyRedis = redis;
}
```

### 為什麼 production 不掛 global

避免 hot-reload bug 在 dev 重連，production 走標準 module-level singleton 即可。production cluster 重啟以新 process 重建連線，沒有 hot-reload 風險。

---

## Key Namespace 慣例

避免與 backend 撞 key，BFF 所有 key 一律以 `bff:` 為 prefix：

| 用途 | Key 格式 | TTL |
|------|---------|-----|
| Session | `bff:session:{sessionId}` | `SESSION_TTL_SECONDS`(預設 30 天,sliding) |
| Refresh lock(防並發 refresh)| `bff:refresh-lock:{sessionId}` | 10 秒(見 [08-bff-proxy.md](./08-bff-proxy.md#refresh-的並發保護libreflesh-lockts)) |
| CSRF 副本(可選,目前綁在 Session 內) | — | — |
| Access / refresh token | 已存在 Session value 內,不另開 key | — |

> Backend 用 `refresh:` / `refresh_used:` / `family_revoked:` / `ws_ticket:` 等 prefix（見 [backend/15-auth.md](../../../../backend/docs/specs/foundation/15-auth.md)），不衝突。

---

## 健康檢查

Next.js 端的 health endpoint 應該驗證 Redis 可達：

```ts
// app/api/health/route.ts
import { redis, withRedisTimeout } from "@/lib/redis";

export async function GET() {
  try {
    const pong = await withRedisTimeout(redis.ping());
    return Response.json({ status: "ok", redis: pong === "PONG" });
  } catch (e) {
    return Response.json({ status: "degraded", redis: false }, { status: 503 });
  }
}
```

Timeout 來自 `serverEnv.REDIS_OP_TIMEOUT_MS`（預設 500ms）；多 region / 跨 VPC 部署時可調長。

---

## 錯誤處理

| 情境 | 處理 |
|------|------|
| `ECONNREFUSED` 啟動時 | Health endpoint 回 503；其他 endpoint throw `ApiErrors.internal()` |
| 單次操作 timeout | 全部 Redis 操作包 `withRedisTimeout(...)`（預設 500ms，由 `REDIS_OP_TIMEOUT_MS` env 控制），超時 throw `ApiErrors.upstreamUnavailable()` |
| Cluster failover 期間 | `ioredis` 自動重連；caller 端正常 throw 由 [03-error](./03-error.md) 統一回應 |

### 建議：包一層 `withTimeout`

```ts
// lib/redis.ts
import { serverEnv } from "@/lib/env.server";

export async function withRedisTimeout<T>(p: Promise<T>): Promise<T> {
  return Promise.race([
    p,
    new Promise<T>((_, rej) =>
      setTimeout(() => rej(new Error("redis timeout")), serverEnv.REDIS_OP_TIMEOUT_MS),
    ),
  ]);
}
```

所有上層（session / csrf / bff-proxy）的 Redis 操作都過這層。

---

## 測試策略

| 對象 | 方式 |
|------|------|
| Unit test 上層模組 | 不打真實 Redis；用 `ioredis-mock` 或自寫 `RedisLike` interface 注入 |
| 整合測試（選用） | Vitest 啟動 `testcontainers` 或 GitHub Actions 用 service container |
| `lib/redis.ts` 本身 | 不寫單獨測試（純配線），由整合測試覆蓋 |

### Mock 範例

```ts
// lib/redis.mock.ts（測試用）
import RedisMock from "ioredis-mock";
export const redis = new RedisMock() as unknown as typeof import("ioredis").default;
```

Vitest setup 用 `vi.mock("@/lib/redis", () => import("@/lib/redis.mock"))`。

---

## 守則

| 守則 | 理由 |
|------|------|
| `import "server-only"` 必加 | 防止 client bundle |
| 所有 key 以 `bff:` 為 prefix | 與 backend 隔離 |
| 所有操作包 timeout | Redis 卡死不該拖死 Route Handler |
| 不 catch 後吞錯 | 由 [03-error](./03-error.md) 統一處理 |
| 不在 hot path 用 `keys *` | Redis 阻塞性掃描；要列舉用 `scan` |

---

## 相關文件

- [02-config.md](./02-config.md) — `REDIS_URL`
- [06-session.md](./06-session.md) — Session 使用 `bff:session:{id}`
- [07-csrf.md](./07-csrf.md) — CSRF 與 Session 綁定
- [08-bff-proxy.md](./08-bff-proxy.md) — JWT 存於 Session value
- [backend/08-redis.md](../../../../backend/docs/specs/foundation/08-redis.md) — Backend Redis 端
