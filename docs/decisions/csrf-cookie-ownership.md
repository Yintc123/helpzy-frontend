# 決策:`helpzy.csrf` Cookie 由 Active 軌道擁有

**決定**:`helpzy.csrf` 是**單一**共享 cookie,任一時刻由「當前 active 身分軌道」擁有 — Session 在就由 session 擁有,只有 visitor 在才由 visitor 擁有。所有寫 / 清 csrf 的操作必須先查另一軌道狀態,確保不撞死活著的擁有者。

## 背景

Helpzy 支援兩條身分軌道:

| 軌道 | Cookie | CSRF 模式 |
|------|--------|----------|
| Session(已登入) | `helpzy.sid`(HttpOnly) | Synchronizer Token Pattern(token 存 Session、比對 `session.csrfToken`) |
| Visitor(匿名) | `helpzy.vid`(HttpOnly) | Stateless Double-Submit(cookie value === header value) |

兩條軌道的 CSRF 都用**同名** `helpzy.csrf` cookie,因為:

- 前端 `lib/csrf-cookie.ts` 永遠讀同一個 cookie 名(寫死在 regex 內)
- 「目前我是訪客還是已登入」前端無法可靠判斷(`helpzy.sid` 是 HttpOnly,JS 讀不到)
- 若分 `helpzy.csrf.s` / `helpzy.csrf.v`,前端勢必要先打 `/api/me` 探測身分才能選對 cookie → 每個 mutating request 多 1 個 round trip

## 問題

兩條軌道生命週期會交錯,如果 BFF 各操作各管各的,共享 cookie 會被互相撞死:

### 場景 A:Logout 後訪客模式 csrf 失效

```
登入(sid + vid + csrf="S1")
  ↓
Logout: destroySession 清 sid + 清 csrf
  vid 刻意保留(讓登出後仍能用同一 vid 延續舊對話)
  結果:browser 剩 vid,csrf 不見
  ↓
下個訪客 ws-ticket 請求 → verifyCsrfStateless 找不到 cookie → 403
```

### 場景 B:`ensureVisitor` 撞死 Session csrf

```
已登入(sid + csrf="S1",無 vid)
  ↓
某 endpoint 呼叫 ensureVisitor
  → 發現無 vid → issueVisitorCookie → 寫 csrf="V1"(覆蓋 S1)
  ↓
下個受保護 mutating request: header(V1) ≠ session.csrfToken(S1) → 403
```

### 場景 C:`clearVisitorCookies` 撞死 Session csrf

```
已登入 + 殘留 vid(sid + vid + csrf="S1")
  ↓
某訪客專用 endpoint 收 backend invalid_visitor
  → clearVisitorCookies() 清 vid + 清 csrf
  ↓
下個受保護 mutating request:cookie 沒 csrf → 403
```

## 替代方案

| 方案 | 描述 | 問題 |
|------|------|------|
| **本案:單一 cookie + active 軌道擁有規則** | `helpzy.csrf` 寫死同名,寫 / 清前查另一軌道 | BFF 多 3 條 if-check |
| a'. 雙 cookie(`helpzy.csrf.s` / `helpzy.csrf.v`) | 各軌道擁有自己的 cookie | 前端要先知道身分才能選對 cookie,但 `sid` 是 HttpOnly 無法判斷 → 反 BFF 模式 |
| a''. 每次請求重發 csrf | login 後每個 response 都重發 csrf | 多餘的 cookie 流量;不解 logout 場景(swap 仍需協調) |

## 選擇本案的理由

1. **前端零負擔**:`lib/csrf-cookie.ts` 永遠 `document.cookie.match(/helpzy\.csrf=...)`,不必知道身分
2. **與業界對齊**:GitHub / Google / AWS Console 都是單一 csrf cookie
3. **複雜度集中在 BFF**:server-side 規則由 spec + test 鎖死,比把選擇推給瀏覽器可靠
4. **零認知陷阱**:cookie 集合就是 minimal — 永遠只有 1 個 csrf cookie 存在

## 不採用其他方案的理由

**a'(雙 cookie)**:把「我是誰」的選擇推給前端,但前端拿不到可靠資訊。本來 BFF 的核心價值就是「複雜度留在 server,瀏覽器拿到的東西簡單」。

**a''(每次重發)**:多餘流量,且不解登出場景。

## 擁有規則(三條)

| 操作 | 行為 |
|------|------|
| **`createSession`(login / register)** | 寫 session csrf(覆蓋任何既有 visitor csrf — 使用者要進 session 軌道了,正確覆蓋) |
| **`destroySession`(logout)** | 清 sid;**csrf 處理由 caller 決定**: <br>• vid 存在 → 發新 visitor csrf(swap,讓訪客模式可用) <br>• vid 不存在 → 清 csrf |
| **`ensureVisitor`** | • sid 存在 → 寫 vid,**不寫 csrf**(session 擁有,不可覆蓋) <br>• sid 不存在 → 寫 vid + 寫 visitor csrf |
| **`clearVisitorCookies(req)`** | • sid 存在 → 清 vid,**不清 csrf**(session 擁有) <br>• sid 不存在 → 清 vid + 清 csrf |

抽象:**「sid 在就由 session 擁有 csrf;只有 visitor 在才由 visitor 擁有」**。三個操作只需查 `sid` 是否存在,不需查另一軌道內部狀態。

## 並存狀態的 invariant(可寫測試)

| 不變式 | 驗證方式 |
|--------|----------|
| Login 後 `helpzy.csrf` 值 === `session.csrfToken` | 從 cookie 讀,跟 Redis Session 內 csrfToken 比 |
| Logout 後(vid 存在)`helpzy.csrf` 是 43 字元隨機 base64url 且 ≠ 登入時的值 | 登入記錄 S1 → 登出 → 讀 cookie 比 |
| Logout 後(無 vid)`helpzy.csrf` 已清 | Response Set-Cookie 含 `Max-Age=0` |
| `ensureVisitor` 在 sid active 時不寫 csrf | 模擬 sid 存在的 request,呼叫後 setCookies 應只含 vid |
| `clearVisitorCookies` 在 sid active 時不清 csrf | 模擬 sid 存在,setCookies 應只含 vid clear |

## 前端必須遵守

| 守則 | 理由 |
|------|------|
| 每次 mutating fetch **重讀** `document.cookie` 取 csrf,不在 React state 內快取 | 跨 tab login/logout 會讓 cookie 值換成另一軌道的 token,快取值會落後 → 403 |
| `lib/api.ts` 的 `apiFetch` 內必呼叫 `readCsrfToken()`,不接受 caller 傳入的 csrf | 集中在唯一入口,確保不繞過此規則 |

## 實作影響

- **06-session.md**:`destroySession` 介面變窄(只清 sid 不清 csrf);logout 流程加 swap 邏輯
- **07-csrf.md**:文件化「同名 cookie 為何 verify 路徑要分流」
- **14-visitor.md**:`ensureVisitor` 與 `clearVisitorCookies(req)` 加 sid 檢查
- **04-api-client.md**:守則加「不快取 csrf 值」

## 相關規格

- [foundation/06-session.md](../specs/foundation/06-session.md) — Session csrf 寫入 / 清除
- [foundation/07-csrf.md](../specs/foundation/07-csrf.md) — csrf 驗證 + Token 規格
- [foundation/14-visitor.md](../specs/foundation/14-visitor.md) — Visitor csrf 寫入 / 清除
- [foundation/04-api-client.md](../specs/foundation/04-api-client.md) — 前端讀取慣例
- [bff-auth-spec.md](../specs/bff-auth-spec.md) — Logout 流程
