# M8 L166 只读闭合审计（task-294）

## 结论

**L166 仍不可勾。** `InstalledIndex` 已进入生产调用链，不是仅缓存或清理代码；但当前只消费默认 gem 的定位、元数据与标记，通用 `find`/`find_full_name` 未被 check/list/show 使用。普通 `check`、`show`/`info` 仍会启动 Ruby 桥；`list` 只在无组过滤、有锁且 bundle path 已完整的特定场景可零 spawn。

task-282 最终矩阵装具已落地，但 C-M8-1-034 仍为“未验证”。run `46018256927` 的失败是 collector 在 seed 阶段读取已退出子进程 `/proc/<pid>/stat` 触发 `Errno::ESRCH`，属于装具采样竞态，不是 celerite 产品失败。该 run 没有最终矩阵、性能或 parity 结论。

本审计未运行 Crystal build/spec、Ruby harness、Rails、differential、collector 或 workflow；只读源码、claims、装具和远端 run/artifact 元数据。

## 审计基线

- 工作树：`C:/temp/celerite-t294`
- HEAD：`825da59b8090362550bfe69d2c28c139fcbad116`
- 起始 `git status --short`：空
- 判据：`docs/roadmap.md:166`、`docs/roadmap.md:168`
- 基准口径：`docs/roadmap-evidence/M8-rails-bench.md:15-37`
- 前案：`docs/roadmap-evidence/M8-l165-closure-audit.md`（只引用其标题与结论，不引用主报告行号）
- claims：C-M8-1-005、C-M8-1-016、C-M8-1-034、C-M8-1-038

## InstalledIndex 是否真实生产/消费

**是，但消费面窄。**

- `C:/temp/celerite-t294/src/celerite/installed_index.cr:25-162` 定义 `struct InstalledIndex` 与 `self.load(roots : Enumerable(String)) : InstalledIndex`，读取 `specifications/*.gemspec` 和 `specifications/default/*.gemspec`；Entry 保存 name/version/platform/full_name/spec_path/gem_dir/default_gem。
- 生产代码确实调用 `InstalledIndex.load` 与 `installed_index.default_gem`：
  - `C:/temp/celerite-t294/src/celerite/cli/commands_surface.cr:1784`：默认 gem 安装定位。
  - `C:/temp/celerite-t294/src/celerite/cli/commands.cr:1983-2023`：`lookup_default_gem`。
  - `C:/temp/celerite-t294/src/celerite/cli/commands.cr:2726-2751`：`default_gem?`。
- 生产 grep 未发现 `installed_index.find` 或 `find_full_name` 调用。非默认 gem 的已安装判断仍走 `<install_path>/ruby/<abi>/specifications/<full_name>.gemspec` 或 system 目录直接查文件，见 `C:/temp/celerite-t294/src/celerite/cli/commands_surface.cr:1695-1809`。
- 因此不能写成“三命令已普遍复用通用 installed index”；准确表述是“默认 gem 子路径已真实复用索引，非默认 installed 判定仍为直接路径”。

C-M8-1-016（`docs/compat-claims/M8-batch-bridge.md:172-186`）记录 12/0、索引窗口 `procs=0 rpc=0`、默认 gem check/show/info 端到端与安全 miss；同条边界明确 plain check 仍 `procs=1`。

## 三命令 spawn 判定

| 命令 | 当前生产路径 | 仍 spawn 的条件 | 判定 |
|---|---|---|---|
| `check` | `C:/temp/celerite-t294/src/celerite/cli/commands.cr:1520-1570`：有锁即 `GemfileEvaluator.evaluation(..., Bridge::Client.shared)`，随后 `validate_runtime!`；`:1623-1627` 只选择当前最佳平台变体 | 普通有锁项目仍起桥；组过滤也可走桥。C-M8-1-038 修的是多平台变体，不是零 spawn | **仍 spawn** |
| `list` | `C:/temp/celerite-t294/src/celerite/cli/commands.cr:1819-1898`：无 group flags/config 时跳过组桥；有锁且所有 gem 已在 bundle path 时 `installed_gem_dir` 先返回 | 无锁物化、组过滤、system/default fallback、`system_gem_search_dirs` 的 `ruby_environment` 或 bridge default fallback 仍可 spawn | **特定 plain 场景可零 spawn，不是普遍零 spawn** |
| `show` / `info` | `C:/temp/celerite-t294/src/celerite/cli/commands.cr:2058-2161`：`:2115` 无条件 `validate_runtime!`，`:2147-2154` 发现/过滤组，`:2161` 逐 locked spec 查 installed path | 普通 show/info 必起桥；`show/info bundler` 仍经 `installed_bundler_dir`→`bridge.installed_specs`（`:2025-2045`、`:2331`）；metadata 可经 `bridge.load_installed_spec`（`:2702-2721`） | **仍 spawn** |

补充：`C:/temp/celerite-t294/src/celerite/cli/commands_surface.cr:1833-1867` 的 `system_gem_search_dirs` 首次尝试桥取 Ruby 环境；`:1889-1906` 的索引 roots 为空时才用 `RuntimeFacts.detect.default_gem_dir`。所以“索引本身零 spawn”不等于“整条命令零 spawn”。

C-M8-1-005（`docs/compat-claims/M8-batch-bridge.md:47-55`）只证明 plain `list`/`list --paths`/`--name-only`/`--format=json` 为 `procs=0 rpc=0`，`list --only-group default` 为 `procs=1`。不能外推为 check/show 已零 spawn。

## task-282 最终矩阵与 run46018256927

### 装具现状

- workflow：`C:/temp/celerite-t294/.github/workflows/m8-rails-final.yml`
- driver：`C:/temp/celerite-t294/script/bench_m8.rb`
- collector：`C:/temp/celerite-t294/script/bench_m8_collector.rb`
- validator：`C:/temp/celerite-t294/script/bench_m8_validator.rb`
- 测试：`C:/temp/celerite-t294/test/bench_m8_final_test.rb`

矩阵约束：

- smoke：2 sides × hot/noop × YJIT off/on，runs=1，共 8 单元；warmup=1。
- full：2 sides × cold/hot/noop × YJIT off/on，runs=5，共 12 单元；每单元 n=5。
- 偶数 round celerite→bundle，奇数反向；cold 每轮独立工作树，hot/noop 先 seed。
- 命令：hot 用 `check`，cold/noop 用 `install`；bundle 固定 `_4.0.24_`。
- 证据字段：lock SHA、raw/normalized gemspec count 与 manifest、root/tree CPU、root/tree RSS、root/tree IO、RPC procs/count/req/resp、YJIT requested/compiled/enabled、collector_complete。
- validator 要求 celerite/bundle 的 lock SHA、normalized gemspec count、normalized manifest SHA 相同；零 error 才生成 `summary.json`/`summary.tsv`。

实现依据：`C:/temp/celerite-t294/script/bench_m8.rb:137-152`、`:561-576`、`:661-675`、`:716-724`；`C:/temp/celerite-t294/script/bench_m8_validator.rb:147-256`、`:334-348`；workflow `C:/temp/celerite-t294/.github/workflows/m8-rails-final.yml:126-169`。

### run46018256927 只读核验

- workflow：`M8 Rails final benchmark`，`workflow_dispatch`，conclusion `failure`。
- headSha：`825da59b8090362550bfe69d2c28c139fcbad116`，与本审计基线精确一致。
- job：`rails-final`，id `140570890553`。
- YJIT off/on probe、GNU time、collector self-test、current build 均 success。
- step 13 `Run validated Rails matrix` failure；step 14 checksum seal 与 step 15 upload success。
- artifact：id `15207650852`，name `m8-rails-final-46018256927-1-825da59b8090362550bfe69d2c28c139fcbad116`，18347 bytes，未过期。
- run：<https://github.com/ShiningRay/celerite/actions/runs/46018256927>
- job：<https://github.com/ShiningRay/celerite/actions/runs/46018256927/job/140570890553>

精确失败：

```text
Errno::ESRCH: No such process @ io_fread - /proc/3949/stat
```

栈顶为 `C:/temp/celerite-t294/script/bench_m8_collector.rb:414` 的 `File.read`，经 `child_stats`（`:399`）、`sample`（`:349`）、`run`（:148）进入；driver 调用点为 `C:/temp/celerite-t294/script/bench_m8.rb:703` 的 `run_unmeasured` 与 `:586` 的 `prepare_seed`。

### 根因与归属

`C:/temp/celerite-t294/script/bench_m8_collector.rb:391-416` 先读 `/proc/<pid>/task/*/children`，再对每个 child 调 `read_stat`；`read_stat` 只 rescue `Errno::ENOENT, Errno::EACCES`，未 rescue `Errno::ESRCH`。seed 子进程已退出但 collector 仍读取其 stat，触发竞态。

**归属：装具竞态，不是产品失败。** 不得据此判 celerite check/install 回归，也不得把该 run 记为矩阵通过。run 使用 smoke 参数 `runs=1 tiers=hot,noop --ruby-mode off --ruby-mode on --warmup 1 --jobs 4`，连 smoke 都未完成；没有 cold/hot/noop × YJIT 的最终 validated summary。

## 必要证据清单

L166 最终验收必须同时具备：

1. **cold/hot/noop × YJIT off/on × celerite/bundle**：full 12 单元，每单元 warmup 1、n=5；不得用 task-255 历史样本或 Windows 本机结果替代。
2. **锁 parity**：每对 celerite/bundle 的 lock SHA 与固定参考锁一致。
3. **gemspec parity**：raw count 记录差异；normalized count/manifest 一致，且只允许显式排除 `bundler-4.0.24.gemspec`。
4. **CPU**：root 与 tree user/system；tree 采样低于 GNU time root 时按保守下界归一，但 collector incomplete 不得补成成功。
5. **RSS**：root/tree peak，单位 KB，缺失即失败。
6. **RPC**：celerite `procs/count/req_bytes/resp_bytes`；bundle 明确 N/A；不得把 generic RPC 数当 solve_batch 正例。
7. **I/O**：root/tree read_bytes、write_bytes、syscr、syscw；任一缺失或 collector incomplete 即失败。
8. **YJIT**：off 必须 `requested=false enabled=false`；on 必须 compiled/enabled 为 true。
9. **原始证据**：`samples.jsonl`、raw stdout/stderr/exit/metrics/lock/gemspecs、`validator.json`、`summary.json`、`summary.tsv`、`checksums.sha256`。

历史基准只作背景：`docs/roadmap-evidence/M8-rails-bench.md:176-185` 的 task-255 已有 cold/hot/noop exit0 与锁 SHA 一致，但 I/O TSV 被覆盖、YJIT 本机不可用、最终安静矩阵未完成，不能用于勾 L166。

## 最小剩余切片与任务书

### task-296-A：修复 collector ESRCH 竞态

**目标**：seed/正常采样期间子进程退出不再让整个 benchmark 失败，同时保持“样本不完整不可总结”的 fail-closed 语义。

**写入范围**：

- `C:/temp/celerite-t294/script/bench_m8_collector.rb`
- `C:/temp/celerite-t294/test/bench_m8_final_test.rb`
- 仅本任务相关证据文档。

**实现要求**：

1. 在已观察 pid 的竞态窗口把 `Errno::ESRCH` 视为该 child 样本缺失；若该 pid/identity 从未完整观察，则维持 `@tree_incomplete`。
2. 或者采用 pid+starttime 快照，避免对已退出 pid 再读；不得用宽泛 rescue 把真实 collector 错误吞掉。
3. 回归必须覆盖“已完整观察后子进程退出”与“从未观察到子进程即退出”两种语义。

**精确命令**：

```bash
ruby -c script/bench_m8.rb
ruby -c script/bench_m8_collector.rb
ruby -c script/bench_m8_validator.rb
ruby -c test/bench_m8_final_test.rb
ruby test/bench_m8_final_test.rb
ruby script/bench_m8.rb --self-test --baseline-sha "$(git rev-parse HEAD)"
git diff --check
```

**验收**：新增 ESRCH 回归通过；既有 9 checks 不减少（新增后应至少 10 checks/0 failures）；collector self-test 通过；不完整样本仍使 validator 失败并删除 stale summary。

**停止条件**：出现宽泛吞错、把 incomplete 标成 complete、为避免竞态而跳过 CPU/RSS/IO 校验，立即停止。

### task-296-B：重跑 smoke 与 full 矩阵

**前置**：task-296-A 通过，fix commit 已推到远端且工作树干净。

**目标**：得到 C-M8-1-034 的最终 validated artifact。

**精确命令**：

```bash
HEAD_SHA=$(git rev-parse HEAD)
gh workflow run m8-rails-final.yml --repo ShiningRay/celerite --ref <REMOTE_REF> -f baseline_sha="$HEAD_SHA" -f mode=smoke
gh run watch <SMOKE_RUN_ID> --repo ShiningRay/celerite --exit-status
gh run download <SMOKE_RUN_ID> --repo ShiningRay/celerite --name "m8-rails-final-<SMOKE_RUN_ID>-1-$HEAD_SHA" -D <SMOKE_ARTIFACT_DIR>
ruby script/bench_m8.rb --validate-only --out <SMOKE_ARTIFACT_DIR> --scratch <SMOKE_SCRATCH_DIR>

gh workflow run m8-rails-final.yml --repo ShiningRay/celerite --ref <REMOTE_REF> -f baseline_sha="$HEAD_SHA" -f mode=full
gh run watch <FULL_RUN_ID> --repo ShiningRay/celerite --exit-status
gh run download <FULL_RUN_ID> --repo ShiningRay/celerite --name "m8-rails-final-<FULL_RUN_ID>-1-$HEAD_SHA" -D <FULL_ARTIFACT_DIR>
ruby script/bench_m8.rb --validate-only --out <FULL_ARTIFACT_DIR> --scratch <FULL_SCRATCH_DIR>
```

**验收**：

- smoke：8 单元、n=1，validator PASS，summary 存在。
- full：12 单元、n=5，validator PASS，summary 存在。
- 所有样本 identity 精确匹配 run/attempt/baseline；无重复、顺序与交错正确。
- lock/gemspec parity、YJIT、CPU/RSS/RPC/IO、collector_complete 全部通过。
- artifact 有 checksums，raw 样本可逐行复核。

**停止条件**：smoke 未过不得启动 full；full 缺单元、collector incomplete、parity 不一致、无 summary 或 checksum 不可复核，即判未验证。

### task-296-C：扩大 InstalledIndex 的生产消费面并固定 spawn 矩阵

**目标**：让 L166 的“复用已安装 gem 索引”不仅覆盖默认 gem，也对非默认 installed 解析有真实、可审计的生产消费；固定 check/list/show 的 spawn 边界。

**写入范围**：

- `C:/temp/celerite-t294/src/celerite/installed_index.cr`
- `C:/temp/celerite-t294/src/celerite/cli/commands_surface.cr`
- `C:/temp/celerite-t294/src/celerite/cli/commands.cr`
- `C:/temp/celerite-t294/spec/m8_installed_index_spec.cr`
- 相关 check/list/show focused specs。

**验收标准**：

1. 生产路径调用 `InstalledIndex.find` 或 `find_full_name` 解析非默认 installed spec；安全 miss 仍回退到既有直接路径/桥，不得误报满足。
2. 默认 gem、普通 bundle gem、system gem、bundler 自身、缺 gem、多版本、多平台各有用例；stdout/stderr/exit/lock 与旧行为一致。
3. 明确矩阵：plain list 零 spawn；有组/无锁/system fallback 的 spawn；普通 check/show 的 evaluation/runtime spawn；索引命中本身不新增 spawn。
4. 不把 `check`/`show` 的整命令零 spawn 作为 L166 的隐含要求；L166 要求的是 installed 复用与结果一致，L168 的零 Ruby 明确针对 lock/install。

**精确命令**：

```bash
crystal tool format --check src spec
shards build
crystal spec spec/m8_installed_index_spec.cr spec/m8_list_no_group_zero_spawn_spec.cr spec/m8_bridge_stats_spec.cr spec/m8_check_platform_variants_spec.cr spec/m7_check_rewrite_spec.cr spec/m7_check_missing_dependency_spec.cr spec/m7_list_format_spec.cr spec/m7_show_listing_spec.cr
crystal spec spec/m8_installed_index_spec.cr -e "non-default"
git diff --check
```

**停止条件**：非默认索引未被生产调用、安全 miss 被误判为已安装、输出/exit/lock 与基线不一致、spawn 矩阵含糊或仍用默认 gem 单例外推三命令，立即停止。

## 串并行建议

- task-296-A 与 task-295-A 可并行；两者修改范围不重叠。
- task-296-B 必须等待 task-296-A；smoke 通过后才串行启动 full。
- task-296-C 可与 benchmark 修复并行，但最终 L166 验收必须等 A/B/C 全部完成。
- full benchmark 可与 L161 S4 共用同一不可变 commit/artifact，但 L161 的 solver-specific 正例仍需单独满足。

## 未验证项汇总

- 非默认 installed gem 的通用 index 生产消费。
- check/list/show 在无锁、组过滤、system/default fallback、bundler 自身等边界的完整 spawn/输出矩阵。
- collector ESRCH 修复与真实 Linux self-test。
- task-282 smoke 8 单元与 full 12 单元 validated summary。
- cold/hot/noop × YJIT off/on 的锁/gemspec parity、CPU/RSS/RPC/IO 最终值。
- macOS、第二 Ruby ABI 与真实并发/ACL 边界。

## task-302：task-296-C 后 L166 独立只读复审（3588a24）

**结论：L166 仍不可勾。** task-296-C 已补齐“非默认 installed spec 由生产路径消费磁盘索引”的代码缺口；本节取代上文“未验证项汇总”中前两项对当前 `3588a24` 的代码状态判断，但不改写历史记录。L166 的另一半——真实 Rails 规模 cold/hot/noop、Bundler + YJIT、wall/CPU/RSS/RPC/IO 的最终对照——仍只有未验证的判据和失败过程，没有 validated summary。当前也不把索引 helper 的零 spawn 外推为 `check`/`show`/`info` 整命令零 spawn。

**复审边界**：只读核验 `3588a2416b79958f1991b6fced405db923c7e27b` 的源码、spec 与既有证据；未运行 Crystal、build/spec、harness、differential、Rails 或 CI。task-296-C 的 **83 examples, 0 failures, 0 errors, 0 pending（28.67s）** 是 `docs/compat-claims/M8-batch-bridge.md:180` 的既有记录，不是本轮复跑结果。

### 1. InstalledIndex 生产消费与回退顺序

- **roots + ENV 签名已实现。** `src/celerite/cli/commands_surface.cr:1890-1892` 的 `system_gem_environment_signature` 包含 `GEM_HOME`、`GEM_PATH`、`HOME`、`USERPROFILE`；`:1908-1918` 的 `installed_index(roots)` 将规范化去重后的 roots 与该 ENV 签名共同组成单进程缓存键。`src/celerite/installed_index.cr:86-117` 从每个 root 读 `specifications/*.gemspec` 与 `specifications/default/*.gemspec`，不可读/消失/ malformed 条目安全跳过。`spec/m8_installed_index_spec.cr:329-349` 实测 roots 变化与 `GEM_HOME` 变化会重建；其余三个 ENV 键只有源码证据，未逐键做缓存失效断言。
- **普通 bundle 先查 bundle-only roots。** `src/celerite/resolution.cr:51-61` 的 `use_system_gems?`/`system_gems?` 在无显式 path/deployment、未传 `system_gem_dir` 时为 false；`src/celerite/cli/commands_surface.cr:1733-1742` 因而走 `installed_bundle_gem_index_roots`，后者在 `:1929-1940` 只返回 `<install_path>/ruby/<abi>`。索引命中或随后 bundle direct fallback 命中均发生在 `:1781-1792` 的 system roots 发现之前。显式 `path.system` 才走 `:1946-1957` 的 system-first 组合；custom path 不扩到 system。
- **生产调用是精确 `find_full_name`，不是 `find(name)`。** `src/celerite/cli/commands_surface.cr:1924-1927` 对非默认 spec 调 `installed_index(roots).find_full_name(spec.full_name)`；default entry 返回 nil，留给 `:1805` 的 `default_gem(spec.name)` 最高版本/平台语义。`src/celerite/installed_index.cr:128-140` 的 `find_full_name` 精确匹配，`find(name)` 虽存在但当前生产源码未调用；这避免用偏好 plain Ruby 的 `find(name)` 重选多版本/多平台。`spec/m8_installed_index_spec.cr:250-283,351-377` 覆盖精确版本/平台、首 root 优先级，并在删除 bundle gemspec 后仍由 primed index 回答，直接证明生产消费而非仅单元缓存。
- **miss 回退保持安全。** `src/celerite/cli/commands_surface.cr:1747-1792` 的顺序是 index → path.system direct system-first 或普通 bundle direct → 允许时的 system index/direct；`:1797-1828` 最后才走 default/bridge fallback。索引为空、不可读、解析失败或 cache miss 均不返回“已安装”。`spec/m8_installed_index_spec.cr:417-472` 覆盖陈旧 index miss 的 bundle direct fallback；`:489-500,516-532` 覆盖普通 missing 与空索引仍判 missing、lock 不变。system gem 索引命中有 `:474-487`，但该例不证明 system roots 发现零 spawn。

### 2. 逐命令/场景 spawn 与 RPC 矩阵

| 命令/场景 | 生产路径与已有证据 | 本轮判断 |
| --- | --- | --- |
| `check`，有锁、普通 bundle | `src/celerite/cli/commands.cr:1531-1538` 先 evaluation，`:1570` 再 `validate_runtime!`，`:1730` 才做 installed 判定 | 索引复用成立；整命令零 spawn **不成立**。既有 83/0 focused suite 未给出本例精确 procs/RPC 计数 |
| `check`，default gem / missing | `spec/m8_installed_index_spec.cr:300-327,502-532` 覆盖 default helper 零进程/零 RPC、check satisfied 与 empty-index missing | 索引本身零新增 spawn 有实测；default 端到端例未断言 bridge stats，不能据此宣称所有 check 零 spawn |
| `list`，plain、有锁、无组、四种输出 | `spec/m8_list_no_group_zero_spawn_spec.cr:77-96` 对 `list`、`--paths`、`--name-only`、`--format=json` 断言 `procs=0 rpc=0`，`:116` 断言 lock 不变 | **已有整命令零 spawn 证据**，范围仅 plain 环境 |
| `list --only-group default` / 未知组 | 同 spec `:98-107`：default 组 `procs=1`；未知组 exit 15 与既有错误 | 组路径仍 spawn，行为有实测 |
| 普通/default bundle path，index hit 或 stale-index direct hit | `spec/m8_installed_index_spec.cr:379-455` 在设置 bridge server 后直接调生产 `installed_gem_dir`，两例均 `procs=0 rpc=0` | **helper 窗口零 spawn 有实测**；不是整条 `list` 的统计 |
| `show`/`info`，普通锁内 gem | `src/celerite/cli/commands.cr:2100-2115` 先 Definition/validate，`:2161` 才消费索引；`:2702-2722` 元数据仍可经 bridge RPC | 索引复用成立；整命令零 spawn **不成立**，精确矩阵仍缺 |
| `show`/`info`，default gem fallback | `src/celerite/cli/commands.cr:1983-2023,2726-2752` 先 index.default_gem，miss 且桥可用才 bridge；spec `:534-566` 覆盖无桥输出 | default fallback 索引优先有源码与输出证据；未给精确 procs/RPC |
| `show`/`info bundler` | `src/celerite/cli/commands.cr:2025-2045` 仍从 `bridge.installed_specs` 取 bundler，`:2331` 另有目录 fallback | 未复用 InstalledIndex；不能并入“普通 gem 索引命中零 spawn”结论 |
| 无锁 / 组过滤 / system roots fallback | `commands.cr:1834-1844` 可物化 lock，`:1888-1896` 组过滤可起桥；`commands_surface.cr:1854-1888` system roots 首次发现调用 `ruby_environment` | 仍可能 spawn/RPC；当前没有覆盖全组合的精确计数表 |

### 3. 已有证据与仍缺证据

**已有**：非默认精确 full_name 的生产索引消费；roots + 四 ENV 键缓存签名；普通 bundle bundle-only 索引先行；index/direct miss 的安全回退；plain list 四种输出整命令零 spawn；default bundle helper 在桥可用时 index hit 与 stale-index direct hit 均零 spawn；task-296-C focused 83/0 的历史记录。

**仍缺**：

1. `check`/`show`/`info` 的整命令精确 procs/RPC 矩阵，至少覆盖 locked installed、missing、default gem、bundler、无锁、组过滤、system fallback；当前多为源码推导或 helper 级计数。
2. `GEM_PATH`、`HOME`、`USERPROFILE` 各自变化的缓存失效断言；现有 spec 只逐项实测 roots 与 `GEM_HOME`。
3. L166 性能半边的最终证据。`docs/compat-claims/M8-batch-bridge.md:399-407` 的 C-M8-1-034 仍为“未验证”；collector 修复和 self-test 不等于真实 matrix 通过。`docs/roadmap-evidence/M8-rails-bench.md:176-185` 的 task-255 明示为过程数据，I/O TSV 被覆盖、YJIT 本机不可用、最终安静矩阵未完成，不能用于勾选。
4. 当前 HEAD 的 Ubuntu 真实 smoke/full、raw artifacts/checksums/validated summary，以及 macOS、第二 Ruby ABI、真实并发/ACL。本轮均未验证。

### 4. 最小剩余切片与勾选建议

1. **Benchmark closure（阻断项）**：在一个不可变当前 HEAD 上执行既有 `ruby script/bench-m8` smoke → full 门；固定 Ubuntu 24.04、Crystal 1.22.1、Ruby 4.0.6、Bundler 4.0.24，baseline SHA 精确等于 HEAD。按既定 warmup=1、full n=5 收齐 cold/hot/noop 与 YJIT off/on 样本，校验 stdout/stderr/exit、lock/gemspec parity、collector completeness，并给出 wall/CPU/RSS/RPC/IO、raw 样本、checksums 和 validator PASS 的 summary。smoke 不过不得启动 full。
2. **Focused matrix supplement（小块补证）**：只补 `spec/m8_installed_index_spec.cr` 与 check/list/show stats specs——给上表缺计数的命令场景加精确 `procs/rpc` 断言，并逐键覆盖 `GEM_PATH`/`HOME`/`USERPROFILE` 缓存失效；不得把 helper 计数冒充整命令计数，也不以新增 spawn 为零作隐含目标。

**建议：保持 `docs/roadmap.md:166` 未勾。** 代码半边的 task-296-C 缺口已闭合；待上述 benchmark closure 与 focused matrix supplement 均绿灯后，L166 才具备勾选条件。L168 的零 Ruby 与总验收仍是独立判据，不由本节代为关闭。

## task-354：full matrix 46813624406 validated 后的 L166 状态更新

**结论：L166 仍不可勾，`docs/roadmap.md:166` 保持 `- [ ]`。** 本节只更新上文 §4 两个 blocker 的状态，不改写 task-302 的历史判断，也不动 checkbox。

### blocker #1（Benchmark closure）：已满足

- run `46813624406` https://github.com/ShiningRay/celerite/actions/runs/46813624406 ：status `completed`、conclusion `success`、event `workflow_dispatch`、workflowName `M8 Rails final benchmark`、headSha `311ef14b66daa5c6282603d06b12a6517472dd72`、headBranch `main`、createdAt `2026-12-02T04:57:54Z`、updatedAt `2026-12-02T05:56:41Z`（`gh run view` 实测）；job `rails-final`（143229718574）completed/success。
- baseline `c1c6f8f31fdbd146a7ff54228b3b9b2efdaa5694`（含 task-349 `sort_stdout_lines` 修复的不可变提交；bench 由 workflow checkout ref 固定在该提交运行）。
- artifact `.tmp-ci-full353/m8-rails-final-46813624406-1-c1c6f8f31fdbd146a7ff54228b3b9b2efdaa5694/`：`validator.json` `ok=true, run_id=46813624406, run_attempt=1, baseline_sha=c1c6f8f, sample_count=72, errors=[]`；`summary.json` `matrix_mode=full, validated_sample_count=60, units=12`（各 unit `n=5`；`summary.json` 无 `warmup` 字段，`warmup=1` 与 `runs=5` 记录在 `manifest.json`）；manifest 固定 Ubuntu 24.04.5 / Crystal 1.22.1 / Ruby 4.0.6 / Bundler 4.0.24，collector `linux-proc-tree+gnu-time`，YJIT off/on probe 均 compiled+enabled 符合预期。
- 72/72 样本 `exit_status=0`、`timed_out=false`、`collector_complete=true`、`missing_metrics=[]`；`collector_exact` 46 true / 26 false（lower-bound 披露，`missed_descendants` max 14）。
- cold 12 对（off/on × warmup + measured 1-5）bundle/celerite 的 lock SHA、normalized stdout sha、normalized gemspec count/manifest、exit status **12/12 一致**。**parity 不含 stderr**：celerite 侧 stderr 在 `CELERITE_BRIDGE_STATS` 环境变量开启时输出 `bridge: procs=… rpc=… req_bytes=… resp_bytes=…` 行（`script/bench_m8.rb:967` 设置、`:739` 列出）；实测 celerite `stderr_bytes` cold 59B / hot 52B / noop 56B（bundle 三 tier 均 0B）；`script/bench_m8_validator.rb:274-284` 只做行内自洽校验，不做跨侧比较。
- checksums 独立复算 8/8 一致；raw stdout/stderr/metrics 72/72 存在（无上一轮 r0 warmup 缺口）。
- 据此 `docs/compat-claims/M8-batch-bridge.md` 的 `C-M8-1-034` 由未验证收口为**已实现**——这只覆盖 benchmark 证据门，不等于 L166 全部判据。

### blocker #2（Focused matrix supplement）：部分补齐（task-357），仍未满足

- **已补（task-357, 2026-12-02, HEAD 643a519 基线 / 证据切片）**：新增 `spec/m8_whole_command_matrix_spec.cr`，通过真实 `bin/celerite.exe` + `CELERITE_BRIDGE_STATS=1` 在 bridge/plain 双环境下给出 check/show/info/list 的整命令精确 `procs/rpc` 矩阵（覆盖 locked installed、missing、default gem、bundler-only-lock、无 lockfile、list 无组/组过滤/未知组/system-gem-home、show/info locked installed+missing+bundler+no-lockfile+group filter+system fallback），并用“每行必须存在 stats 行 + 同环境正控制”区分“未发生 bridge 调用”与“通道缺失”。同时扩展 `spec/m8_installed_index_spec.cr` 的 `mi_environment_cache_probe`，为 `GEM_PATH`/`HOME`/`USERPROFILE` 各补“无关键变→不重建 + 键变→重建”的可观察断言。证据见 `docs/compat-evidence/2026-12-02.md` 的 task-357 节。
- **仍缺**：Rails 规模下 check/list/show 的 cold/hot/noop 复核（本切片未跑 Rails bench matrix）。另：实测显示除 plain+complete-bundle-path list 外，check/show/info 全部 `procs>=1`（check locked-installed 1/2，非 0/0），属于产品 gap；本切片只记录不改产品语义。

### 状态汇总

| 项 | 状态 |
| --- | --- |
| `docs/roadmap.md:166` | `- [ ]`（未勾，本轮未改） |
| `docs/roadmap.md:161`（L161 batch eval protocol） | `- [ ]`（未闭合，与本任务无关） |
| `docs/roadmap.md:165`（L165 plan cache） | `- [ ]`（未闭合；task-348 记录 `m8_install_fast_path_spec:1642` 单例失败） |
| `C-M8-1-034` | 已实现（仅 benchmark 证据门） |
| blocker #1 Benchmark closure | 满足（run 46813624406） |
| blocker #2 Focused matrix supplement | 未满足 |

**建议：继续保持 `docs/roadmap.md:166` 未勾**，待 blocker #2 的整命令 spawn/RPC 矩阵与逐键缓存失效断言补齐后再评估；M9/M10 未开始，M8 总体未完成。

## L166 字面口径裁定（task-362）

> 本节记录首辅对 L166 的字面口径裁定。本轮**不勾选** `docs/roadmap.md:166`；勾选留待 task-363 证据回收后由首辅裁定。

### 1. L166 原文逐子句对照

依据 `docs/roadmap.md:166`（M8 任务清单第 166 行）：

> - [ ] 让 `check/list/show` 等只读命令复用已安装 gem 索引；为真实 Rails 规模冷/热/无变化运行建立性能对照，包含 Bundler + YJIT。

| 子句 | 原文 | 判定 |
| --- | --- | --- |
| (a) | 让 `check/list/show` 等只读命令复用已安装 gem 索引 | **字面满足**（见 §2） |
| (b) | 为真实 Rails 规模冷/热/无变化运行建立性能对照，包含 Bundler + YJIT | **字面满足**（见 §3；有限制披露，见 §4） |

### 2. 子句 (a) 判定：字面满足

**判定**：字面满足。`check/list/show` 等只读命令已复用已安装 gem 索引（`InstalledIndex`）进入生产判定路径。

**索引进入生产判定路径的具体位置**（代码实读，行号以当前工作树为准）：

| 位置 | 代码 | 生产作用 |
| --- | --- | --- |
| `src/celerite/installed_index.cr:86-117` | `def self.load(roots : Enumerable(String)) : InstalledIndex` | 从 `specifications/*.gemspec` 与 `specifications/default/*.gemspec` 加载已安装 gem 索引条目（`Entry` 含 name/version/platform/full_name/spec_path/gem_dir/default_gem）。 |
| `src/celerite/installed_index.cr:128-133` | `def find_full_name(full_name : String) : Entry?` | 按精确 `full_name` 查找非默认 spec；生产路径用它避免 `find(name)` 在多版本/多平台下的偏好漂移。 |
| `src/celerite/installed_index.cr:145-152` | `def default_gem(name : String) : Entry?` | 查找默认 gem 条目。 |
| `src/celerite/cli/commands_surface.cr:1905-1921` | `installed_index` / `installed_index(roots)` | 以规范化 roots + ENV 签名（含 `GEM_HOME/GEM_PATH/HOME/USERPROFILE`，见 `:1890-1902`）缓存单进程索引；生产命令复用该索引。 |
| `src/celerite/cli/commands_surface.cr:1925-1927` | `installed_non_default_index_entry` 调用 `installed_index(roots).find_full_name(spec.full_name)` | 非默认已安装 spec 的生产索引查找入口。 |
| `src/celerite/cli/commands_surface.cr:1740-1742` | `if entry = installed_non_default_index_entry(...) ; return installed_index_gem_dir(entry)` | `installed_gem_dir` 生产判定：bundle-only roots 优先命中索引后直接返回 gem 目录。 |
| `src/celerite/cli/commands_surface.cr:1784-1786` | 同上，system fallback 分支 | 系统 gem fallback 场景下命中索引后直接返回。 |
| `src/celerite/cli/commands_surface.cr:1806-1815` | `if entry = installed_index.default_gem(spec.name) ... return entry.gem_dir` | 默认 gem 已安装判定走磁盘索引，无需 Ruby 进程。 |
| `src/celerite/cli/commands.cr:1990-2001` | `lookup_default_gem` 中 `installed_index.default_gem(name)` | `show/info` 默认 gem 查找的生产路径优先消费索引。 |
| `src/celerite/cli/commands.cr:2732-2735` | `default_gem?` 中 `installed_index.default_gem(name)` | `show/info` “Default Gem: yes” 判定的生产路径优先消费索引。 |

**边界声明（必须）**：**「复用索引」≠「整命令零 Ruby spawn」；后者是审计加严，不是 L166 字面要求。** L166 子句 (a) 要求“复用已安装 gem 索引”；task-357 whole-command matrix 已实测 plain+complete-bundle-path `list` 可 `0/0`，而 `check/show/info` 多数场景仍有 bridge spawn（见 `docs/compat-evidence/2026-12-02.md` task-357 节与本审计前文）。整命令零 spawn 属于审计加严与产品性能缺口跟踪，不构成 L166 字面不满足的理由；L168 的“无变化 lock/install 的 Ruby 启动次数为零”另有范围限定（见 §4、§5）。

### 3. 子句 (b) 判定：字面满足

**判定**：字面满足。已为真实 Rails 规模冷/热/无变化运行建立性能对照，包含 Bundler + YJIT。

**证据**（run `46813624406`，workflow `M8 Rails final benchmark`，status `completed` / conclusion `success`，artifact `.tmp-ci-full353/m8-rails-final-46813624406-1-c1c6f8f31fdbd146a7ff54228b3b9b2efdaa5694/`；validator `ok=true, sample_count=72, errors=[]`；`summary.json` `matrix_mode=full, validated_sample_count=60, units=12`；manifest 记录 `warmup=1, runs=5`）：

- **tier 语义**：`script/bench_m8.rb:946-947` 定义 `command_for`：`when "cold", "noop", "install" then ["install"]`；`when "hot" then ["check"]`。即 cold = 全新安装 `install`（每轮独立工作树）、hot = `check`（先 seed）、noop = 无变化 `install`（先 seed 后重复 install）。矩阵定义见 `docs/roadmap-evidence/M8-rails-final-plan.md:24`（主矩阵表头：side / Ruby 模式 / cold / hot / noop / 含义，2 侧 × 3 档 × 2 Ruby 模式 = 12 单元）。
- **规模与样本**：12 units × n=5 = 60 measured samples；另有 warmup=1/单元（12 warmup）；validator 合计 `sample_count=72`，`ok=true`。72/72 `exit_status=0`、`timed_out=false`、`collector_complete=true`、`missing_metrics=[]`。
- **包含 Bundler + YJIT**：12 单元覆盖 bundle/celerite × off/on × cold/hot/noop；manifest YJIT probes off `compiled=true/enabled=false`、on `compiled=true/enabled=true`；Ruby 4.0.6 +YJIT，Bundler 4.0.24，Crystal 1.22.1，Ubuntu 24.04.5。
- **`:168` 报告字段对应（summary.json）**：`docs/roadmap.md:168` 要求“基准报告包含 wall/CPU/RSS、RPC 和 I/O，而不只是加速倍数”。对应 `summary.json` 单元 `metrics` 字段如下：

| `:168` 要求 | `summary.json` 字段（每样本统计含 median/mean/min/max；bundle RPC 为 `N/A`） |
| --- | --- |
| wall | `wall_s` |
| CPU | `root_cpu_user_s`、`root_cpu_system_s`、`tree_cpu_user_s`、`tree_cpu_system_s` |
| RSS | `root_rss_peak_kb`、`tree_rss_peak_kb` |
| RPC | `rpc_procs`、`rpc_count`、`rpc_req_bytes`、`rpc_resp_bytes` |
| I/O | `tree_io_read_bytes`、`root_io_read_bytes`、`tree_io_write_bytes`、`root_io_write_bytes`、`tree_io_syscr`、`root_io_syscr`、`tree_io_syscw`、`root_io_syscw` |

关键实测（median）：`celerite/off/hot` rpc_procs=1, rpc_count=2；`celerite/off/noop` rpc_procs=1, rpc_count=71；`celerite/on/hot` rpc_procs=1, rpc_count=2；`celerite/on/noop` rpc_procs=1, rpc_count=71；bundle 侧各 tier RPC 为 `N/A`。

### 4. 限制披露（必须）

- bench 未启用 `CELERITE_FAST_PATH`/`CELERITE_EVAL_CACHE`。manifest `environment_keys` 包含 `HOME, USERPROFILE, BUNDLE_PATH, BUNDLE_APP_CONFIG, TMPDIR, TMP, TEMP, BUNDLE_JOBS, RUBYOPT, RUBY_YJIT_ENABLE, LC_ALL, CELERITE_BRIDGE_STATS, CELERITE_PROFILE_BUNDLER_VERSION, CELERITE_BRIDGE_SERVER, CELERITE_REFERENCE_BUNDLER_LIB`，**不包含** `CELERITE_FAST_PATH`、`CELERITE_EVAL_CACHE`。
- noop celerite procs=1 rpc=71、hot celerite procs=1 rpc=2、bundle 侧 RPC=N/A（见 §3 实测）。因此本 run **不能**证明 `docs/roadmap.md:168` 的“无变化 lock/install 的 Ruby 启动次数为零”，也**不得**据此宣称 M8 完成。
- 本 run 的 parity 范围为 lock SHA + normalized stdout + normalized gemspec manifest/count + exit status；**不含 stderr parity**（celerite 侧在 `CELERITE_BRIDGE_STATS` 开启时输出 `bridge: ...` 行）。

### 5. blocker 对账表

| blocker | 是否路标明文 | 依据 |
| --- | --- | --- |
| #1 benchmark closure | 路标明文 | `docs/roadmap.md:166` 子句 (b) 要求“为真实 Rails 规模冷/热/无变化运行建立性能对照，包含 Bundler + YJIT”；`docs/roadmap.md:168` 要求基准报告包含 wall/CPU/RSS、RPC 和 I/O。run 46813624406 提供了该对照与报告字段（§3）。 |
| #2.a 整命令 spawn 矩阵（check/show/info/list 整命令 procs/RPC） | 审计加严 | `docs/roadmap.md:166` 子句 (a) 仅要求“复用已安装 gem 索引”，未要求整命令零 spawn；`docs/roadmap.md:168` 的“无变化 lock/install 的 Ruby 启动次数为零”明确限定于 lock/install，不是 check/list/show 的字面门槛。 |
| #2.b 三 ENV 键缓存失效（`GEM_PATH`/`HOME`/`USERPROFILE`） | 已勾 `:162` 的强化，非 L166 门槛 | `docs/roadmap.md:162` 已勾选，要求“任一输入变化必须使缓存失效，不使用内容哈希代替完整环境指纹”；逐键可观察断言是对 `:162` 的强化证据，非 L166 字面新增门槛。 |
| #2.c list/show/info 各自三档复核 | 审计加严 | `docs/roadmap.md:166` 子句 (b) 要求“真实 Rails 规模冷/热/无变化运行建立性能对照”，未点名要求 list/show/info 各自入 cold/hot/noop 对照；将只读命令逐一纳入 Rails 规模三档是审计加严。 |

### 6. 本轮裁定

**本轮裁定：不勾选 `docs/roadmap.md:166`。**

理由：子句 (a) 与子句 (b) 按字面均有证据支撑，但子句 (b) 尚有解释性缺口——run 46813624406 的 Rails 规模 cold/hot/noop 对照以 `install`/`check` tier 覆盖性能对照，花名册未覆盖 `list/show/info` 各自的 Rails 规模三档复核；该缺口已排入 task-363 补强。勾选留待 task-363 证据回收后由首辅裁定。本裁定不改变 `docs/roadmap.md:161`/`:165`/`:166` 的未勾状态，不得据此宣称 M8 完成。

---

## task-363：L166 子句 (b) 只读命令 Rails 规模 harness 与无变化 install 零 Ruby 探针（2026-12-02）

### 结论
- **未证明「无变化 install/lock 零 Ruby」**，故本轮**不勾选** `docs/roadmap.md:166`（也不动 `:161`/`:165`）。
- 交付 `script/bench_m8_readonly.rb`（可复现 harness，未在 Linux/CI 实测）+ 本机实测记录 + 一处待查事项（桥进程 `GEM_HOME` 注入，未修）。

### 实测摘要（Windows 本机，Rails 8.0.2 / 64 gems / 单平台锁）
| 命令 | env | exit | bridge 原始行 |
| --- | --- | ---: | --- |
| `celerite install` ×2 | 默认 | 17 | `procs=1 rpc=4 req_bytes=781 resp_bytes=3411` |
| `celerite install` ×2 | `CELERITE_FAST_PATH=1 CELERITE_EVAL_CACHE=1` | 17 | #1 `procs=1 rpc=4`；#2 `procs=1 rpc=3 req_bytes=589 resp_bytes=1622` |
| `celerite lock` ×2 | 默认 | 17 | `procs=1 rpc=2 req_bytes=272 resp_bytes=3269` |
| `celerite lock` ×2 | 同上 fast-path env | 17 | `procs=1 rpc=1 req_bytes=80 resp_bytes=1480` |
| `celerite list` ×2 | 默认 | 0 | `procs=1 rpc=1 req_bytes=80 resp_bytes=1723` |
| `celerite check` ×2 | 默认 | 0 | `procs=1 rpc=2 req_bytes=272 resp_bytes=3512` |

- 四组 install/lock 均 exit 17（本机 TLS 证书校验失败 / `WSARecv` 超时），未拿到成功样本。
- fast-path 显式 debug：`fast-path: install miss (checksums)`，即 `LockFastPath.trusted_attempt` 的 `checksums` 门控回退到 Ruby 路径；`lock` 同门序为**推断**（未单独 debug）。
- 因 Ruby 路径失败未写入 install certificate，第二次 fast-path 仍 miss，`procs` 恒为 1。

### 交付物
1. `script/bench_m8_readonly.rb`（新增；`ruby -c` 通过）：`--celerite/--bundle/--tier check|list|show/--gem/--runs/--yjit/--work/--json`；复用 `BenchM8::LinuxCollector`（`linux-proc-tree+gnu-time`），无采集器时 CPU/RSS=null 且 `collector="unavailable"`；JSON 含 wall/CPU/RSS/rpc_procs/rpc_count/rpc_req_bytes/rpc_resp_bytes/exit/stdout 归一化一致性。
2. `docs/compat-evidence/2026-12-02.md` 追加 task-363 小节（本文对应摘要，详见该节 §3–§4）。

### 可复现命令（Linux/CI，warm work tree，本轮未跑）
```
ruby script/bench_m8_readonly.rb --celerite bin/celerite --tier check --runs 3 --work .tmp-m8-readonly
ruby script/bench_m8_readonly.rb --celerite bin/celerite --tier list  --runs 3 --work .tmp-m8-readonly
ruby script/bench_m8_readonly.rb --celerite bin/celerite --tier show --gem thor --runs 3 --work .tmp-m8-readonly
ruby script/bench_m8_readonly.rb --bundle --tier check --runs 3 --work .tmp-m8-readonly
```
**未在 Linux/CI 实测，不得据此下性能结论。**

### 待查事项（本轮不修）
- 本机 `bin/celerite.exe` spawn 的桥子进程 env 被注入 `GEM_HOME=<隔离 HOME>/.local/share/gem/ruby/4.0.0`（探针已清空该变量；同 env 直跑 `ruby` 不含）。源码 `src/**`、`assets/bridge/server.rb` 无赋值点；`server.rb:293` 仅读取。未定位注入点。影响：默认路径以空用户 gem dir 判「未安装」，`--local` 直接 exit 7；显式 `GEM_HOME=GEM_PATH=<系统 gem dir>` 可绕过（本轮实测如此，已标注偏离 bench env）。

### 门禁
| 门禁 | 退出码 |
| --- | ---: |
| `ruby -c script/bench_m8_readonly.rb` | 0 |
| `crystal tool format --check src spec` | 0 |
| `git diff --check` | 0 |
| `git diff --cached --check` | 0 |
| `ruby script/compat-claims-index --check` | 0 |

### 未验证项与风险
- 未跑 Linux/CI 的 `check/list/show` Rails 规模矩阵；harness 未实测。
- fast-path `lock` 的 miss 门控为推断；`install` 的 `checksums` 门控有 debug 实证。
- 本机 `bundle _4.0.24_ install` 曾写入系统 gem 目录（`C:\Ruby40-x64\lib\ruby\gems\4.0.0`，新增 2 个 gem），超出 `.tmp-task363`。
- `docs/roadmap.md:166` 未勾选；子句 (b) 的 Rails 规模实测仍缺 CI 证据。

## task-374 事实补记：5-tier full matrix 46933131088（2026-12-02）

- 仅追加事实，**不改变本审计既有结论**，不改变 `docs/roadmap.md:166` 未勾状态。
- run `46933131088`（baseline `26ea25e4c0192e4977efe92862e80862cfa223d7`，`m8-rails-final.yml` full）completed/success：validator `ok=true, sample_count=120, errors=[]`；summary matrix_mode=full、validated_sample_count=100、20 units（cold/hot/noop/list/show × off/on，measured n=5）；120/120 exit 0；collector_complete 120/120、collector_exact 92/120、missed_descendants max 18（lower-bound 披露）。
- 与本审计前文已记录的 noop/hot RPC 实测一致：celerite noop/install 中位仍 `rpc_procs=1, rpc_count=71`，hot `1/2`，list `1/1`，show `1/2`。故 `docs/roadmap.md:168` 的“无变化 lock/install 的 Ruby 启动次数为零”**仍未被证明**；L166 子句 (b) / L168 验收口径待首辅裁定。

## task-376 L166 勾选裁定（HEAD ad3fce5）

> 本节记录首辅对 L166 的勾选裁定并执行：`docs/roadmap.md:166` 由 `- [ ]` 改为 `- [x]`，该行其余文字未改、未追加内联注。本节同时记录全部限制，不改变 `:168` 的未满足事实，不表示 M8 完成。

### 1. 裁定依据

- `docs/roadmap.md:166` 两个子句按字面均有证据：子句 (a)「让 `check/list/show` 等只读命令复用已安装 gem 索引」由索引优先判定路径与 spec 覆盖（§2）；子句 (b)「为真实 Rails 规模冷/热/无变化运行建立性能对照，包含 Bundler + YJIT」由 run `46933131088` 的 5-tier full matrix 覆盖（§3）。
- `docs/roadmap.md:168` 是 M8 整体验收段（与 M7 的 `docs/roadmap.md:153` 同构），不构成 `:166` 单行勾选的字面前提；本轮不改 `:168` 任何字符。
- `docs/roadmap.md:5` 明确「`[x]` 只表示已有实现或场景证据，不表示整个里程碑达到完整产品验收」；故勾选 `:166` 不等于 M8 完成，也不等于 `:168` 满足。
- 先例：`docs/roadmap.md:164` 已勾选，而 `:168`「无变化 lock/install 的 Ruby 启动次数为零」至今未满足；「单行勾选 + 整体验收未满足」在本路标中已有先例。

### 2. 子句 (a) 证据锚点

- 调用点：`src/celerite/cli/commands.cr:1730`（`check`）、`:1898`（`list`）、`:2162`（`show`）均以 `installed_spec_dir?` 判定已安装。
- 判定入口：`src/celerite/cli/commands_surface.cr:1697-1698` 的 `installed_spec_dir?` → `installed_gem_dir`。
- 索引优先：`src/celerite/cli/commands_surface.cr:1740-1743`（非默认 bundle spec 命中 `installed_non_default_index_entry`）、`:1782-1786`（system roots 非默认命中）、`:1806-1809`（默认 gem 命中 `installed_index.default_gem` 且版本/平台匹配）。
- 索引缓存键：`src/celerite/cli/commands_surface.cr:1905-1918`，签名同时包含 roots 与 `system_gem_environment_signature`，变化即重建。
- 回归 spec：`spec/m8_installed_index_spec.cr:336-363`、`:399-425`、`:550-562`、`:582-614`。

### 3. 子句 (b) 证据

- run `46933131088`（baseline `26ea25e4c0192e4977efe92862e80862cfa223d7`，`m8-rails-final.yml` full，completed/success）：validator `ok=true`、`sample_count=120`、`validated_sample_count=100`、`errors=[]`；20 units（bundle/celerite × YJIT off/on × cold/hot/noop/list/show）× measured n=5；120/120 exit 0；10 对 measured cold parity（lock/normalized stdout/gemspec/exit）全一致。
- tier 语义：cold=`install`、hot=`check`、noop=无变化 `install`；`list`/`show` 为 task-365/370 新增 tier。
- 证据落盘：`docs/compat-evidence/2026-12-02.md` task-374 节；claim 侧 `C-M8-1-034` 状态保持 `已实现`。

### 4. 限制清单（11 条）

1. **`:168` 未满足**：本 matrix 的 celerite noop/install 中位仍 `procs=1, rpc=71`，hot `1/2`，list `1/1`，show `1/2`；「无变化 lock/install 的 Ruby 启动次数为零」不成立。
2. **bench 未启 fast path**：manifest 的 15 个 `environment_keys` 不含 `CELERITE_FAST_PATH`/`CELERITE_EVAL_CACHE`；`src/celerite/fast_path_store.cr:206-207`、`src/celerite/lock_fast_path.cr:88-90`、`src/celerite/install_fast_path.cr:178` 均要求这些开关，故 noop 档不能证明快路径零 Ruby。
3. **矩阵是 bridge 环境**：workflow `:79-84` 暴露 `CELERITE_BRIDGE_SERVER`/`CELERITE_REFERENCE_BUNDLER_LIB`，`script/bench_m8.rb:990-992` 把它们透传给子进程；结果不是「无桥」环境。
4. **索引复用按路径而非按命令**：`check`/`list`/`show` 仍先走 `validate_runtime!`/`lock_ruby_unlock_kind` 等运行时判定再查索引；`docs/compat-claims/M8-batch-bridge.md:183` 明写「不是只读命令零 spawn」。
5. **fixture 是 64-gem 依赖闭包而非 Rails 应用骨架**：`docs/roadmap-evidence/M8-rails-bench.md:19-21`。
6. **cold 是回归而非加速**：celerite cold 139.080s vs bundle cold 13.630s（约 10.2×）；CPU 140.89s vs 38.07s；RSS 529512KB vs 799404KB；IO syscr 450696 vs 311337。
7. **YJIT 只作用于 Ruby 子进程，且 on 并非一致更快**：hot 档 bundle on 0.368s / off 0.203s、celerite on 0.164s / off 0.143s；only cold 小幅变化，不得表述为 YJIT 一致加速。
8. **进程数是下界**：`collector_exact=true` 92/120、`missed_descendants` max 18；不得当作 exact 覆盖。
9. **parity 是归一化的**：stdout 排序/折叠进度点，stderr 不比较；不是逐字节一致。
10. **`list`/`show` 是新增 tier**：不替代 cold/hot/noop 三档；`info` 未进入矩阵。
11. **证据绑定 baseline `26ea25e`**：`26ea25e→ad3fce5` 的唯一 `src/` 变更是 `src/celerite/plan_cache.cr` 头部注释（3 增 2 删，纯注释，无逻辑变化）；严格精确提交门禁仍需在 `ad3fce5` 上重跑 full。

### 5. 结论

`docs/roadmap.md:166` 已按字面口径勾选（`- [x]`）；`docs/roadmap.md:168` 未满足；M8 未完成。本轮未勾 `docs/roadmap.md:161`/`:165`，未改 `:168` 验收段。
