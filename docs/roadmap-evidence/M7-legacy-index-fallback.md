# L107b S3 · legacy 全量索引回退（`--full-index` / 403 回退）证据（task-602）

- 仓库：`C:\Users\ShiningRay\projects\ShiningRay\celerite`，基线 `main` HEAD `e5debcd`
- 裁定来源：hanlin-t586（L107 三子句拆分：DSL 语义 / mirror-proxy-SSL-鉴权 / legacy 回退；新增 claims）、dalisi-t599/t601 的 PASS-WITH-CAVEATS
- 结论：legacy 全量索引的**解析、`--full-index` 直读、紧凑索引 403 回退**已实现并有可复跑判据（本文件第 3–5 节）；本笔**不勾选 `docs/roadmap.md:107` 整行**，边界见第 7 节
- 写入范围：`fixtures/differential/**`、`docs/compat-claims/**`（含 README 重生）、`docs/roadmap-evidence/**`；未改 `src/**`、`assets/**`、`spec/**`、`docs/roadmap.md`、`.github/**`

## 1. 文件清单

| 文件 | 变更 | 说明 |
| --- | --- | --- |
| `fixtures/differential/install-local-full-index/Gemfile` | 新增 | `source "file:///@LEGACY_INDEX_DIR@"` + `gem "json_pure"` |
| `fixtures/differential/install-local-full-index/command` | 新增 | 两行：`install --full-index`、`install --local --full-index` |
| `fixtures/differential/lock-full-index/Gemfile` | 新增 | 同上 |
| `fixtures/differential/lock-full-index/command` | 新增 | `lock --full-index` |
| `docs/compat-claims/M7-4-network-options.md` | 修改 | 新增 `C-M7-4-032`（已实现）；`C-M7-4-020`/`C-M7-4-021` 缺口记录改「已取代」并指向 032；`C-M7-4-030` 的旧「legacy 解析未实现」边界改为指向 032 |
| `docs/compat-claims/README.md` | 重生 | `ruby script/compat-claims-index`：311 条 |
| `docs/roadmap-evidence/M7-legacy-index-fallback.md` | 新增 | 本文件 |

没有改 `script/differential`：场景即 `fixtures/differential/<name>/` 目录，harness 自动发现，无需登记表。

## 2. 差分场景与两侧结果原文

运行方式（PowerShell 5.1/7，`C:\msys64\usr\bin` 在 PATH）：

```sh
bash script/differential install-local-full-index lock-full-index
```

harness 原文输出：

```
PASS install-local-full-index (exit=0)
PASS lock-full-index (exit=0)

differential (4.0.24): 2 passed, 0 failed, 0 skipped (documented deferrals)
```

两场景的 stdout/stderr 逐字比较（harness 归一化 N1–N11，含把两侧各自的 sandbox 绝对路径替换为占位）。项目树 `diff -r --brief` 比较只锚定路径集合，`Files … differ` 行被既有过滤剔除，**不断言内容**；`Gemfile.lock` 的字节相等由 task-607 新增的 `file-same-bytes` 通道断言（四个场景各一个标记文件，见 §10）——task-602 时并无此断言，原文「两侧 Gemfile.lock 逐字节相等」属过度表述，已订正。

### 2.1 `install-local-full-index`

参考侧（Bundler 4.0.24 检出库，`ruby <bundler>/exe/bundle`）第 1 行命令 stdout：

```
Fetching source index from file:///C:/Users/ShiningRay/projects/ShiningRay/celerite/fixtures/gem-index-legacy/
Resolving dependencies...
Fetching json_pure 2.8.1
Installing json_pure 2.8.1
Bundle complete! 1 Gemfile dependency, 1 gem now installed.
Bundled gems are installed into `<sandbox>/bundle`
```

celerite 侧 stdout 逐字相同（仅 sandbox 路径不同，harness 已归一化）。第 2 行 `install --local --full-index` 两侧 stdout：

```
Bundle complete! 1 Gemfile dependency, 1 gem now installed.
Bundled gems are installed into `<sandbox>/bundle`
```

两侧 exit 均为 0；`Gemfile.lock` 400 字节，sha256 `CC0DC2CCE3A26D202E396AE13E01449E11E7510E70819848271A05339B90F9B9`（两侧相同）。锁全文：

```
GEM
  remote: file:///C:/Users/ShiningRay/projects/ShiningRay/celerite/fixtures/gem-index-legacy/
  specs:
    json_pure (2.8.1)

PLATFORMS
  x64-mingw-ucrt

DEPENDENCIES
  json_pure

CHECKSUMS
  bundler (4.0.24) sha256=16ca64e20816a0cf151a948fb141d788602996d2b4d73577b74388fe84fa98bc
  json_pure (2.8.1) sha256=6a877929ba9d4fa0808ccc38656d1b15d138b2aa0aa32037ee05abea13427ace

BUNDLED WITH
  4.0.24
```

场景命令为何是两行：派单指定的 `install --local --full-index` 在空 gem home、无锁时参考侧直接 exit 7（`Could not find gem 'json_pure' in locally installed gems.`），不产锁文件，属空跑；首行 `install --full-index` 提供锁与已装 gem 后，第二行才真正覆盖 `--local` 语义。该偏离已写入 `C-M7-4-032` 边界。

### 2.2 `lock-full-index`

参考侧 stdout：

```
Writing lockfile to <sandbox>/project/Gemfile.lock
Fetching source index from file:///C:/Users/ShiningRay/projects/ShiningRay/celerite/fixtures/gem-index-legacy/
Resolving dependencies...
```

celerite 侧逐字相同（仅 sandbox 路径不同）。两侧 exit 0；锁 328 字节，sha256 `4206360F1270FA7E80E0B7E01735BBCAAB891B4883580300E4DC1E24ECB15C15`（两侧相同），`json_pure (2.8.1)` 行无 CHECKSUMS sha256（与参考一致，见参考 `lib/bundler/...` 对 file 源不记 checksum 的行为）。

原始捕获物在仓库内 `.d/t602-evidence/`（被 `.gitignore` 覆盖，未入库）：`ref-install-step1.out`、`cel-install-step1.out`、`ref-lock-step1.out`、`cel-lock-step1.out` 等。

## 3. `--full-index` / 403 回退的实现锚点

- `--full-index` 接线：`src/celerite/cli/commands.cr:3171`（lock）、`src/celerite/cli/commands_install.cr:485`（install）、`src/celerite/cli/commands_surface.cr:170`（其余安装族）→ `resolution.full_index`
- 选择 legacy 源：`src/celerite/resolution.cr:1314-1322 legacy_index?`（`--full-index` 无条件真；`file:` 源仅当无 `info/` 且有非空 `specs.4.8.gz`）；`:1209-1214 index_specs_from_remote` 命中即走 `legacy_index_specs`
- 403 回退：`src/celerite/resolution.cr:1247-1270` 只捕 `AuthenticationForbiddenError`（403），记 `@compact_forbidden_remotes`、`--verbose` 打 `could not fetch from the compact index, trying the full index`、回退 legacy；双源失败抛 `LegacyIndexFallbackError`（`src/celerite/errors.cr:349-360`，status 17）
- legacy 解析：`src/celerite/legacy_index_source.cr:25-55` 读 `specs.4.8.gz`/`prerelease_specs.4.8.gz`，经 `src/celerite/bridge/client.cr:1353 read_legacy_gemspec` 反序列化 `quick/Marshal.4.8/*.gemspec.rz`

## 4. 403 回退的四种情形（复述自 spec，**不是差分**）

来源：`spec/m7_legacy_fallback_spec.cr`（loopback `HTTP::Server` + `CELERITE_BRIDGE_SERVER`，实跑 6 examples, 0 failures, 0 errors, 0 pending）：

| # | 情形 | 断言 |
| --- | --- | --- |
| 1 | 紧凑索引 `/versions`、`/info/*` 全 403，legacy 资产 200 | `lock --verbose` exit 0；stdout 含 `could not fetch from the compact index, trying the full index` 与 `Fetching source index from http://127.0.0.1:<port>/`；锁含 `json_pure (2.8.1)`、`legacy_demo (1.0.0)`；请求序列含 `/versions`、`/specs.4.8.gz`、`/quick/Marshal.4.8/legacy_demo-1.0.0.gemspec.rz`，且没有任何 `/info/*` 成功 |
| 2 | 紧凑索引 401 | `lock` exit 17，stderr 含 `Authentication is required for 127.0.0.1.`；后续请求**不含** `/specs.4.8.gz` 或 `/quick/*`（不回退） |
| 3 | 紧凑索引 403，legacy 资产 404 | exit 17，stderr 同时含 `compact index returned 403 for http://127.0.0.1:<port>/;` 与 `legacy index unavailable: Could not fetch spec from http://127.0.0.1:<port>/: specs.4.8.gz was not found` |
| 4 | `lock --full-index`，紧凑索引 403 | exit 0；stdout 含 legacy 抓取行；请求**只**有 `/specs.4.8.gz`，无 `/versions`、无 `/info/*`（`--full-index` 根本不问紧凑索引） |
| 5 | 紧凑 `/info` 载荷损坏（非 HTTP 错） | exit 20，stderr 含 `bad compact index data for legacy_demo`、`Malformed version number string`；不回退 |
| 6 | 紧凑索引 403 且 legacy 也 403 | exit 17，stderr 同时含两源归因（`compact index returned 403 …;` / `legacy index unavailable: Access token could not be authenticated …`） |

403 无法用 `file://` 复现：`file:` 源在参考侧直接选 legacy fetcher，没有「紧凑索引 403」这一跳，故不伪造差分；上述 6 例是 spec/loopback 证据。

## 5. spec 与 claims 数字

| 判据 | 结果 |
| --- | --- |
| `crystal spec spec/m7_legacy_fallback_spec.cr` | 6 examples, 0 failures, 0 errors, 0 pending，exit 0 |
| `crystal spec spec/legacy_index_spec.cr` | 14 examples, 0 failures, 0 errors, 0 pending，exit 0 |
| `crystal spec spec/legacy_index_source_spec.cr` | 11 examples, 0 failures, 0 errors, 0 pending，exit 0 |
| `bash script/differential install-local-full-index lock-full-index` | 2 passed, 0 failed, 0 skipped，exit 0 |
| `ruby script/compat-claims-index --check` | `compat-claims: 311 claims, index up to date`，exit 0（基线 310 → 311） |

claims 变更：新增 `C-M7-4-032`（状态「已实现」）；`C-M7-4-020`/`C-M7-4-021`（原「未实现」/「未验证」）改「已取代」并指向 `C-M7-4-032`，保留 task-595/598/600 取代指针。未使用派单写的 `C-M7-4-022`：该编号已被 `path.system` 条目占用（`docs/compat-claims/M7-4-network-options.md:215`），按「编号连续、不复用」规则顺延到 032。

## 6. 门禁

| 检查 | 结果 |
| --- | --- |
| `crystal tool format --check src spec` | 见交付回报 |
| `shards build`（PATH `C:\msys64\ucrt64\bin;C:\msys64\usr\bin` 在前） | 见交付回报 |
| `ruby script/compat-claims-index --check` | 312 claims, index up to date，exit 0 |
| `git diff --check` | 见交付回报 |
| `git status` | 只含本任务文件（另有仓库历次遗留未跟踪 `.tmp-*`/`.d` 等，非本任务产生，未纳入提交） |

## 7. 未验证与边界

未验证：

- 真实 `rubygems.org` 的紧凑索引 403（无受控 403 源；只用 loopback 模拟）；
- Bundler 2.7.2 profile 的 legacy 回退与 `--full-index`（参考库只有 4.0.24 检出）；
- POSIX 平台（本机 Windows/msys；`file:` 路径与 `PLATFORMS x64-mingw-ucrt` 均为本机形态）；
- HTTP(S) 代理下的 legacy 索引读取与 403 回退（代理路由本身有 `spec/m7_proxy_spec.cr` 证据，未与 legacy 回退组合）；
- 真实 CDN/重定向链上的 403 回退；
- `install-local-full-index` 只覆盖「先 `--full-index` 再 `--local --full-index`」的两行形态；单独 `install --local --full-index`（空 gem home）两侧同为 exit 7，未作为判据。

L107 边界（`docs/roadmap.md:107`）：整行**未勾选**。该行同时含 A 子句（Gemfile 任意 Ruby DSL 语义）与 B 子句（source 的 mirror/proxy/SSL/鉴权行为），本笔只交付 legacy 回退与 `--full-index` 的夹具、claims 与证据；A/B 子句的勾选由首辅另行裁定，不得据本文件推断整行通过。

## 8. 复跑

```sh
export PATH="/c/msys64/ucrt64/bin:/c/msys64/usr/bin:$PATH"
bash script/differential install-local-full-index lock-full-index install-legacy-only lock-legacy-only
crystal spec spec/m7_legacy_fallback_spec.cr spec/legacy_index_spec.cr spec/legacy_index_source_spec.cr
ruby script/compat-claims-index --check
```

## 9. task 索引（587/592/595/598/600，task-605 补）

task-602 在本文件只引用 task-595/598/600；task-587/592 此前于 `docs/` 零命中（`grep -R "task-587|task-592" docs` 无结果），由本表补齐。提交 sha 取自 `git log --oneline --all`。

| task | 提交 | 交付（一句话） | 证据节位置 |
| --- | --- | --- | --- |
| task-587 | `a92103e` | `src/celerite/legacy_index.cr` 用 Crystal 原生解析 Marshal 4.8 的 `specs.4.8.gz`（`Entry`/`parse_gz`），不 shell out Ruby | §3；§5（`spec/legacy_index_spec.cr` 14/0） |
| task-592 | `4e518f6` | `each_gz`/`each` 流式元组读取与 `MAX_DECOMPRESSED_BYTES`/`MAX_ENTRIES`/`MAX_DEPTH`/`MAX_OBJECTS` 上限（`src/celerite/legacy_index.cr:22-43`） | §3；§5 |
| task-595 | `9dd3bb7` | `src/celerite/legacy_index_source.cr` 读 `specs.4.8.gz`/`prerelease_specs.4.8.gz` 并经 bridge 反序列化 quick gemspec；`--full-index` 与 `file:` 源选 legacy | §2.1、§2.2、§3、§5 |
| task-598 | `6fe90b6` | quick-spec 加载硬化与 promotion/错误码对齐；`--full-index` 三处 CLI 接线（`commands.cr:3171`、`commands_install.cr:485`、`commands_surface.cr:170`） | §3；§4 情形 5；§5 |
| task-600 | `e5debcd` | 紧凑索引 403 回退 legacy：`LegacyIndexFallbackError`（status 17）、per-remote 记忆化、401 与损坏载荷不回退 | §4（六例）；§5 |

时点说明：§1、§5、§7 中「不勾选 `docs/roadmap.md:107`」「整行未勾选」「020/021 改『已取代』」是 task-602 当时的结论。task-605 已按 hanlin-t603 裁定勾选该行，并把 C-M7-4-020/021 改判为「已实现」，见 `docs/compat-evidence/2026-12-08.md`。

## 10. task-607：锁字节断言与 legacy-only 场景

### 10.1 `file-same-bytes` 通道

`script/differential:620-664` 新增 `file-same-bytes` 标记：每行一个相对 **sandbox 根**的路径（本项目统一写 `project/Gemfile.lock`），两侧都存在时用 `cmp -s` 比较；不等则打印 `file-same-bytes differs ($rel):`、两侧 `sha256=`、`first difference: byte=<n> line=<n>`，任一缺失打印 `file-same-bytes missing ($rel): ref_exists=… cel_exists=…`。sha256 优先 `sha256sum`，缺失时回退 `ruby -rdigest`。四个夹具 `fixtures/differential/{install-local-full-index,lock-full-index,install-legacy-only,lock-legacy-only}/file-same-bytes` 各列一行。

不复用派单所称的 `file-equals`：该名称在 harness 中已是「首行路径、其余行黄金正文」语义（约 50 个夹具在用，C-M7-7-014），改名会波及无关场景；新语义记为 C-M7-7-021。树比较 `diff -r --brief | grep -v '^Files .* differ$'` 的既有过滤语义未改。

### 10.2 反向自检（原文）

临时用 `.d/tamper-celerite.sh` 包装 `bin/celerite`，在运行后向 celerite 侧 `Gemfile.lock` 追加 `# tampered-after-run`：

```
FAIL lock-full-index (lock --full-index)
  file-same-bytes differs (project/Gemfile.lock):
    ref sha256=4206360f1270fa7e80e0b7e01735bbcaab891b4883580300e4dc1e24ecb15c15
    cel sha256=93d964cb7a5548d52fbea58f17a2b81a9a213ab9b28f00a6b30f11a9ac6fa3a1
    first difference: byte=329 (EOF) line=17
```

删除包装后复原：

```
PASS lock-full-index (exit=0)

differential (4.0.24): 1 passed, 0 failed, 0 skipped (documented deferrals)
```

### 10.3 四场景门禁（原文）

```
PASS install-local-full-index (exit=0)
PASS lock-full-index (exit=0)
PASS install-legacy-only (exit=0)
PASS lock-legacy-only (exit=0)

differential (4.0.24): 4 passed, 0 failed, 0 skipped (documented deferrals)
```

### 10.4 `gem-index-legacy-only` 与无旗标实测

`fixtures/gem-index-legacy-only/` 从 `fixtures/gem-index-legacy/` 复制 `specs.4.8.gz`、`quick/` 与 `gems/json_pure-2.8.1.gem`（install 需要包），**不含 `info/`、不含 `versions`**。`install-legacy-only`/`lock-legacy-only` 的 Gemfile 用 `source "file:///@LEGACY_ONLY_INDEX_DIR@"`，命令仍为 `install --full-index`/`lock --full-index`。

临时夹具（command 仅 `install`，不带旗标）实测两侧 **PASS 且 stdout 逐字相同**：

```
Fetching source index from file:///…/fixtures/gem-index-legacy-only/
Resolving dependencies...
Fetching json_pure 2.8.1
Installing json_pure 2.8.1
Bundle complete! 1 Gemfile dependency, 1 gem now installed.
Bundled gems are installed into `SANDBOX/bundle`
```

结论：`file://` 源上参考对所有源无条件选 legacy，celerite 的 `legacy_index?` 对「无 `info/` 且有 `specs.4.8.gz`」也自动选 legacy，故**不带旗标同样成功**。派单前提「celerite 不带 `--full-index` 在 legacy-only file 源上失败」被实测推翻；`file://` 场景不能提供旗标区分力，新场景的价值是把「legacy-only 索引可读且锁字节相等」固定为回归锚点。

### 10.5 旗标区分力的实测证据

HTTP legacy-only 源（harness `http-index`，目录同上，Gemfile `http://127.0.0.1:8765/`）的 celerite-only 探针：不带旗标 exit 17，stderr `Could not find gem 'json_pure (= 2.8.1)' in rubygems repository http://127.0.0.1:8765/ or installed locally.`；带 `--full-index` exit 0。参考侧无旗标即回退（stdout 直接 `Fetching source index from http://127.0.0.1:8765/` + `Resolving dependencies...`），故同一命令无法写成参考差分。区分力的 unit 证据为 `spec/m7_legacy_fallback_spec.cr:181`「never asks the compact index under --full-index」（断言含 `/specs.4.8.gz`、不含 `/versions`、无 `/info/`）。

### 10.6 文档订正

- 本文件 §1 原文「两侧 `Gemfile.lock` 逐字节相等」改为「树比较只锚定路径；字节相等由 `file-same-bytes` 断言」。
- `C-M7-4-032` 判据补 `install-legacy-only`/`lock-legacy-only`，边界写明四场景的字节断言、`file://` 不具区分力、区分力证据与 403 仍为 loopback spec 证据、非参考差分。
- `C-M7-4-020`/`021` 末尾加「历史记录」blockquote，恢复 `e5debcd` 的原始详细正文（状态分别为未实现/未验证），当前状态仍为 task-605 改判的「已实现」，避免「标题保留、原文丢失」。
- `C-M7-7-021` 记录 `file-same-bytes` 通道；claims 总数 311 → 312。
