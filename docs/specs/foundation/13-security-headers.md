# 13 — Security Headers / CSP

## 目的

集中規範 BFF 對瀏覽器回應的安全 HTTP headers,作為 XSS / clickjacking / MIME sniffing / referrer 洩漏的**第二道防線**。第一道是程式碼自身(輸出轉義、不用 `dangerouslySetInnerHTML` 等)。

> **為何特別重要**:`helpzy.csrf` cookie 是 non-HttpOnly(Synchronizer Token Pattern 需要),意味著 XSS 一旦得手就能讀到 CSRF token。Strict CSP 是阻止 XSS 注入的關鍵。

---

## Headers 一覽

| Header | 值 | 用途 |
|--------|----|------|
| `Content-Security-Policy` | 見下節 | 防 XSS、限制資源來源 |
| `Strict-Transport-Security` | `max-age=63072000; includeSubDomains; preload` | 強制 HTTPS(僅 production) |
| `X-Content-Type-Options` | `nosniff` | 防 MIME sniffing |
| `X-Frame-Options` | `DENY` | 防 clickjacking(`frame-ancestors` 的舊瀏覽器備援) |
| `Referrer-Policy` | `strict-origin-when-cross-origin` | 跨站只送 origin,不送完整 URL |
| `Permissions-Policy` | `camera=(), microphone=(), geolocation=(), interest-cohort=()` | 關閉用不到的瀏覽器功能 |
| `Cross-Origin-Opener-Policy` | `same-origin` | 隔離 popup window 的 `window.opener` |
| `Cross-Origin-Resource-Policy` | `same-origin` | 防止其他 site 把我們的 response 當資源讀 |

---

## Content-Security-Policy

### 設計原則

| 原則 | 實踐 |
|------|------|
| **No `unsafe-inline` for script** | 用 nonce 或 hash;Next.js 提供 `next/script` + nonce |
| **No `unsafe-eval`** | Next.js production build 不需要;dev mode 暫時允許 |
| **`default-src 'self'`** 兜底 | 任何沒明文允許的資源都拒絕 |
| **`frame-ancestors 'none'`** | 等同 `X-Frame-Options: DENY`,但 CSP 是 spec 規定的正確做法 |
| **WS 直連 backend 必須在 `connect-src`** | 否則 `new WebSocket(env.NEXT_PUBLIC_WS_URL)` 會被擋 |

### Production CSP（建議起點）

```
default-src 'self';
script-src  'self' 'nonce-{NONCE}';
style-src   'self' 'unsafe-inline';   // Tailwind 4 不需 inline,但保留給 React 19 hydration
img-src     'self' data: blob:;
font-src    'self' data:;
connect-src 'self' {BACKEND_URL} {WS_URL};
frame-ancestors 'none';
form-action 'self';
base-uri    'self';
object-src  'none';
upgrade-insecure-requests
```

- `{NONCE}`:每個 request 在 middleware 產生一個 `crypto.randomBytes(16).toString("base64")`,塞進 header 同時透過 `headers().set("x-nonce", nonce)` 讓 Server Component 取用
- `{BACKEND_URL}`:對應 `env.NEXT_PUBLIC_API_URL`(同源時可省略,因為 `'self'` 已涵蓋)
- `{WS_URL}`:對應 `env.NEXT_PUBLIC_WS_URL`(需 `wss://` scheme)

### Development CSP（放寬）

```
default-src 'self';
script-src  'self' 'unsafe-eval' 'unsafe-inline';   // Next.js dev HMR 需要
style-src   'self' 'unsafe-inline';
connect-src 'self' ws://localhost:* http://localhost:* {BACKEND_URL};
img-src     'self' data: blob:;
```

> dev mode 寬鬆是必要妥協;CI / CD pipeline 必須跑 production build 以驗證 CSP 沒擋掉真實流量。

---

## 實作位置

CSP 因為**需要每 request 產生 nonce**,只能在 `middleware.ts` 寫入;其他靜態 headers 可寫在 `next.config.ts` 的 `headers()`。

### Nonce 的執行語意(Edge runtime)

Next.js `middleware.ts` 在 **Edge runtime** 執行,每個 request 都會呼叫一次 `middleware()` 函式;`crypto.getRandomValues` 在每次呼叫**獨立計算**,因此:

| 場景 | nonce 行為 |
|------|----------|
| 同一 request 重複讀 `headers().get("x-nonce")` | 同值(來自同次 middleware 呼叫) |
| 不同 request(無論 cold / warm start) | **必不同**(每次都重 random) |
| Edge instance 重用 | 不影響 nonce — 函式每次呼叫獨立執行 |
| 同 page 多個 inline script | 共用同一 nonce(本 request 唯一) |

**不變式:** nonce 必須**每個 request 都不同**,否則攻擊者可從前次 response cache 偷到 nonce 後注入腳本。`crypto.getRandomValues` 已保證這點,不可改用 `Math.random()` 或快取 nonce。

> CDN / 靜態頁面 cache:任何含 nonce 的 HTML 都**不可** 被 CDN edge cache(否則同 nonce 會被多個 client 共用)。對純 SSG 頁(無 inline script、無 nonce)CSP 可改用 `'strict-dynamic'` + hash 模式以利 cache,本專案 MVP 不採。

### `middleware.ts`（產生 nonce + CSP）

```ts
// middleware.ts
import { NextRequest, NextResponse } from "next/server";
import { env } from "@/lib/env";   // public schema(已驗過,zod 在 Edge runtime 可用)

export function middleware(req: NextRequest) {
  const nonce = Buffer.from(crypto.getRandomValues(new Uint8Array(16))).toString("base64");
  // NODE_ENV 是 Next.js 內建保留 var,middleware 中可直接讀
  const isDev = process.env.NODE_ENV !== "production";

  // connect-src 只列「絕對 URL」(以 / 開頭的同源 URL 已被 'self' 涵蓋)
  const apiOrigin = env.NEXT_PUBLIC_API_URL.startsWith("http") ? env.NEXT_PUBLIC_API_URL : "";

  const csp = [
    "default-src 'self'",
    isDev
      ? "script-src 'self' 'unsafe-eval' 'unsafe-inline'"
      : `script-src 'self' 'nonce-${nonce}'`,
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data: blob:",
    "font-src 'self' data:",
    `connect-src 'self' ${apiOrigin} ${env.NEXT_PUBLIC_WS_URL}`.trim().replace(/\s+/g, " "),
    "frame-ancestors 'none'",
    "form-action 'self'",
    "base-uri 'self'",
    "object-src 'none'",
    !isDev && "upgrade-insecure-requests",
  ].filter(Boolean).join("; ");

  const res = NextResponse.next();
  res.headers.set("Content-Security-Policy", csp);
  res.headers.set("x-nonce", nonce);  // 給 Server Component 透過 headers() 讀取
  return res;
}

// 排除靜態資源,降低 middleware overhead
export const config = {
  matcher: [
    "/((?!_next/static|_next/image|favicon.ico|.*\\.(?:svg|png|jpg|jpeg|gif|webp)$).*)",
  ],
};
```

### `next.config.ts`（靜態 headers）

```ts
// next.config.ts
import type { NextConfig } from "next";

const isProd = process.env.NODE_ENV === "production";

const securityHeaders = [
  { key: "X-Content-Type-Options", value: "nosniff" },
  { key: "X-Frame-Options", value: "DENY" },
  { key: "Referrer-Policy", value: "strict-origin-when-cross-origin" },
  {
    key: "Permissions-Policy",
    value: "camera=(), microphone=(), geolocation=(), interest-cohort=()",
  },
  { key: "Cross-Origin-Opener-Policy", value: "same-origin" },
  { key: "Cross-Origin-Resource-Policy", value: "same-origin" },
  ...(isProd
    ? [{
        key: "Strict-Transport-Security",
        value: "max-age=63072000; includeSubDomains; preload",
      }]
    : []),
];

const nextConfig: NextConfig = {
  async headers() {
    return [
      { source: "/:path*", headers: securityHeaders },
    ];
  },
};

export default nextConfig;
```

### Server Component 使用 nonce

```tsx
// app/layout.tsx
import Script from "next/script";
import { headers } from "next/headers";

export default async function RootLayout({ children }: { children: React.ReactNode }) {
  const nonce = (await headers()).get("x-nonce") ?? undefined;

  return (
    <html lang="zh-Hant">
      <body>
        {children}
        {/* 任何 inline script 必須帶 nonce */}
        <Script id="boot" nonce={nonce}>{`/* ... */`}</Script>
      </body>
    </html>
  );
}
```

> 99% 情況不需要 inline script(Next.js 自家的 hydration script 會自動帶 nonce)。`next/script` 的 `nonce` prop 是給少數第三方 inline snippet 用的。

---

## Cookie 安全屬性回顧

Headers 之外,cookie 自身的安全屬性同等重要(已在 06 / 07 章規範,此處彙整):

| Cookie | HttpOnly | Secure(prod) | SameSite | 理由 |
|--------|---------|-------------|----------|------|
| `helpzy.sid` | ✅ | ✅ | `Lax` | Session ID 不可被 JS 讀 |
| `helpzy.csrf` | ❌ | ✅ | `Lax` | Synchronizer Token Pattern 需 JS 讀後送 Header |
| `helpzy.vid` | ✅ | ✅ | `Lax` | Visitor ID 不可被 JS 讀 |

> 「為何 csrf 是 non-HttpOnly 還算安全」見 [07-csrf.md](./07-csrf.md#為什麼-csrf-cookie-是-non-httponly)。

---

## CSP 違規回報（選用）

可加 `report-to` 或 `report-uri` 把違規回報到 BFF endpoint,協助偵測 XSS 嘗試:

```
Content-Security-Policy: ...; report-to csp-endpoint
Report-To: {"group":"csp-endpoint","max_age":10886400,"endpoints":[{"url":"/api/csp-report"}]}
```

對應 `app/api/csp-report/route.ts` 將 violation log 至 [11-logging](./11-logging.md);**必須 rate-limit**(同 client-errors endpoint)。MVP 不必上,但留個位。

---

## 與其他模組的關係

| 模組 | 關聯 |
|------|------|
| [02-config.md](./02-config.md) | `NEXT_PUBLIC_API_URL` / `NEXT_PUBLIC_WS_URL` → CSP `connect-src` |
| [06-session.md](./06-session.md) | Session cookie 屬性 |
| [07-csrf.md](./07-csrf.md) | CSRF cookie non-HttpOnly 設計 |
| [11-logging.md](./11-logging.md) | CSP violation 回報走 client-errors 邏輯 |

---

## 守則

| 守則 | 理由 |
|------|------|
| Production 禁止 `unsafe-eval` | Next.js production build 不需要 |
| Production 禁止 `unsafe-inline` for script | 走 nonce |
| `default-src 'self'` 必設 | 兜底任何遺漏的 directive |
| 新增第三方 script / iframe / API 前先評估 CSP | 不要為了便利全面放寬 |
| Dev / Prod CSP 顯式分開,不要靠 `NODE_ENV` 散落各處判斷 | 集中在 middleware 邊界 |
| HSTS preload **僅 production** | dev / staging 開了會卡死 localhost https |

---

## 測試策略

### 單元 / 整合

| 對象 | 案例 |
|------|------|
| `middleware.ts` | dev / prod 兩種 CSP 字串生成正確;nonce 每次不同;`x-nonce` header 有送出 |
| `next.config.ts` headers | production build 後 `curl -I /` 含全部 headers;dev build 不含 HSTS |
| CSP `connect-src` | 包含 `NEXT_PUBLIC_API_URL` / `NEXT_PUBLIC_WS_URL` 設定值 |
| `report-to` endpoint(若實作) | rate limit 起作用、log 含 violation 資料 |

### Lint / smoke

CI 跑一次 `next build && next start` 後對首頁打 `curl -I`,grep 必要 header 存在:

```bash
# scripts/check-headers.sh
set -e
HEADERS=$(curl -sI http://localhost:3000/)
for h in "content-security-policy" "x-content-type-options" "x-frame-options" "referrer-policy"; do
  echo "$HEADERS" | grep -qi "^$h:" || { echo "missing: $h"; exit 1; }
done
echo "✓ all security headers present"
```

加進 GitHub Actions,擋掉因 config refactor 不慎拿掉 header 的 PR。
