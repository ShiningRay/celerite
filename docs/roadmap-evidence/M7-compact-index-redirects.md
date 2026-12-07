# M7 紧凑索引重定向上限取证（task-550，2026-12-07）

范围：L107a——紧凑索引 `/versions`、`/info/<name>` 以及所有经 `HttpFetcher` 的请求，命中 301/302/303/307/308 时与 gem 下载同语义：最多 5 跳、相对 `Location` 解析、拒绝 https→http、`Location` 缺失报错、超限报错。唯一 commit：`fix(m7): bound compact index redirects and resolve relative locations (task-550)`。

## 缺陷核对（父提交 5df52c4）

- `src/celerite/compact_index/cache.cr:93-139` 的 3xx 分支是 `@uri = URI.parse(loc); return call(remote_path, headers)`：
  - 每请求无计数、无上限，链式 3xx 可无限跟随；
  - 相对 `Location` 直接 `URI.parse` 得到无 host 的 URI，下一跳在 `src/celerite/http_transport.cr:23` 抛 `missing host in /mirror/versions (ArgumentError)`；
  - 重放原 `remote_path` 而非重定向目标路径（参考与 gem 下载都用目标 `request_target`）。
- 任务书前提「gem 下载侧已正确（max_redirects=5、相对 Location）」**部分成立**：`src/celerite/downloader.cr` 有上限（默认 5）与相对解析，但**没有 https→http 降级拒绝**（参考 `lib/bundler/fetcher/downloader.rb:48-51` 会拒绝）。本次在共享实现补齐，gem 下载路径同步获得该拒绝。

## 参考锚点（`.upstream-specs/v4.0.24/bundler`）

- `lib/bundler/fetcher.rb:131` `self.redirect_limit = Bundler.settings[:redirect]`（默认 5），`:371` 传入 `Downloader.new`；
- `lib/bundler/fetcher/downloader.rb:29-37` `raise HTTPError, "Too many redirects" if counter >= redirect_limit`；`:44-58` `Gem::URI.parse(response["location"])` 后逐跳递归，并拒绝 https→非 https（`Redirecting to a non-https URI is not allowed`）；
- `lib/bundler/fetcher/compact_index.rb:122-130` `ClientFetcher#call` 走 `fetcher.downloader.fetch(...)`，与 gem 下载共用同一限额与解析。

## 我方坐标（子提交）

- `src/celerite/redirect.cr:14 Celerite::RedirectPolicy`：`:17 redirect_status?`、`:24 :32` 两个 `resolve`、`:41 downgrade?`、`:45 too_many_redirects`、`:49 non_https_redirect`、`:53 missing_location`。错误一律 `DownloadError`（`src/celerite/errors.cr:545`，status 17），复用于两条路径。
- `src/celerite/compact_index/cache.cr:109-128`：`uri`/`path` 改为每次跳转的局部值，`redirects` 每请求计数；`:116` 第 6 个 3xx 抛 `Too many redirects (>5) for <uri>`；`:118` 缺/空 `Location` 抛 `missing a Location header`；`:119` 相对地址按当前 URI resolve；`:120` 拒绝 https→http；`:123` `path = target.request_target`。`:142-145` 重新抛出 `DownloadError`，避免策略错误被重试循环吞掉。非 3xx、鉴权、镜像回退、重试路径未改（403 的来源串由 `@uri` 改为本次请求的 `uri`）。
- `src/celerite/downloader.cr:352-357`：删私有 `resolve_redirect_location`，改用 `RedirectPolicy.resolve`；`:354-356` 新增 https→http 拒绝。`:342-343` 原有的 5 跳上限与文案不变。

## 六场景红/绿

父提交干净导出：`git worktree add --detach .tmp-scratch/t550-red 5df52c4`，把新 spec 两文件覆盖进红树后运行。红树 spec 未跑格式化，行号比子提交当前文件大 1 行左右。

| 场景 | 5df52c4（红） | 子提交（绿） |
| --- | --- | --- |
| 单次 302 绝对 Location 跟随 | 失败：`Expected: ["/versions", "/mirror/versions"] got: ["/versions", "/versions"]`（重放原 path） | 通过 |
| 302 相对 `/mirror/versions` | 错误：`missing host in /mirror/versions (ArgumentError)` | 通过 |
| 5 跳后 200 | 通过（path 重放恰好仍走完序列，不足以自证） | 通过 |
| 第 6 跳 | 失败：`Expected Celerite::DownloadError but nothing was raised` | 通过，断言 `/Too many redirects \(>5\)/` |
| https→http 降级 | 失败：未抛错 | 通过，断言 `/non-https/`，且明文服务器零请求 |
| 3xx 无 Location | 失败：未抛错 | 通过，断言 `/missing a Location header/` |

红（紧凑索引，原文摘录）：

```
11 examples, 4 failures, 1 errors, 0 pending

  1) ... follows a single 302 redirect
     Expected: ["/versions", "/mirror/versions"]
          got: ["/versions", "/versions"]
  2) ... rejects the sixth redirect with the gem downloader's error
       Expected Celerite::DownloadError but nothing was raised
  5) ... resolves a relative Location against the current URI
       missing host in /mirror/versions (ArgumentError)
         from src\celerite\http_transport.cr:23:26 in 'get'
         from src\celerite\compact_index\cache.cr:187:20 in 'perform'
         from spec\compact_index\http_fetcher_spec.cr:183:20 in '->'
```

绿（子提交）：

```
crystal spec spec/compact_index/http_fetcher_spec.cr
11 examples, 0 failures, 0 errors, 0 pending
```

gem 下载侧降级拒绝同样先红后绿：红树 `spec/m7_transport_evidence_spec.cr` 为 `10 examples, 1 failures`（`Expected Celerite::DownloadError but nothing was raised`，例名 `refuses an https -> http redirect downgrade for gem downloads`）；子提交 `10 examples, 0 failures, 0 errors`。

## 回归与门禁（子提交工作树）

- `crystal spec spec/compact_index` → 27 examples, 0 failures, 0 errors, 0 pending
- 网络/鉴权/镜像相关 14 个既有 spec 一批 → 68 examples, 0 failures, 0 errors, 0 pending（`m7_authentication_errors`、`m7_download_settings`、`m7_forbidden`、`m7_forbidden_download`、`m7_network_down`、`m7_proxy`、`m7_gemrc_proxy`、`m7_tls_trust_store`、`m7_certificate_failure`、`m7_client_cert`、`m7_compact_info_space`、`m7_source_index_missing`、`m7_file_url`、`m7_transport_evidence`）
- `crystal tool format --check src spec` → exit 0
- `crystal build src/cli.cr -o .tmp-scratch/t550-celerite.exe` → exit 0（仅 `src/celerite/cli/commands_install.cr:2598` 两条既有 deprecation warning）
- `ruby script/compat-claims-index --check` → `307 claims, index up to date`；状态计数 已实现 261 / 已声明差异 35 / 未实现 3 / 未验证 3 / 已取代 5

## 未验证与边界

- 真实 CDN/镜像站点的多跳 30x 序列未在公网复测；本机假源覆盖 5/6 跳边界。
- 跨域 `Location` 时凭据处理未加限制也未验证：`HttpFetcher#perform` 仍用 `@user || uri.user` 发 Basic 认证，跳到新 host 时可能带原凭据；参考 `Downloader` 也不阻止跨 host。307/308 的方法保持未验证（所有被测端点均为 GET）。
- `BUNDLE_REDIRECT` 自定义值对紧凑索引未接线：上限固定 5（与参考默认一致），见 C-M7-4-011 边界。
- 镜像回退未改：`fetch_from` 不跟随 3xx、只按 >=400 判失败，镜像返回 3xx 时的行为保持原状，不属本次范围。

## task-556 修正

独立核验（dalisi-t552）发现 task-550 的三处重定向解析缺陷，本任务修正：

- **协议相对 `Location: //host/path`**：`src/celerite/redirect.cr:24` 原先 `return ref if ref.host` 直接返回 scheme=nil 的 URI；http 端在 `src/celerite/http_transport.cr` 的 `HTTP::Client.new` 抛 `Missing scheme: //host/path (ArgumentError)`，https 端被误判为 non-https。现仅 `ref.scheme` 非空才按绝对地址返回，其余交给 `base.resolve(ref)`（RFC 3986 §5.2）：协议相对引用继承 base.scheme，`?query`/`#fragment`/相对路径并入 base path。
- **query-only 首跳**：`src/celerite/compact_index/cache.cr` 原以根 `@uri` 为 base，`?q=1` 解析成 `/?q=1`。现每跳以 `request_base(uri, path)`（`uri.resolve(path)`，含当前 path/query）为 base，`?q=1` 保留 `/versions`。
- **downloader 未复用全部语义**：`src/celerite/downloader.cr` 改用 `RedirectPolicy.redirect_status?`、默认上限 `RedirectPolicy::DEFAULT_MAX_REDIRECTS`、`too_many_redirects`/`non_https_redirect`/`missing_location` 同一组错误；缺 `Location` 不再落到 `GemNotFoundError`。错误类型（`DownloadError`，status 17）与既有文案不变。

红（父提交 `5df52c4` 干净 worktree `.tmp-t556-red`，覆盖新 spec 后运行）：

```
crystal spec spec/compact_index/http_fetcher_spec.cr
14 examples, 1 failures, 2 errors, 0 pending
  1) keeps the current path when the first redirect is query-only
     Expected: ["/versions", "/versions?q=1"]
          got: ["/versions", "/?q=1"]
  2) follows a protocol-relative Location on an http source
     Missing scheme: //127.0.0.1:64973/versions (ArgumentError)
  3) inherits the https scheme for a protocol-relative Location
     Redirecting to a non-https URI is not allowed: //127.0.0.1:64976/mirror/versions (Celerite::DownloadError)

crystal spec spec/m7_transport_evidence_spec.cr
11 examples, 1 failures, 0 errors, 0 pending
  1) raises the shared missing-Location error for a 3xx without Location
     Expected Celerite::DownloadError
          got Celerite::GemNotFoundError with message: "Could not fetch gem net-protocol-0.2.2 from http://127.0.0.1:51334/ (HTTP 302)"
```

绿（子提交工作树）：

```
crystal spec spec/compact_index/http_fetcher_spec.cr   # 14 examples, 0 failures, 0 errors
crystal spec spec/m7_transport_evidence_spec.cr        # 11 examples, 0 failures, 0 errors
```

注：任务书把 https 源上的协议相对 `Location` 描述为「按 http 降级拒绝」；但父提交对该输入本已抛 non-https（不构成红），且修法要求协议相对继承 base.scheme，故本 spec 断言「继承 https、不再误判 non-https 并正常跟随」，显式 `http://` 降级拒绝仍由既有用例覆盖。参考 4.0.24 对 scheme=nil 的 `Location` 经 `https?` 判为非 https（`uri.scheme&.casecmp("https")&.zero?` 为 false），此处按任务修法的 RFC 3986 语义执行，属有意差异。

## 未验证

- 真实 CDN/镜像站点的协议相对 30x 序列未在公网复测。
- 跨域协议相对跳转的凭据处理未加限制也未验证：`HttpFetcher#perform` 仍用 `@user || uri.user` 发 Basic 认证。
- 307/308 的方法保持未验证（被测端点均为 GET）。

## task-560 修正

task-557 核验留下两项：gem 下载侧相对 `Location` 误用源根作 base；C-M7-4-010/011 的行号锚点过期。本任务分别修正。

### 缺陷 1：downloader 相对 `Location` 的 base

父树实测（`C:\Temp\t560\parent`，detached `2f49649`）：dalisi-t557 的现象复现，`?q=1` 请求 `/?q=1`，`sibling` 请求 `/sibling`。任务书写父提交 `ad4cf0c`，但 branch 在核验后推进了 task-555（`2f49649`）；`git diff ad4cf0c 2f49649 -- src/celerite/downloader.cr src/celerite/redirect.cr src/celerite/compact_index/cache.cr spec/m7_transport_evidence_spec.cr` 为空，故两种父树对本缺陷等价。

红（父树覆盖新 spec 后运行，原文）：

```
crystal spec spec/m7_transport_evidence_spec.cr
14 examples, 2 failures, 0 errors, 0 pending

  1) M7(4) relative Location base evidence keeps the gem request path when Location is query-only
     Expected: ["/gems/net-protocol-0.2.2.gem", "/gems/net-protocol-0.2.2.gem?q=1"]
          got: ["/gems/net-protocol-0.2.2.gem", "/?q=1"]

  2) M7(4) relative Location base evidence resolves a bare relative Location inside the gem directory
     Expected: ["/gems/net-protocol-0.2.2.gem", "/gems/sibling"]
          got: ["/gems/net-protocol-0.2.2.gem", "/sibling"]
```

第三条（绝对 `Location` 行为不变）在父树同样通过，作对照。

修法（不另起解析）：把 `cache.cr` 的私有 `request_base(uri, path) = uri.resolve(path)` 提为 `src/celerite/redirect.cr:62 Celerite::RedirectPolicy.request_base`，紧凑索引 `src/celerite/compact_index/cache.cr:116` 与 gem 下载 `src/celerite/downloader.cr:356` 共用。下载侧原来 `current = URI.parse(@remote)` 只带源根，改为 `request_base(URI.parse(@remote), remote_path)`，`remote_path` 是本跳实际发送的请求目标（首跳 `/gems/<full>.gem`，跳转后来自 `target.request_target`，含 query）；再交给同一 `RedirectPolicy.resolve`（`:357`）与 `downgrade?`（`:358-360`）。递归时 `@remote` 已更新为目标绝对 URI，后续跳的 base 仍对应当前请求。

绿（`C:\Temp\t560\child`，同父树 + 本次源码与 spec）：

```
crystal spec spec/m7_transport_evidence_spec.cr
14 examples, 0 failures, 0 errors, 0 pending
```

新增 3 例在 `spec/m7_transport_evidence_spec.cr` 的 `M7(4) relative Location base evidence`：query-only 保留 `/gems/<file>`、裸相对落在 `/gems/sibling`、绝对 `Location` 原样跟随。

### 缺陷 2：claims 行号锚点订正

以子副本 `git grep -n` 实测为准，`docs/compat-claims/M7-4-network-options.md` 共订正 12 处锚点引用：

- C-M7-4-010：`src/celerite/redirect.cr` `:24/:32/:40/:49` → `:26/:34/:43/:51`（`request_base` 新增于 `:62` 一并列出）；`src/celerite/downloader.cr` `:352` → `:357`、`:354-356` → `:358-360`，并补 `:356` 为 base 行。
- C-M7-4-011：`src/celerite/compact_index/cache.cr` 循环范围 `115-127` → `119-130`；点锚 `:116` → `:120`（满 5 跳）、`:118` → `:122`（缺 `Location`）、`:119` → `:123`（resolve）、`:120` → `:124`（降级）、`:122-123` → `:125-128`（`request_target`），并补 `:116` 为 base 行。

边界补一条：https 源上的协议相对 `Location` 按 RFC 3986 继承 https scheme 并跟随；参考 4.0.24 的 `Gem::URI.parse` 会拒绝这种无 scheme 引用（有意差异）；显式 `http://` 降级仍拒绝。

### task-557 的其他披露

- 上一轮新增用例实为 +4（紧凑索引 11 → 14 共 +3，gem 侧 10 → 11 共 +1），不是任务书所称 +5。
- https 源上的协议相对 `Location` 与参考 4.0.24 存在有意差异：参考在解析阶段拒绝无 scheme 引用，我方按 RFC 3986 继承 base.scheme 后跟随；显式 `http://` 降级拒绝不受影响。
- 真实 CDN/镜像站点、跨域 `Location` 凭据处理、307/308 方法保持仍未验证，理由同前两节。
