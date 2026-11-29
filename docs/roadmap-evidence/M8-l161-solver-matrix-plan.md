# M8 L161 S3c/S4：真实 Rails `solve_batch` 最小证据矩阵

- 状态：执行计划；本文件不声称任何 Rails、Crystal、harness、differential 或 workflow 已运行。
- 基线：`3588a2416b79958f1991b6fced405db923c7e27b`（`3588a24`）。
- 目标：用 Bundler 4.0.24 与 2.7.2 两个 profile，证明真实 Rails 8.0.2 的冷解析和更新是否进入 `solve_batch`，并把结果接入 L166 artifact。
- 边界：`hot=check`、`noop=install`、显式 `unlock`、旧 binary 和禁用注入只能作负对照；它们不是 solve 正例。本计划不修改 roadmap、产品或 compat claims。

## 1. 当前缺口与判定规则

现有 `script/bench_m8.rb` 的 `cold` 仍复制参考锁，`hot` 执行 `check`，`noop` 执行 `install`，且固定 Bundler 4.0.24。它没有 fresh/stale-update/unlock 场景，也没有按 op 区分 `solve_batch`。因此 L166 的 12 个通用单元不能替代 L161 的 solver 正例。

本矩阵采用以下判定：

1. **4.0.24 正例**：一次 `evaluate_batch` 后恰好一次成功的 `solve_batch`；`solve=1`、`eval=1`、`procs=1`，无 fallback，且 lock/exit 与同 profile Bundler 逐项一致。
2. **2.7.2 反例**：`solve=0`，兼容结果与同 profile Bundler 一致；记录 `eval/procs/rpc`，但不要求旧路径的 RPC 形态与 4.0.24 相同。
3. **反假绿**：同一正例场景换旧 binary 或注入 `try_solve_batch = nil` 后，即使 lock parity 全绿，也必须因 `solve=0` 被判失败。
4. **容量和故障**：超限、timeout、断网、bridge crash、并发和半写入必须独立记录；预期失败不能用现有只接受 exit 0 的 `bench_m8_validator.rb` 冒充通过。

## 2. 已核实的实现边界

| 依据 | 对矩阵的影响 |
| --- | --- |
| `script/bench_m8.rb:598-607,714-745` | cold/noop/install 都复制同一参考锁；hot 执行 check；没有 solver scenario。 |
| `script/bench_m8.rb:610-685,793-800` | 现有 RPC 只有 aggregate `procs/rpc/req_bytes/resp_bytes`，不能区分 op，也没有成功 solve 计数。 |
| `src/celerite/bridge/client.cr:1048-1073` | `evaluate_batch` 缓存命中不发 RPC，未命中才增加 evaluation；每个 scratch 必须隔离 cache。 |
| `src/celerite/bridge/client.cr:1078-1093` | `solve_batch` 才发送 `op=solve_batch`；`CELERITE_SOLVE_BATCH_DIAG` 只输出 failure/error，不能证明成功。 |
| `src/celerite/bridge/client.cr:1332-1368` | request cap 计入 JSON line 加换行；response cap 按 `gets` 返回的一行字节数。容量报告须同时记录 JSON payload、envelope line 和换行字节。 |
| `src/celerite/bridge/solve_batch.cr:15-23` | `32 MiB` request、`8 MiB` response、`100000` candidates、`4096` sources、`10000` names、`60000 ms` timeout，profile 固定 `4.0.24`。 |
| `src/celerite/bridge/solve_batch.cr:449,598-609,643-678` | source/name/candidate/byte/timeout 上限均为硬边界；精确上限与上限加一必须分开验证。 |
| `src/celerite/bridge/solve_batch.cr:486-506` | 仅 deterministic、纯 Rubygems、`pure_data`、非 frozen/autoheal/local/prefer-local 等条件可进入 batch。 |
| `src/celerite/resolution.cr:1216-1386` | 协议、超限、timeout、UnknownOp 等可回落；`@unlock=true` 或非空 unlock 数组在构造请求前即不合格。 |
| `src/celerite/resolution.cr:1840,1885+` | `resolve!` 在 compatible locked reuse 之前尝试 batch；`reuse=false` 才可能进入。 |
| `src/celerite/resolution.cr:2085-2107` | stale lock 会使 `reuse_locked?` 为 false；这是可用的“更新正例”，不等同于显式 `lock --update`。 |
| `docs/roadmap-evidence/M8-l161-closure-audit.md:72-94` | 要求 Rails 4.0.24 solve>0、2.7.2 solve=0、旧 binary 反假绿、容量与故障停止条件。 |
| `docs/roadmap-evidence/M8-l161-closure-audit.md:100-123` | S4 保留 12 单元 L166 矩阵，并额外要求 solver-specific fresh/unlock/update 正例与同一证据包。 |

**必须裁清的歧义**：closure audit 第 107 行把 fresh/unlock/update 并列为正例，但当前 `build_solve_batch_request` 明确拒绝 unlock。若验收坚持“显式 `lock --update` 必须 solve>0”，当前实现直接判产品缺口并停止，不得改写统计口径。本计划的“更新正例”使用 stale-lock install；显式 unlock 保留为负对照。

## 3. 观测协议：不能用 aggregate RPC 代替 solve

后续 harness 必须增加一个**测试侧 bridge probe**，作为 `CELERITE_BRIDGE_SERVER` 的透明包装，转发真实 bridge 协议并在 scratch 外写 JSONL：

```text
{"id":1,"op":"evaluate_batch","request_bytes":...,"response_bytes":...}
{"id":2,"op":"solve_batch","request_bytes":...,"response_bytes":...,"schema":"celerite.solve_batch/3","ok":true}
```

probe 只记录 op/category/bytes/schema/source_id/digest/耗时等已批准的安全字段，不记录 Gemfile 内容、URI credential 或完整 candidate。产品固定 stdout/stderr 不变；成功 solve 计数来自 probe，不来自当前 `CELERITE_SOLVE_BATCH_DIAG`。

每个 Celerite 样本至少记录：

- `solve_count`、`evaluate_count`、`op_sequence`、`procs`、`rpc_count`、`req_bytes`、`resp_bytes`；
- `candidate_count`、`name_count`、`source_count`、`candidate_bytes`、`request_json_bytes`、`request_line_bytes`、`response_line_bytes`；
- `candidate_digest`、`locked_digest`、`relaxations`、`fallback_reason`、`materialize_ms`、`solve_ms`；
- exit/timeout/signal、wall、root/tree CPU/RSS/IO、collector_complete；
- 命令前后 `Gemfile`/`Gemfile.lock` 的 SHA256 与字节数。

正例接受条件：`op_sequence` 中 `evaluate_batch` 恰好一次且位于 `solve_batch` 前，`solve_count=1`，`fallback_reason` 为空，成功后没有第二次求值。`rpc_count` 只要求与 probe 的请求数一致，不用一个虚构的固定值替代实际 RPC。

## 4. 固定 fixture 与双 profile

后续新增 fixture：`fixtures/differential/rails-8.0.2-64-solve-batch/`。本计划只描述其契约，不在本轮创建或运行它。

### 4.1 主 Gemfile

```ruby
source "https://rubygems.org"

gem "rails", "8.0.2"
```

冻结一个真实 Rubygems compact-index 快照，并在 fixture manifest 记录 `versions`、`specs.4.8.gz`、`latest_specs.4.8.gz`、`prerelease_specs.4.8.gz` 的 SHA256。双侧通过 `BUNDLE_MIRROR__HTTPS://RUBYGEMS.ORG=file://...` 使用同一快照，避免实时索引漂移；快照内容仍是真实 Rails 8.0.2 依赖闭包。

fixture 验收：

- 4.0.24 与 2.7.2 各自生成参考锁，`BUNDLED WITH` 必须分别是对应版本；
- 每个 profile 的锁含 `rails (8.0.2)`，锁内 spec 数固定为 64；
- 记录 64 个选中 gem 的 gemspec manifest，不用 task-277 的七夹具或空 Gemfile 替代；
- 两个 profile 的 `Gemfile` 完全相同，但锁、oracle spec 和运行环境不得跨 profile 复用。

### 4.2 stale-lock 更新 Gemfile

```ruby
source "https://rubygems.org"

gem "rails", "8.0.2"
gem "rack", ">= 3.0"
```

初始锁由上面的单行 Rails Gemfile 生成，因此新增的顶层 `rack` requirement 使 lock stale；选中版本仍必须保持 Rails 8.0.2 和同一 64-gem 闭包。参考侧从完全相同的 stale lock + stale Gemfile 开始，保证 parity 比较的是同一更新问题。

### 4.3 隔离与 profile 环境

每个 case 使用独立 `HOME`、`BUNDLE_PATH`、`BUNDLE_APP_CONFIG`、`GEM_HOME`、`GEM_PATH`、`TMP`、evaluation cache 和 bundle path。`RUBYOPT` 清空，YJIT 按 case 固定并 fail-closed。设置：

```bash
CELERITE_BRIDGE_STATS=1
CELERITE_PROFILE_BUNDLER_VERSION=4.0.24   # 2.7.2 case 改为 2.7.2
CELERITE_BRIDGE_SERVER=<bridge-probe>
CELERITE_REFERENCE_BUNDLER_LIB=<profile-bundler-lib>
M8_SOLVER_TRACE=<scratch>/bridge-ops.jsonl
```

其中 `<bridge-probe>` 是后续测试工具，不是当前仓库已有接口。

## 5. 功能矩阵

| Case | profile | 初始锁/安装树 | Gemfile | 被测命令 | solve 预期 | 必验 parity |
| --- | --- | --- | --- | --- | --- | --- |
| `P-COLD-LOCK` | 4.0.24 | 无锁、空 bundle | canonical | `lock --print` | `solve=1,eval=1,procs=1` | exit + lock 逐字 |
| `P-COLD-INSTALL` | 4.0.24 | 无锁、空 bundle | canonical | `install` | `solve=1,eval=1,procs=1` | exit + lock + raw/normalized gemspec |
| `P-STALE-UPDATE` | 4.0.24 | canonical 锁且已安装 | stale（增加 rack） | `install` | `solve=1,eval=1,procs=1` | exit + 更新后 lock + gemspec；仍 64 gem |
| `B-COLD-LOCK` | 2.7.2 | 无锁、空 bundle | canonical | `lock --print` | `solve=0` | exit + lock 逐字 |
| `B-COLD-INSTALL` | 2.7.2 | 无锁、空 bundle | canonical | `install` | `solve=0` | exit + lock + gemspec |
| `B-STALE-UPDATE` | 2.7.2 | 2.7.2 canonical 锁且已安装 | stale | `install` | `solve=0` | exit + lock + gemspec；仍 64 gem |
| `N-NOOP` | 4.0.24 | canonical 锁且已安装 | canonical | `install` | `solve=0` | 锁不变、无安装变化 |
| `N-HOT` | 4.0.24 | canonical 锁且已安装 | canonical | `check` | `solve=0` | exit/输出 parity；不得计入 solve 正例 |
| `N-UNLOCK` | 4.0.24 | canonical 锁 | canonical | `lock --update --print` | 当前实现 `solve=0` | lock/exit parity；若要求 >0 则停止报产品缺口 |
| `N-OLD-BIN` | 4.0.24 | 无锁、空 bundle | canonical | `lock --print` | `solve=0` | lock 可相同，但正例 gate 必须失败 |
| `N-INJECT` | 4.0.24 | 无锁、空 bundle | canonical | `lock --print` | `solve=0` | 测试构建强制 `try_solve_batch = nil`；gate 必须失败 |

`N-OLD-BIN` 使用已核实的 pre-solve 提交 `31c90c374f48c5a3e7d494e9cc9ce3b8695b1b8a`（solve_batch Crystal 引入提交 `6ef6b26b57e345fd8c68961b8bf2acd19d0ab4fe` 的父提交）构建，并记录 binary SHA。旧 binary 与当前 binary 使用同一 fixture、同一 probe、同一环境和同一 acceptance predicate。

### 5.1 精确命令形态

以下 `$WORK` 对每个 case 新建；参考侧和 Celerite 侧使用不同 `$WORK`，但复制完全相同的初始文件。示例命令中的 probe/trace 环境由后续 harness 提供。

```bash
# P-COLD-LOCK / B-COLD-LOCK
mkdir -p "$WORK"
cp "$FIXTURE/Gemfile" "$WORK/Gemfile"

(
  cd "$WORK"
  env HOME="$HOME_SIDE" BUNDLE_PATH="$BUNDLE_SIDE" \
    BUNDLE_APP_CONFIG="$APP_CONFIG_SIDE" TMP="$TMP_SIDE" RUBYOPT= \
    'BUNDLE_MIRROR__HTTPS://RUBYGEMS.ORG=file://'"$INDEX" \
    bundle _"$PROFILE"_ lock --print > "$RAW/reference.lock" 2> "$RAW/reference.stderr"

  env HOME="$HOME_SIDE" BUNDLE_PATH="$BUNDLE_SIDE" \
    BUNDLE_APP_CONFIG="$APP_CONFIG_SIDE" TMP="$TMP_SIDE" RUBYOPT= \
    'BUNDLE_MIRROR__HTTPS://RUBYGEMS.ORG=file://'"$INDEX" \
    CELERITE_BRIDGE_STATS=1 CELERITE_PROFILE_BUNDLER_VERSION="$PROFILE" \
    CELERITE_BRIDGE_SERVER="$PROBE" CELERITE_REFERENCE_BUNDLER_LIB="$BUNDLER_LIB" \
    M8_SOLVER_TRACE="$RAW/bridge-ops.jsonl" \
    "$CELERITE_BIN" lock --print > "$RAW/celerite.lock" 2> "$RAW/celerite.stderr"
)
```

`P-COLD-INSTALL`/`B-COLD-INSTALL` 将 Celerite 命令改为 `"$CELERITE_BIN" install`，参考命令改为 `bundle _"$PROFILE"_ install`，结束后复制 `Gemfile.lock` 并收集两侧 `specifications/*.gemspec`。

`P-STALE-UPDATE`/`B-STALE-UPDATE` 先执行 canonical install，再把 `Gemfile` 替换为 stale 版本，保留 canonical `Gemfile.lock` 与已安装 gems，最后执行 `install`。必须证明运行前 `reuse_locked?` 的输入已变化，不得仅凭命令名称为 `install` 就期待 solve。

`N-UNLOCK` 使用 `lock --update --print`；`N-HOT` 使用 `check`；`N-NOOP` 使用已安装的 canonical `install`。三者均要求 `solve=0`，不得混入正例集合。

### 5.2 lock/gemspec acceptance

每个 profile 内逐 case 执行：

```bash
cmp -s "$RAW/reference.lock" "$RAW/celerite.lock"
sha256sum "$RAW/reference.lock" "$RAW/celerite.lock"
# install cases:
cmp -s "$RAW/reference.gemspecs.tsv" "$RAW/celerite.gemspecs.tsv"
```

gemspec 收集复用 `script/bench_m8.rb:756-790` 的字段：`relative_path`、`basename`、`sha256`、`bytes`、`normalized_excluded`。oracle spec 按 profile 设置；raw manifest 全量保留，normalized manifest 只排除该 profile 的 Bundler oracle spec。安装 case 必须同时满足 normalized count=64 与 normalized SHA 相同；仅 count 相同不算通过。

`lock --print` case 不采集 gemspec，不把 N/A 写成 0。stdout/stderr 使用 `script/differential:558-628` 的归一化规则；probe sidecar 不进入产品输出，不参与文本 parity。

## 6. 容量、timeout 与破坏性故障矩阵

容量协议用例使用受控 fake bridge，**不计入真实 Rails 正例**；每个上限都跑“精确值”和“值加一”。请求报告同时记录 canonical payload bytes、完整 envelope line bytes 和换行；响应报告完整 line bytes。

| Case | 注入/输入 | 预期与清理 gate |
| --- | --- | --- |
| `CAP-CANDIDATES-OK/OVER` | candidate_count=`100000` / `100001` | OK 可解析；OVER 在发送 solve 前有界拒绝，后续合法请求恢复。 |
| `CAP-SOURCES-OK/OVER` | source_count=`4096` / `4097` | OK 可解析；OVER 拒绝，无半初始化 source 残留。 |
| `CAP-NAMES-OK/OVER` | name_count=`10000` / `10001` | OK 可解析；OVER 拒绝，无跨请求污染。 |
| `CAP-REQUEST-OK/OVER` | 完整 request line=`33554432` / `33554433` bytes | OK 发送；OVER 在 `client.cr:1345` 有界拒绝，bridge 不收到不完整行。 |
| `CAP-RESPONSE-OK/OVER` | 完整 response line=`8388608` / `8388609` bytes | OK 解析；OVER 在 `client.cr:1365` 有界拒绝，stream 对齐且下一请求可恢复。 |
| `TMT-MAX/OVER` | timeout_ms=`60000` / `60001`，fake server 立即返回 | MAX 接受；OVER 在请求校验拒绝。 |
| `TMT-FIRE` | timeout_ms=`60000`，fake server 接收后睡 61s | 恰好一次 solve 尝试，60s 后进入已定义回落/失败；5s 内 bridge PID 消失、进程组无孤儿、scratch 临时文件清理；下一 case 可运行。 |
| `NET-DROP` | 候选发现可用后，在 solve 前切断本地索引/代理连接 | 不得产生部分锁；桥与缓存可恢复；记录掉线发生在候选发现还是 solve 阶段。 |
| `BRIDGE-CRASH` | probe 收到 `solve_batch` 后 kill 真实 bridge PID | 原子回落或明确非零；无重复 solve、无半写锁；下一请求使用新进程可恢复。 |
| `CONCURRENT-2` | 两个进程同时从无锁状态 install 同一 scratch | 最终只有一个有效 lock writer；无交错半写、无遗留 lock 临时文件；最终 lock 与 oracle 一致，随后 noop install 成功。 |
| `WRITER-CRASH` | 在 lock 临时文件 fsync 后、rename 前 kill -9 写入者 | 原 lock 字节不变或新 lock 完整，二者之一；从不出现截断 lock；清理临时文件后下一命令成功。 |

故障样本必须预期非零或预期回落，不能交给现有 L166 validator 判定成功。每个故障 case 额外记录：

- 故障注入点、注入前后 SHA、预期退出类别；
- 所有 bridge/子进程 PID 与 process group，故障后 5s 内存活 PID 列表；
- scratch 内 `Gemfile.lock*`、`*.tmp`、`*.lock` 文件清单与 SHA；
- 紧随其后的恢复 case 的 exit、lock SHA 和 solve/eval 计数；
- collector 的 wall/CPU/RSS/IO 与 timeout/signal 字段。

`TMT-FIRE` 的 60s 是 bridge request timeout，不是整个命令的 collector timeout；collector 外层仍使用足以观察回落的预算，并在 manifest 明记。若 60s 后无法清理或下一请求不可恢复，立即停止，不以“最终 exit 0”掩盖桥泄漏。

## 7. 与 L166 artifact 的映射

保持现有 L166 12 单元目录和 validator 不变，在同一个 `m8-rails-final-<run_id>-<attempt>-<baseline_sha>` artifact 内增加 solver sidecar。solver 行**不得**写入 L166 的 `samples.jsonl/tsv`，否则会破坏 12 单元计数和 validator 身份。

```text
<ARTIFACT>/
  manifest.json                 # 现有 L166 manifest；增加可选 solver_matrix 指针
  commands.txt                  # 记录完整 workflow 与本矩阵命令
  validator.txt                 # L166 validator 输出
  summary.tsv / summary.json     # L166 12 单元摘要
  samples.jsonl / samples.tsv   # 仅 L166 12 单元
  raw/<side>/<ruby-mode>/<tier>/<round>/<sample-id>/
  warmup/...
  logs/
  solver/
    manifest.json               # fixture/index/profile/binary/probe/acceptance SHA
    commands.txt
    validator.json / summary.json
    samples.jsonl / samples.tsv
    raw/<case>/<profile>/<side>/<round>/
    faults/<case>/
  checksums.sha256              # 两侧验证均完成后最后生成，覆盖 solver/
```

`solver/manifest.json` 必填：baseline、workflow、driver、binary、probe、fixture、index snapshot、各 profile Bundler SHA、reference lock SHA、oracle spec、timeout、collector、normalization、case 列表与 acceptance predicate 版本。每个 raw case 至少含初始/最终 Gemfile 与 lock、stdout/stderr、bridge-ops JSONL、gemspec TSV、指标 JSON 和恢复证明。

执行顺序：

1. 冻结 fixture/index 与旧 binary，验证 64-gem 和 profile lock。
2. 运行 closure audit 的 focused spec、harness 和双 profile 七夹具前置门禁。
3. 运行本矩阵 smoke；只有正例、反例、反假绿和恢复 gate 全绿才允许 full。
4. 在相同 immutable commit 上运行 L166 full；generic 12 单元使用现有 validator，solver sidecar 使用独立 validator。
5. 两个 validator 均零 error 后生成总 `checksums.sha256`，再允许独立验收更新 roadmap/claims。

后续执行时可复用 closure audit 的精确命令，包括：

```bash
crystal tool format --check src spec
shards build
crystal spec spec/m8_resolution_solve_batch_spec.cr spec/m8_solve_batch_client_spec.cr spec/m7_ruby_runtime_enforcement_spec.cr spec/m7_resolve_reason_spec.cr spec/m7_resolver_version_union_intersect_spec.cr spec/m7_resolver_ruby_constraints_spec.cr
ruby test/solve_batch_harness_test.rb
BUNDLER_REF_VERSION=4.0.24 script/differential install-fresh lock-file-pin lock-file-update lock-file-unlock update-conservative platform-variant-fail ruby-api
BUNDLER_REF_VERSION=2.7.2 script/differential install-fresh lock-file-pin lock-file-update lock-file-unlock update-conservative platform-variant-fail ruby-api
CELERITE_BRIDGE_STATS=1 BUNDLER_REF_VERSION=4.0.24 script/differential rails-8.0.2-64-solve-batch-smoke
CELERITE_BRIDGE_STATS=1 BUNDLER_REF_VERSION=2.7.2 script/differential rails-8.0.2-64-solve-batch-smoke
```

L166 full 与下载/复核命令保持 `docs/roadmap-evidence/M8-l161-closure-audit.md:110-121` 的形式；本计划不启动 workflow，也不运行上述任何命令。

## 8. 停止条件

出现任一项即停止，保留 raw 证据并判对应 slice 未验证：

- 4.0.24 cold/stale-update 正例 `solve != 1`、缺少 op 证据、发生 fallback，或 solve 后存在第二次求值；
- 2.7.2 `solve > 0`；
- noop/check/显式 unlock 被计入正例；
- 旧 binary 或 `try_solve_batch = nil` 注入竟然通过 solve 正例 gate；
- exit、lock 逐字 SHA、64-gem normalized gemspec manifest 任一不一致；
- 容量上限加一被接受、超限后无界增长、stream 错位或下一请求不可恢复；
- 60s timeout、断网、bridge crash、并发或 writer crash 后残留子进程、损坏 lock、半写文件或污染 cache；
- probe/collector 字段缺失、identity/checksum 不符、raw 样本无法复核；
- 若要求显式 unlock 的 solve>0：当前 eligibility 直接拒绝，按产品缺口上报，不伪造正例。

## 9. 本轮未验证项

- 未创建或运行真实 Rails fixture、compact-index 快照、bridge probe、capacity/fault harness。
- 未构建当前或旧 binary，未执行 Crystal spec/format/build、harness、differential 或 Rails 命令。
- 未验证真实 Rails 4.0.24 是否确实满足 `solve=1/eval=1/procs=1`，也未验证 2.7.2 的完整兼容结果。
- 未验证 60s 清理、断网、并发、半写入、bridge crash 与精确字节上限。
- 未运行 L166 smoke/full，未生成 artifact 或 validator 结果；本文件仅是后续执行计划。
