# 12 — TDD 測試策略

## 目的

規範前端的測試工具、檔案位置、命名、各層測試方式。配合 [frontend/CLAUDE.md](../../../CLAUDE.md) 的 **Red → Green → Refactor** 強制。

---

## 工具棧

| 用途 | 工具 |
|------|------|
| Test runner | Vitest 4 |
| DOM 環境 | jsdom |
| 元件測試 | `@testing-library/react`、`@testing-library/jest-dom`、`@testing-library/user-event` |
| Fetch mock | `msw`（建議）/ `vi.stubGlobal("fetch", ...)` |
| WebSocket mock | `mock-socket` |
| Redis mock | `ioredis-mock` |
| Fake timers | Vitest 內建 `vi.useFakeTimers()` |
| E2E（選用） | Playwright |

相依見 [01-overview.md#套件清單](./01-overview.md#套件清單)。Vitest / RTL / msw 為**主要工具**；其他視場景引入。

---

## 設定檔

`vitest.config.ts`、`vitest.setup.ts` 已在 repo 內(commit 931539a);`tsconfig.json` 的 `paths: { "@/*": ["./*"] }` 已生效。

**但目前 `vitest.setup.ts` 只有 `import "@testing-library/jest-dom"` 一行** — 以下 canonical 版本是 TDD 開工前要**一次合併到位、全量取代**現有 1 行 setup 的最終樣板。後文「Redis mock」「環境變數改寫」「Fetch Mock:msw 慣例」三節會在 context 內重複出現「`// vitest.setup.ts(...)`」片段,**僅為教學用**;實際合併版本以本節為單一真相。

```ts
// vitest.setup.ts(canonical)
import "@testing-library/jest-dom";
import { beforeAll, beforeEach, afterEach, afterAll, vi } from "vitest";
import { server } from "@/__tests__/msw";

// ── 1. 環境變數 stub(必須先於受測模組 import) ──
vi.stubEnv("SESSION_SECRET",        "x".repeat(32));
vi.stubEnv("VISITOR_COOKIE_SECRET", "z".repeat(32));
vi.stubEnv("REDIS_URL",             "redis://mock");
vi.stubEnv("BACKEND_URL",           "http://backend");
// 沒有 JWT refresh threshold env — needsRefresh 用 JWT iat/exp 自算

// ── 2. Redis mock(vi.mock 自動 hoist;共用單一 instance 讓 Lua eval 跨測有效) ──
vi.mock("@/lib/redis", async () => {
  const RedisMock = (await import("ioredis-mock")).default;
  const redis = new RedisMock();
  return {
    redis,
    withRedisTimeout: <T>(p: Promise<T>) => p,
  };
});

// ── 3. msw 全域 server(每測 reset handlers) ──
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

// ── 4. 每測前清空 Redis,避免 cross-test 污染 ──
beforeEach(async () => {
  const { redis } = await import("@/lib/redis");
  await redis.flushall();
});
```

### 順序鐵則

| 元件 | 行為 / 限制 |
|------|------------|
| `vi.mock("@/lib/redis", ...)` | Vitest 自動 hoist 到檔頂;factory 在受測模組首次 `import @/lib/redis` 時才 lazy 執行 |
| `vi.stubEnv(...)` | 同步呼叫,寫哪行跑哪行;**必須在測試檔 import 受測模組之前**,模組頂層 `serverEnv.X` 才能讀到 stub 值 |
| `import "@testing-library/jest-dom"` | 註冊 DOM matchers 到 `expect`;順序對它無影響 |
| `beforeAll / beforeEach / afterEach / afterAll` | 註冊 hook,執行時機在每個 test 前後;順序對註冊無影響 |

### 守則

| 守則 | 理由 |
|------|------|
| 唯一一份 `vitest.setup.ts`,不再依測試類型分檔 | 設定差異全靠 per-test `vi.stubEnv` / `server.use(...)` 表達;多份 setup 會在 watch mode 出現「不知道哪份生效」的迷霧 |
| 改 setup 內容要連 `# 順序鐵則` 一起看 | 漂走順序會在 TDD 起手時表現為「模組讀到的不是 stub 值」這類難以 debug 的症狀 |
| Per-test 改寫 env(如 secret rotation)用 `vi.resetModules()` + `await import(...)` | `vi.stubEnv` 在 test body 內呼叫**不影響已 import 過**的模組;必須 reset + dynamic re-import |
| 不在 setup 註冊任何 backend-specific mock | 那是 per-test 責任(`server.use(...)`);全域 mock 會讓「為什麼這支測試突然過了」變難追 |

---

## 測試指令

```bash
npm test              # watch（TDD 時使用）
npm run test:run      # 跑一次
npm run test:ui       # Vitest UI
npm run test:coverage # 覆蓋率報告
```

---

## 檔案位置與命名

```
components/Chat/MessageBubble/
├── index.tsx
└── index.test.tsx           # 元件測試與實作同層

lib/
├── api.ts
├── api.test.ts              # 模組測試與實作同層
├── session.ts
└── session.test.ts

app/api/auth/login/
├── route.ts
└── route.test.ts            # Route Handler 測試
```

> **不**集中放在 `__tests__/` —— 測試與實作鄰近，TDD 時切換成本最低。

### 命名

```ts
describe("元件 / 模組名稱", () => {
  it("should 預期行為", () => { ... });
});
```

不用 `test`，統一 `it`。

---

## 各層測試方式

| 層 | 測試 | 工具 |
|---|------|------|
| Pure functions / utilities | unit | Vitest |
| `lib/error`、`lib/csrf`、`redact` | unit + table-driven | Vitest |
| `lib/session`、`lib/csrf` 整合 | unit + ioredis-mock | Vitest + ioredis-mock |
| `lib/api`、`lib/bff` | unit + fetch mock | Vitest + msw |
| `lib/chat/reducer` | unit | Vitest |
| `lib/chat/socket`（hook） | unit + WS mock + fake timers | Vitest + mock-socket |
| Pure presentational components | render + assertion | RTL |
| Interactive components | render + user-event | RTL + user-event |
| Route Handler | integration | Vitest + 自製 NextRequest factory |
| Cross-component flow | integration | RTL render 父元件 |
| 端對端 | e2e | Playwright（選用） |

---

## 各層具體寫法

### Pure function

```ts
// lib/error.test.ts
import { mapBackendError } from "./error";

it.each([
  [401, "refresh_reused",  "session_revoked"],
  [403, "csrf_invalid",     "csrf_invalid"],
  [500, undefined,           "upstream_unavailable"],
])("status %i backendKind %s → browserKind %s", (status, backendKind, browserKind) => {
  const e = mapBackendError(status, backendKind, "");
  expect(e.kind).toBe(browserKind);
  expect(e.status).toBe(status);
});
```

### Hook + WS mock

```ts
// lib/chat/socket.test.ts
import { renderHook, act } from "@testing-library/react";
import { Server as MockServer } from "mock-socket";
import { useChatSocket } from "./socket";

it("opens socket after ticket fetched", async () => {
  const wsUrl = "ws://localhost:1234/api/v1/ws/customer";
  const server = new MockServer(wsUrl);
  // 之後 stub fetch 模擬 ticket endpoint...
  const { result } = renderHook(() => useChatSocket({ origin: "customer", onEnvelope: vi.fn() }));
  await act(async () => { /* wait open */ });
  expect(result.current.status).toBe("open");
  server.close();
});
```

### Route Handler integration

```ts
// app/api/auth/login/route.test.ts
import { POST } from "./route";
import { makeRequest } from "@/__tests__/util";

it("returns 401 when backend rejects", async () => {
  // mock lib/bff to throw
  vi.mock("@/lib/bff", () => ({
    proxy: vi.fn().mockRejectedValue(ApiErrors.unauthorized()),
  }));

  const res = await POST(makeRequest({ method: "POST", body: { email: "x", password: "y" } }));
  expect(res.status).toBe(401);
  const body = await res.json();
  expect(body.kind).toBe("unauthorized");
});
```

### Component + user-event

```tsx
// components/Chat/Composer/index.test.tsx
import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { Composer } from ".";

it("trims and sends text on submit", async () => {
  const onSend = vi.fn();
  render(<Composer onSend={onSend} />);
  await userEvent.type(screen.getByRole("textbox"), "  你好  ");
  await userEvent.click(screen.getByRole("button", { name: /送出/ }));
  expect(onSend).toHaveBeenCalledWith("你好");
});
```

---

## BFF 模組 TDD 樣板

BFF 核心模組(`lib/session`、`lib/csrf`、`lib/bff`、`lib/refresh-lock`、`lib/visitor`、`lib/ws-ticket`)的測試難點是**多依賴 + 不純函式**:Redis、fetch、crypto secret、JWT exp。本節是這些模組的共用測試骨架,讓 TDD 第一個紅燈不會卡在 plumbing。

### 共用 helper:`__tests__/util.ts`

```ts
// __tests__/util.ts
import { NextRequest } from "next/server";

/** 建構一個帶指定 cookie / header 的 NextRequest。 */
export function makeRequest(opts: {
  method?: string;
  url?: string;
  cookies?: Record<string, string>;
  headers?: Record<string, string>;
  body?: unknown;
}): NextRequest {
  const cookieStr = Object.entries(opts.cookies ?? {})
    .map(([k, v]) => `${k}=${v}`).join("; ");
  const headers = new Headers({
    "content-type": "application/json",
    ...(cookieStr ? { cookie: cookieStr } : {}),
    ...(opts.headers ?? {}),
  });
  return new NextRequest(opts.url ?? "http://localhost/test", {
    method: opts.method ?? "GET",
    headers,
    body: opts.body !== undefined ? JSON.stringify(opts.body) : undefined,
  });
}

/** 組一個指定 exp(秒)的假 JWT,只需要 payload 可解析,不需要簽章正確(BFF 不驗章)。 */
export function fakeJwt(payload: Record<string, unknown>): string {
  const header  = Buffer.from(JSON.stringify({ alg: "HS256", typ: "JWT" })).toString("base64url");
  const payloadB64 = Buffer.from(JSON.stringify(payload)).toString("base64url");
  return `${header}.${payloadB64}.sig`;
}
```

### Redis mock:`__tests__/redis.ts`

```ts
// __tests__/redis.ts
import RedisMock from "ioredis-mock";

/** 為單一測試建立全新 Redis,避免 cross-test 污染。 */
export function freshRedis() {
  return new RedisMock();
}

// vitest.setup.ts(全域 stub:讓 lib/redis 取到 mock 而非真 Redis)
vi.mock("@/lib/redis", async () => {
  const RedisMock = (await import("ioredis-mock")).default;
  const redis = new RedisMock();
  return {
    redis,
    withRedisTimeout: <T>(p: Promise<T>) => p,
  };
});

// 每個測試前清空,確保獨立
beforeEach(async () => {
  const { redis } = await import("@/lib/redis");
  await redis.flushall();
});
```

> 為什麼**整個 process 共用一個 mock 實例 + 每測 flushall**:`ioredis-mock` 的 `eval`(Lua)在不同 instance 不共享資料,所以 refresh-lock 測試必須與 session 測試打到同一個 mock。`flushall` 比逐 key 清安全。

### Pattern A:HMAC sign/verify round-trip

`lib/session#sign/verify` 與 `lib/visitor#sign/verify` 共用同一套 pattern。Red-Green-Refactor 起手:

```ts
// lib/session.test.ts
import { describe, it, expect, vi } from "vitest";
vi.stubEnv("SESSION_SECRET", "x".repeat(32));

import { sign, verify } from "./session"; // 假設 export 出來(實際是 internal,可改 e2e via getSession)

describe("session#sign/verify", () => {
  it("should round-trip a session id", () => {
    const id = "abc123";
    const cookie = sign(id);
    expect(verify(cookie)).toBe(id);
  });

  it("should reject when signature tampered", () => {
    const [id] = sign("abc123").split(".");
    expect(verify(`${id}.tampered`)).toBeNull();
  });

  it("should reject when value has no separator", () => {
    expect(verify("nodot")).toBeNull();
  });

  it("should reject when sig length mismatch (timingSafeEqual guard)", () => {
    const [id] = sign("abc123").split(".");
    expect(verify(`${id}.short`)).toBeNull(); // 不可拋 RangeError
  });

  it("should reject when secret rotated", () => {
    const cookie = sign("abc123");
    vi.stubEnv("SESSION_SECRET", "y".repeat(32)); // 模擬輪換
    // 注意:env 是模組載入時讀,實務上要 reload 模組或把 secret 改為可注入。詳見「環境變數改寫」一節
    // ...
  });
});
```

> **Internal 函式怎麼測**:若 `sign/verify` 在 `lib/session.ts` 是 internal,有兩條路:(1) 改為 `export`(以 `// @internal` 註記)讓測試直接打;(2) 透過 `createSession` + `getSession` 做 black-box 測試。**TDD 階段建議用 (1)**,實作穩定後可改為 (2) 並把 internal export 移除。

### Pattern B:`createSession` + ioredis-mock

```ts
// lib/session.test.ts
import { createSession, getSessionById, destroySession } from "./session";
import { redis } from "@/lib/redis";

describe("session#createSession", () => {
  it("should write Redis and emit two cookies", async () => {
    const { session, setCookies } = await createSession({
      userId: "u1",
      email: "u1@example.com",
      role: "customer",
      accessToken: "access.jwt",
      refreshToken: "refresh.opaque",
    });

    // Redis 寫入正確
    const stored = await redis.get(`bff:session:${session.id}`);
    expect(stored).not.toBeNull();
    expect(JSON.parse(stored!)).toMatchObject({
      userId: "u1",
      accessToken: "access.jwt",
      refreshToken: "refresh.opaque",
    });

    // 兩條 Set-Cookie,屬性正確
    expect(setCookies).toHaveLength(2);
    expect(setCookies[0]).toMatch(/^helpzy\.sid=/);
    expect(setCookies[0]).toContain("HttpOnly");
    expect(setCookies[1]).toMatch(/^helpzy\.csrf=/);
    expect(setCookies[1]).not.toContain("HttpOnly"); // CSRF 必須 non-HttpOnly
  });

  it("should mark cookies Secure in production", async () => {
    vi.stubEnv("NODE_ENV", "production");
    const { setCookies } = await createSession({ /* ... */ } as any);
    setCookies.forEach(c => expect(c).toContain("Secure"));
  });
});
```

### Pattern C:`updateTokens` 的原子性

這是 refresh 不變式裡最容易實作錯的:**新 access 與新 refresh 必須一起出現**,讀回 Session 兩個欄位都該是新值。

```ts
it("should atomically update both tokens", async () => {
  const { session } = await createSession({ /* ... */ accessToken: "OLD-A", refreshToken: "OLD-R" } as any);
  await updateTokens(session.id, "NEW-A", "NEW-R");

  const fresh = await getSessionById(session.id);
  expect(fresh?.accessToken).toBe("NEW-A");
  expect(fresh?.refreshToken).toBe("NEW-R"); // 缺這條會在 production 觸發 reuse detection
});

it("should keep other fields unchanged", async () => {
  const { session } = await createSession({ userId: "u1", /* ... */ } as any);
  await updateTokens(session.id, "NEW-A", "NEW-R");
  const fresh = await getSessionById(session.id);
  expect(fresh?.userId).toBe("u1"); // 不能漏寫其他欄位
});
```

### Pattern D:`verifyCsrf` 的 timingSafeEqual 邊界

```ts
// lib/csrf.test.ts
import { verifyCsrf } from "./csrf";
import { ApiError } from "./error";
import { makeRequest } from "@/__tests__/util";

const session = { csrfToken: "valid-token" } as any;

describe("csrf#verifyCsrf", () => {
  it("should pass on GET without header", () => {
    expect(() => verifyCsrf(makeRequest({ method: "GET" }), session)).not.toThrow();
  });

  it("should throw when POST missing header", () => {
    expect(() => verifyCsrf(makeRequest({ method: "POST" }), session))
      .toThrow(ApiError);
  });

  it("should throw on length mismatch without panic", () => {
    // timingSafeEqual 要求兩 buffer 等長,length 不同要先擋,不能讓它丟 RangeError
    const req = makeRequest({ method: "POST", headers: { "x-csrf-token": "too-short" } });
    expect(() => verifyCsrf(req, session)).toThrow(ApiError);
  });

  it("should throw on equal-length mismatch", () => {
    const wrong = "x".repeat(session.csrfToken.length);
    const req = makeRequest({ method: "POST", headers: { "x-csrf-token": wrong } });
    expect(() => verifyCsrf(req, session)).toThrow(ApiError);
  });

  it("should pass on match", () => {
    const req = makeRequest({ method: "POST", headers: { "x-csrf-token": session.csrfToken } });
    expect(() => verifyCsrf(req, session)).not.toThrow();
  });
});
```

### Pattern E:`proxyWithJwt` 觸發 refresh(msw + 假 JWT exp)

```ts
// lib/bff.test.ts
import { http, HttpResponse, server } from "@/__tests__/msw";
import { proxyWithJwt } from "./bff";
import { createSession, getSessionById } from "./session";
import { fakeJwt } from "@/__tests__/util";

it("should refresh access token when near expiry, then proxy with new token", async () => {
  const expiringSoon = Math.floor(Date.now() / 1000) + 60; // 剩 60s,< 3600 threshold
  const oldAccess = fakeJwt({ sub: "u1", exp: expiringSoon });
  const newAccess = fakeJwt({ sub: "u1", exp: Math.floor(Date.now() / 1000) + 86400 });

  const { session } = await createSession({
    userId: "u1", email: "u1@x.com", role: "customer",
    accessToken: oldAccess, refreshToken: "OLD-R",
  });

  let refreshCalls = 0;
  let observedAuth = "";
  server.use(
    http.post("http://backend/api/v1/auth/refresh", async ({ request }) => {
      refreshCalls++;
      const body = await request.json() as { refresh_token: string };
      expect(body.refresh_token).toBe("OLD-R");
      return HttpResponse.json({ access_token: newAccess, refresh_token: "NEW-R" });
    }),
    http.post("http://backend/api/v1/test", ({ request }) => {
      observedAuth = request.headers.get("authorization") ?? "";
      return HttpResponse.json({ ok: true });
    }),
  );

  await proxyWithJwt(session.id, { method: "POST", path: "/api/v1/test", body: {} });

  expect(refreshCalls).toBe(1);
  expect(observedAuth).toBe(`Bearer ${newAccess}`); // 用「新」access,不是舊的
  const fresh = await getSessionById(session.id);
  expect(fresh?.accessToken).toBe(newAccess);      // Session 已更新
  expect(fresh?.refreshToken).toBe("NEW-R");       // 兩個 token 都換掉
});

it("should destroy session and throw sessionRevoked on backend 401", async () => {
  const { session } = await createSession({ /* expiring access */ } as any);
  server.use(
    http.post("http://backend/api/v1/auth/refresh", () =>
      HttpResponse.json({ kind: "refresh_reused" }, { status: 401 })),
  );

  await expect(
    proxyWithJwt(session.id, { method: "POST", path: "/api/v1/test", body: {} }),
  ).rejects.toMatchObject({ kind: "session_revoked", status: 401 });

  expect(await getSessionById(session.id)).toBeNull(); // Session 已被清
});
```

### Pattern F:**Refresh 並發**(整個 BFF spec 最難測也最關鍵)

驗證「N 個並發 `refreshAccess` 只觸發 1 次 backend `/refresh`」。`ioredis-mock` 支援 `SET NX EX` 與 Lua `eval`,可在單 process 內模擬多 instance:

```ts
// lib/bff.concurrent.test.ts
import { http, HttpResponse, server } from "@/__tests__/msw";
import { proxyWithJwt } from "./bff";
import { createSession } from "./session";
import { fakeJwt } from "@/__tests__/util";

it("should call backend /refresh exactly once when N requests race", async () => {
  const oldAccess = fakeJwt({ sub: "u1", exp: Math.floor(Date.now() / 1000) + 60 });
  const newAccess = fakeJwt({ sub: "u1", exp: Math.floor(Date.now() / 1000) + 86400 });

  const { session } = await createSession({
    userId: "u1", email: "u1@x.com", role: "customer",
    accessToken: oldAccess, refreshToken: "OLD-R",
  });

  let refreshCalls = 0;
  server.use(
    http.post("http://backend/api/v1/auth/refresh", async () => {
      refreshCalls++;
      await new Promise(r => setTimeout(r, 100)); // 模擬 refresh 慢一點,讓並發競爭明顯
      return HttpResponse.json({ access_token: newAccess, refresh_token: "NEW-R" });
    }),
    http.post("http://backend/api/v1/test", () => HttpResponse.json({ ok: true })),
  );

  const N = 5;
  const results = await Promise.allSettled(
    Array.from({ length: N }, () =>
      proxyWithJwt(session.id, { method: "POST", path: "/api/v1/test", body: {} }),
    ),
  );

  // 所有請求都成功(輸家走 waitForRefresh + 重讀 Session)
  results.forEach(r => expect(r.status).toBe("fulfilled"));
  // 關鍵不變式:backend 只看到 1 次 refresh,沒撞 reuse detection
  expect(refreshCalls).toBe(1);
});

it("should let waiters timeout if holder never releases", async () => {
  // 手動 set 一個 lock 不釋放,模擬 holder crash 但 TTL 還沒到
  const { redis } = await import("@/lib/redis");
  const { session } = await createSession({ /* expiring */ } as any);
  await redis.set(`bff:refresh-lock:${session.id}`, "fake-owner", "EX", 10);

  // waiter 應在 WAIT_MAX_MS (5s) 後拋 upstream_unavailable
  //
  // ── Fake timers 注意事項 ───────────────────────────────────────────
  // 1. Vitest 0.32+ 的 vi.useFakeTimers() 預設會 mock Date,所以 waitForRefresh 內的
  //    `Date.now() - start < WAIT_MAX_MS` 會跟著 advance 一起前進(不必額外設定)
  // 2. waitForRefresh 用 `setTimeout` polling + 真實 redis.exists() Promise — 必須用
  //    `advanceTimersByTimeAsync`(非 `advanceTimersByTime`),否則 setTimeout 推進
  //    後,redis.exists 的 microtask 沒被 flush,polling 卡死
  // 3. 若改成 setInterval-based polling,需加 `vi.useFakeTimers({ shouldAdvanceTime: true })`
  //    讓計時器自動推進(本實作是 setTimeout,不需要)
  // 4. 任何使用 fake timers 的 test 都必須 `vi.useRealTimers()` 還原,否則污染後續測試
  vi.useFakeTimers();
  const pending = proxyWithJwt(session.id, { method: "POST", path: "/api/v1/test", body: {} });
  await vi.advanceTimersByTimeAsync(6000);
  await expect(pending).rejects.toMatchObject({ kind: "upstream_unavailable" });
  vi.useRealTimers();
});

it("should not delete another holder's lock when own ownership expired", async () => {
  // releaseRefreshLock 的 Lua 必須只刪自己的鎖
  const { redis } = await import("@/lib/redis");
  const { acquireRefreshLock, releaseRefreshLock } = await import("./refresh-lock");

  await redis.set(`bff:refresh-lock:sid1`, "owner-B", "EX", 10);
  await releaseRefreshLock("sid1", "owner-A"); // A 嘗試刪 B 的鎖
  expect(await redis.get(`bff:refresh-lock:sid1`)).toBe("owner-B"); // 應該還在
});
```

> **為何不用 in-process Map mock**:`lib/refresh-lock` 的整個價值就是 cross-instance 協調,用 Map 取代等於不測。`ioredis-mock` 在單 process 內提供完整 Redis 語意(含 `SET NX` 與 `eval`),足以模擬多 instance 行為。

### Pattern G:Route Handler 整合測

```ts
// app/api/auth/login/route.test.ts
import { POST } from "./route";
import { http, HttpResponse, server } from "@/__tests__/msw";
import { makeRequest } from "@/__tests__/util";

it("creates session and sets both cookies on backend 200", async () => {
  server.use(
    http.post("http://backend/api/v1/auth/login", () =>
      HttpResponse.json({
        user: { id: "u1", email: "u1@x.com", role: "customer" },
        access_token: "A", refresh_token: "R",
      }),
    ),
  );

  const res = await POST(makeRequest({
    method: "POST",
    body: { email: "u1@x.com", password: "12345678" },
  }));

  expect(res.status).toBe(200);
  const setCookies = res.headers.getSetCookie();
  expect(setCookies).toHaveLength(2);
  expect(setCookies.some(c => c.startsWith("helpzy.sid="))).toBe(true);
  expect(setCookies.some(c => c.startsWith("helpzy.csrf="))).toBe(true);

  const body = await res.json();
  expect(body).toEqual({ user: { id: "u1", email: "u1@x.com", role: "customer" } });
  expect(body.access_token).toBeUndefined(); // 不可外洩 token
});

it("triggers link-visitor when vid cookie present, ignores failure", async () => {
  let linkCalls = 0;
  server.use(
    http.post("http://backend/api/v1/auth/login", () => HttpResponse.json({ /* ... */ } as any)),
    http.post("http://backend/api/v1/auth/link-visitor", () => {
      linkCalls++;
      return HttpResponse.json({ kind: "internal" }, { status: 500 }); // 故意失敗
    }),
  );

  // 預先用 lib/visitor 簽一個合法 vid cookie
  const { issueVisitorCookie } = await import("@/lib/visitor");
  const { identity } = issueVisitorCookie();

  const res = await POST(makeRequest({
    method: "POST",
    cookies: { "helpzy.vid": identity.cookieValue },
    body: { email: "u1@x.com", password: "12345678" },
  }));

  expect(linkCalls).toBe(1);
  expect(res.status).toBe(200); // link 失敗不影響 login success
});
```

### 環境變數改寫

模組頂層 `import { serverEnv } from "@/lib/env.server"` 是**載入時**讀取。要在測試改寫:

```ts
// vitest.setup.ts
vi.stubEnv("SESSION_SECRET", "x".repeat(32));
vi.stubEnv("VISITOR_COOKIE_SECRET", "z".repeat(32));
vi.stubEnv("REDIS_URL",      "redis://mock");
vi.stubEnv("BACKEND_URL",    "http://backend");
// 沒有 JWT refresh threshold env — needsRefresh 用 JWT iat/exp 算
// ...在 import 受測模組之前
```

> Per-test 改寫 secret(如測 secret rotation)需要 `vi.resetModules()` + `await import(...)` 動態載入。**TDD 階段先不測 rotation**,留到 secret rotation 流程實作時再補。

---

## Fetch Mock：msw 慣例

```ts
// vitest.setup.ts（加入）
import { server } from "@/__tests__/msw";
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());
```

```ts
// __tests__/msw.ts
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";

export const server = setupServer();
export { http, HttpResponse };
```

每個測試自行 `server.use(...)` 設定 handler，**避免共用全域 handler 造成測試耦合**。

---

## Fake Timers

涉及 backoff / 心跳 / debounce / throttle 的測試必用 fake timers：

```ts
it("reconnects with exponential backoff", async () => {
  vi.useFakeTimers();
  const { result } = renderHook(() => useChatSocket(opts));
  // trigger disconnect
  await act(async () => { vi.advanceTimersByTime(1_000); });
  // ...
  vi.useRealTimers();
});
```

否則測試會真的 sleep 30 秒。

---

## 覆蓋率

### 目標

| 層 | 行覆蓋 | 條件覆蓋 |
|---|--------|---------|
| `lib/**` | ≥ 90% | ≥ 80% |
| `components/**` | ≥ 80% | — |
| `app/api/**/route.ts` | ≥ 85% | ≥ 70% |
| `app/**/page.tsx` | 不強求 | — |

### 排除清單

`vitest.config.ts` 的 `coverage.exclude` 至少要排：

```ts
coverage: {
  exclude: [
    "**/node_modules/**",
    "**/*.test.*",
    "**/__tests__/**",
    "**/*.config.*",
    "**/types.ts",
    ".next/**",
  ],
}
```

---

## E2E（Playwright）— 何時用

| 適用 | 不適用 |
|------|-------|
| 關鍵 user flow（登入 → 送訊息 → handoff） | 單純元件互動（RTL 即可） |
| 跨 server / browser 行為（Session cookie、CSRF） | 商業邏輯 |
| Smoke test | 高頻 unit test |

E2E 跑得慢，**只測 happy path + 一兩個關鍵失敗分支**，其他靠 unit / integration 覆蓋。

範例 user flow：
1. 顧客登入 → 看到 chat 首頁
2. 送一則訊息 → AI 回應出現
3. 觸發 escalate → system event 顯示等待
4. 客服 dashboard 看到 handoff → 接手
5. 客服送訊息 → 顧客端看見

---

## 守則

| 守則 | 理由 |
|------|------|
| 一律 TDD：先寫紅、再寫綠、再 refactor | CLAUDE.md 強制 |
| 不打真實 Redis / Backend / WS | testcontainers 過重；用 mock 取代 |
| 一個測試一個斷言主題 | 失敗訊息清楚 |
| 用 RTL queries（`getByRole`），不用 `data-testid` 滿天飛 | a11y-by-default |
| msw handler 不共用 | 避免測試耦合 |
| Fake timers 用完一定 `useRealTimers` | 否則下一個測試卡住 |
| `npm run test:run` 必須在 CI 跑過 | PR 才能合 |

---

## 相關文件

- [frontend/CLAUDE.md](../../../CLAUDE.md) — TDD 強制原則
- [decisions/testing-vitest.md](../../decisions/testing-vitest.md) — Vitest 選型決策
- [10-components.md](./10-components.md) — 元件測試樣板
- [09-route-handler.md](./09-route-handler.md) — Route Handler 測試樣板
