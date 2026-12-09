# M9 / L183 CI benchmark performance gate wiring (task-669)

- 日期: 2026-12-09
- 基线提交(起点): `9af825c`
- 分支: `feat/m9-s5d-validate-metadata`

## 目标

把 M9 bench 的性能门禁接入 CI（`m9-bench.yml`），并明确跨平台比较策略：Windows 基线下，Ubuntu/macOS 不伪造 wall 对比，而是显式 `SKIP (cross-platform)`。

## 接线内容

- `.github/workflows/m9-bench.yml`
  - `ubuntu-latest / Ruby 4.0`：`ruby script/bench_m9.rb --runs 3 --artifact-dir .tmp-m9bench --require-measured wall_s,cpu_total_s,rss_peak_kb`；保留 `--evaluate <latest>`；新增 gate 步骤 `--gate docs/roadmap-evidence/bench/m9-gate-baseline.json --report <latest> --gate-skip-wall`（`if: always()`，无 report 时显式失败）。
  - `macos-14 / Ruby 4.0 (dispatch only)`：同上两步+gate；runner 固定 `macos-14`（文档化镜像代际）并加 `timeout-minutes: 30`；artifact 名统一为 `m9-bench-macos-14-ruby-4.0`（与 job 一致）。
- `script/bench_m9.rb`（task-668/669 接口落地，已在工作树，已审读）
  - `gate_rule_results` / `run_gate` 支持 `skip_wall:`；`gate_skip_wall_rule` 输出 `gate wall: SKIP (cross-platform)`（显式跳过，不伪造比较）。
  - `run_saved_gate` 支持 `--gate ... --report <saved.json>` 对已产出工件 gating（不重跑 bench）。
  - CLI：`--report` 必须配合 `--gate`（否则 stderr 报错并 exit 1）；fresh-run 路径强制 `--require-measured` 语义（缺 required measured metric 则 FAIL）。
- `spec/m9_bench_gate_spec.cr`：覆盖 saved-report gate、`--report` 无 `--gate` 拒绝、`--gate-skip-wall` SKIP 行/端到端语义、fresh-run require-measured 相关契约（本地 11 examples）。

## 跨平台策略（已声明）

- 基线文件：`docs/roadmap-evidence/bench/m9-gate-baseline.json`（Windows x64-mingw-ucrt 单机 3-run 基线）。
- Ubuntu/macOS：`contract` / `wall` / `resources` 三条均以 `gate <rule>: SKIP (cross-platform: report <p> vs baseline <p>)` 可见跳过（详见下节「首跑复盘」）；`no_change` / `coverage` 仍强制执行。
- 默认容差（脚本内默认）：wall `1.15x`、rss `1.25x`、io `1.25x`（跨平台跳过时不使用）。
- 未声明/未验证：Ubuntu/macOS 上 wall/资源绝对值与 Windows 基线可比（本次明确不比较）。

## 首跑复盘（run `48264034209`，head `3af509c`，conclusion failure）

- job `ubuntu-latest / Ruby 4.0` = `148164778744` failure；`macos-14 / Ruby 4.0 (dispatch only)` = `148164781644` skipped。
- `evaluate: PASS (... passed=89 known_gap=25 failed=0 unexpected_pass=0 unmeasured=0)`。
- `gate contract: FAIL known_gap 0 -> 25 (S1.S1.io_read_measured … S8.S8.nochange_write_lower_bound)`：Linux 上 io/rss 采集器能力缺口比 Windows 基线多 25 条，`known_gap` 计数是平台能力函数，不是回归。
- `gate no_change: PASS S5d 0.0506s <= S4 0.2019s (0.251x); S5l 0.0507s <= S1 0.2019s (0.251x)`。
- `gate resources: FAIL S2.read_bytes missing but not declared unmeasured; … S3.rss_peak_kb 40348.0 vs baseline 30540.0 (1.321x > 1.25x); S6.write_bytes 1052672.0 vs baseline 338737.0 (3.108x > 1.25x)`：不同平台的 RSS 与 IO 中位数本就不可比。
- `gate: FAIL (22 violations)` → exit 1。判定：**不是产品回归**，是 Windows 基线对 Linux 报告的跨平台假红；`--gate-skip-wall` 只跳 wall，未处理 contract 的 known_gap 计数与 resources 的 rss/io 中位数。
- 同 run 另一警告：`No files were found with the provided path: .tmp-m9bench/`（artifact 步骤在 gate 失败后取不到目录）。

## 修正：`--gate-cross-platform`

- `script/bench_m9.rb`：`gate_rule_results(..., cross_platform: false)`；`cross_platform: true` 时只强制 `no_change` + `coverage`，其余三条返回 `gate_skip_rule(name, reason)`（`"pass" => true, "skipped" => true, "detail" => "SKIP (cross-platform: report <p> vs baseline <p>)"`）。`gate_platform(document)` 读 `host.platform`（Hash 判型，未知回 `"unknown"`）。`run_gate` / `run_saved_gate` 增 `cross_platform:` 形参，CLI 增 `--gate-cross-platform` 并可与之组合。末行改 `gate: PASS|FAIL (N violations, M skipped rules)`。
- `.github/workflows/m9-bench.yml`：两腿 gate 步骤由 `--gate-skip-wall` 改为 `--gate-cross-platform`。
- `spec/m9_bench_gate_spec.cr`：新增「skips platform-dependent rules under --gate-cross-platform」（report `x86_64-linux` vs baseline `x64-mingw-ucrt`、known_gap +2、S1 wall 9.0 → contract/wall/resources 均 skipped 且 detail 点名两侧平台，no_change/coverage 仍 pass 且无 `skipped` 键）。

## 已知限制

- macOS leg 为 `workflow_dispatch` only（按 task-640 约束）；本次未把它改为自动触发。
- macOS 证据的 runner 可用性/调度缺口按 task-640 记录处理；本次仅修正接线与可见性。
- 基线为 Windows 单机 3-run 产物；跨平台只比较平台无关不变量。真正的性能回归比较需要按平台各自版本化基线（本次不引入）。
- 修正后尚未有新的 CI run 记录；下一次 push 后回填。

## 本地验证（原文关键行）

```text
$ ruby -c script/bench_m9.rb
Syntax OK
```

```text
$ crystal spec spec/m9_bench_gate_spec.cr
............
Finished in 34.77 seconds
12 examples, 0 failures, 0 errors, 0 pending
```

```text
$ crystal tool format --check src spec
(exit 0, no output)
```

```text
$ ruby script/compat-claims-index --check
compat-claims: 320 claims, index up to date
```

```text
$ git diff --check -- . ':(exclude)docs/roadmap-evidence/bench/m9-gate-baseline.json'
(exit 0, no output)
```

```text
$ ruby script/bench_m9.rb --gate docs/roadmap-evidence/bench/m9-gate-baseline.json --report <tmp-copy-of-baseline> --gate-skip-wall
gate contract: PASS satisfied; failed 0 <= 0; known_gap 0 <= 0
gate no_change: PASS S5d 0.2134s <= S4 1.3563s (0.157x); S5l 0.1439s <= S1 0.9767s (0.147x)
gate wall: SKIP (cross-platform)
gate resources: PASS all 48 measurements within rss 1.25x / io 1.25x baseline; skipped 0 declared-unmeasured
gate coverage: PASS all 16 baseline scenarios present
gate: PASS (0 violations)
EXIT:0
```

```text
$ ruby script/bench_m9.rb --report <tmp-copy-of-baseline>
--report requires --gate (a saved report needs a baseline to compare against)
EXIT:1
```

## run `48267652239`（head `7eeb190`，`--gate-cross-platform` 首验）

- gate 步骤全绿（`ubuntu-latest / Ruby 4.0`）：`gate contract: SKIP (cross-platform: report x86_64-linux vs baseline x64-mingw-ucrt)`、`gate no_change: PASS S5d 0.1011s <= S4 0.2531s (0.399x); S5l 0.0507s <= S1 0.3022s (0.168x)`、`gate wall: SKIP (...)`、`gate resources: SKIP (...)`、`gate coverage: PASS all 16 baseline scenarios present`、`gate: PASS (0 violations, 3 skipped rules)`、`evaluate: PASS (... passed=94 known_gap=20 failed=0 unexpected_pass=0 unmeasured=0)`。
- 但 job 仍 failure，失败步骤是 `Run M9 bench contract`：`evaluate: FAIL missing required measured metrics: cpu_total_s`（workflow exit 1）。
- 根因：`cpu_total_s` 只有 macOS ps 采样器会产出（`script/bench_m9.rb:735`），Linux/Win32 采集器只报告 `cpu_user_s`/`cpu_system_s` 拆分（`script/bench_m9.rb:616-617`）。日志证明 CPU 实际已测到（`S1 ... 0.210 0.040`、`S5d ... 0.040 0.010`），是 `--require-measured` 键名选错，不是缺失。
- 修正：两腿（ubuntu 与 macOS）`--require-measured` 由 `wall_s,cpu_total_s,rss_peak_kb` 改为 `wall_s,cpu_user_s,cpu_system_s,rss_peak_kb`，并在 workflow 注释中写明 macOS-only 的 `cpu_total_s` 语义。
- 附注：该 run 的 artifact 警告 `No files were found with the provided path: .tmp-m9bench/` 仍存在（evaluate/gate 步骤能读到同一路径的报告），属 upload 步骤的路径解析问题，待下一次 run 复核。

## task-673：Windows 同平台全门禁

- `.github/workflows/m9-bench.yml`：matrix 增加 `windows-latest`（与 `ubuntu-latest` 并行）。Windows leg 对 Windows 采集的基线执行**完整** gate（contract/no_change/wall/resources/coverage 全部强制，无 `--gate-cross-platform`）；Ubuntu leg 维持跨平台策略（仅 no_change/coverage 强制，其余 SKIP 并点名两侧平台）。macOS 仍 dispatch-only。
- 理由：基线 `docs/roadmap-evidence/bench/m9-gate-baseline.json` 为 Windows x64-mingw-ucrt 3-run 产物；同平台 Windows CI 可给出平台相关规则（wall/resources/contract known_gap）的真实证据，补 L168/L183 “缺 CI/同平台证据” 的一部分；跨平台数值比较仍不伪造。
- `--require-measured` 仍为 `wall_s,cpu_user_s,cpu_system_s,rss_peak_kb`：Win32/Linux 采集器报告 user/system 拆分；macOS ps 采集器报告 `cpu_total_s`（macOS leg 为 dispatch-only，若启用需单独确认指标键）。
- 未验证：本次 push 后的 Windows/Ubuntu 实跑结果待回填。

## CI run 结论

- run `48264034209`（head `3af509c`）：失败，原因见「首跑复盘」；已用 `--gate-cross-platform` 修正。
- run `48267652239`（head `7eeb190`）：gate 转绿，但 contract 步骤因 macOS-only 的 `cpu_total_s` 要求失败；已改 `--require-measured` 列表。
- run `48269909825`（head `06ac8f1`）：success（ubuntu gate PASS + 跨平台 SKIP 可见）。
- task-673（Windows 同平台 gate）run 待 push 后回填。
# task-673 Windows leg：补 DevKit PATH（S6 原生扩展编译失败）
- 现象：run `48273097427`（head `b90a1f1`）windows-latest / Ruby 4.0 failure，ubuntu success，macos skipped。日志：S6/S6d 的 `native-two` 编译 `make ... Error 127` / `command not found`，fixture seed install 抛 `Gem::Ext::BuildError`，导致 S6/S6d 七条断言 unmeasured/failed，gate `contract.satisfied=false` + resources FAIL（10 violations）。
- 根因：windows-latest 上 setup-ruby 安装了 DevKit（`RI_DEVKIT=C:\hostedtoolcache\windows\Ruby\4.0.10\x64\msys64`），但 bash PATH 未包含 `.../ucrt64/bin` 与 `.../usr/bin`，make/gcc 不可见。
- 修复：在 Build 之前增加 `Expose Windows DevKit toolchain` 步骤（仅 windows-latest），将 `$RI_DEVKIT/ucrt64/bin:$RI_DEVKIT/usr/bin` 写入 `GITHUB_PATH` 并校验 `make/gcc` 存在。
- 验证：待本次 push 后 run 回填。
# task-674：Windows leg 回退（工具链不匹配，CI 保持绿）
- run `48274417415`（head `f017646`）windows leg 仍失败：DevKit step 已确认 `make`/`gcc` 在 PATH（`/c/hostedtoolcache/windows/Ruby/4.0.10/x64/msys64/usr/bin/make`、`.../ucrt64/bin/gcc`），但 mkmf 生成的 Makefile 仍以 exit 127 失败（`native_two-x64-mingw-ucrt.def` / `native_two.o` 目标）。说明 Makefile 内部调用的编译器/工具名与 DevKit 提供的命令不一致（RbConfig["CC"]/prefixed toolchain 问题），非 PATH 暴露可解。
- 处置：回退 matrix 为仅 `ubuntu-latest`，移除 Windows DevKit 步骤；保留注释说明尝试与阻塞。Ubuntu leg 在 run `48274417415` 上 success，跨平台策略仍有效。
- 结论：Windows 同平台 full gate 在 GitHub-hosted runner 上**未达成**（阻塞=工具链/RbConfig 不匹配）；本地 Windows 3-run 基线（`m9-gate-baseline.json`，git_head=`e09a734`）仍是唯一同平台数值证据。L168/L183 不因本次回退而宣称通过。

## task-675：bench artifact 上传缺口

- 现象：workflow run `48277993175` 的 GitHub Actions artifacts 为空（`gh api repos/ShiningRay/celerite/actions/runs/48277993175/artifacts` 返回空结果）；`gh run download 48277993175` 报 `no valid artifacts found to download`。
- 根因：bench 产物写入隐藏目录 `.tmp-m9bench/`，而 `actions/upload-artifact@v4` 默认不包含隐藏文件/目录（点号开头），导致上传步骤虽执行但不收集该目录内容。
- 改法：`.github/workflows/m9-bench.yml` 中 bench/evaluate/gate/upload 四处统一改为非隐藏目录 `m9-bench-out/`（`--artifact-dir m9-bench-out`、`ls -1t m9-bench-out/bench_m9_*.json`、`path: m9-bench-out/`），并将 upload 的 `if-no-files-found` 从 `warn` 改为 `error`（缺报告应硬失败，不许静默）；不启用 `include-hidden-files`。`.gitignore` 新增 `m9-bench-out/`。
- 结论：Linux/macOS bench 报告此前从未被 Actions 工件保存，离线复核无法进行；本次只修上传缺口，不宣称 Linux/macOS 性能证据已取得，variance/同平台门禁另议。

## task-684：同平台基线产出装具（--write-baseline + workflow_dispatch）

- 动机：④ 剩余缺口——Linux 同平台 gate 基线缺失。现有唯一入库基线 `docs/roadmap-evidence/bench/m9-gate-baseline.json` 是 Windows x64-mingw-ucrt 3-run 产物，Ubuntu leg 只能以 `--gate-cross-platform` 做跨平台比对（contract/wall/resources 只 SKIP）。缺一条能在 Linux runner 上产出同平台基线、供人工审阅入库的通道。
- `script/bench_m9.rb` 新增 `--write-baseline PATH`：一次普通 run 结束后把本次 report JSON 原样另存（host/assertions/scenarios 不裁剪）；写入后打印一行可 grep 的确认 `baseline: wrote <path> (<bytes> bytes, scenarios=<n>, git_head=<sha or "unknown">)`；与 `--evaluate`/`--gate`/`--report` 互斥，同时给出则 `warn "--write-baseline cannot be combined with --evaluate/--gate/--report"` 并 exit 1；父目录不存在时创建；写盘为 LF、无 BOM；`--help` 列出该选项。`gate_rule_results`/`gate_*_rule`/`normalize_compat_*` 行为没有任何改动。
- workflow（`.github/workflows/m9-bench.yml`）：`workflow_dispatch.inputs` 新增 `write_baseline`（boolean，default false，描述 “write a same-platform gate baseline instead of enforcing”）。为真时 bench 步骤追加 `--write-baseline m9-bench-out/m9-gate-baseline.json`，Evaluate/Gate 两步跳过，artifact 名改 `m9-bench-baseline-${{ matrix.os }}-ruby-${{ matrix.ruby }}`（仍上传 `m9-bench-out/`，无新增步骤）。push 事件下 `inputs.write_baseline` 为空、条件不成立，Evaluate/Gate 不会跳过，行为与改前完全一致（改动仅加 `inputs.write_baseline != true` 守卫、保留 `always()`，并保留 push 失败仍 evaluate 的既有语义）。
- 产出流程（后续 task，不在本次）：dispatch `write_baseline=true` → 下载 `m9-bench-baseline-*` artifact → 人工审阅 `m9-gate-baseline.json` → 提交到 `docs/roadmap-evidence/bench/` → 再把该腿 gate 从 `--gate-cross-platform` 切到同平台全量 gate。装具只产出，不改任何 gate 策略。
- 门禁（本地实测，HEAD 21c3be8 基线）：`ruby -c script/bench_m9.rb` → `Syntax OK`；`ruby script/compat-claims-index --check` → `compat-claims: 320 claims, index up to date`；`crystal tool format --check src spec` → 空（exit 0）；`git diff --check` → 空；`ruby -ryaml -e "YAML.load_file('.github/workflows/m9-bench.yml'); puts 'yaml ok'"` → `yaml ok`；`crystal spec spec/m9_bench_harness_spec.cr spec/m9_bench_gate_spec.cr spec/m9_bench_collector_spec.cr` → `60 examples, 0 failures, 0 errors, 0 pending`（58 + 新增 2）。
- red/green：新 spec 拷到父提交干净导出（C:\Temp\t684-parent，git archive 21c3be8）跑 `spec/m9_bench_gate_spec.cr` → `14 examples, 2 failures, 0 errors, 0 pending`，两条失败正是新增的两例（与 `--gate` 互斥、help + 与 `--report` 互斥），证明其保护的是新行为而非既有路径。
- 覆盖说明与未验证项：新增 spec 只覆盖互斥拒绝与帮助文本，未覆盖真实写盘路径——spec 框架通过 `ruby -r ./script/bench_m9.rb -e` 机制本可以跑 bench，但避免为绿而假跑（禁跑 bench 全量），真实 `--write-baseline` 写盘回路（报告落盘内容等于本次 report、确认行）未被 spec 断言；本地以构造的 report 数据实测了写入语义（LF、无 BOM、父目录创建），但那不是 bench 全量运行。Linux 上真实 dispatch（`write_baseline=true`）未触发、未验证；macOS leg 未接该开关，dispatch 为真时 macOS 仍走旧 evaluate/gate，属已知未覆盖项。
- 明确边界：本轮未产出任何基线文件，未改 gate 策略，不宣称 L168/L183 通过，未验证 Linux 真实运行。

## task-685：Linux gate 基线入库 + 显式基线 dispatch 输入

- 来源：workflow_dispatch run `48302174537`（head `5842041`，dispatch 输入 `write_baseline=true`，由 task-684 装具产出），artifact 下载到 `C:\Temp\t684-art\m9-gate-baseline.json` 后逐字节复制入库为 `docs/roadmap-evidence/bench/m9-gate-baseline-linux.json`（未改写、未重排、无 BOM；git 侧 `* -text`，仓内保持 LF 原样，`git ls-files --eol` 应显示 `i/lf w/lf`）。
- 文件指纹（复制后复核，源文件与入库文件一致）：`398392` bytes，sha256 `C1DE686C64522424D33BF5937E9960B4E3F2928647D4D704D765939B09210296`，0 CR、无 BOM。
- host 关键字段：`platform=x86_64-linux`、`ruby=4.0.10`、`runs=3`、`sample_ms=50`、`bundler_ref=4.0.24`、`collector=linux-proc-sampling`、`collector_status=ok`、`git_head=5842041b1712a5d397dd1131fe4a6d1d67ac67eb`；16 场景全 measured（`S1,S2,S3,S4,S5,S5d,S5f,S5l,S5lf,S5p,S5s,S5a,S6,S6d,S7,S8`），`passed=true`、`contract.satisfied=true`、`unmeasured=0`；`generated_at=2026-12-09T12:30:47Z`、`format=celerite.bench-m9/1`。
- known_gap 口径（20 条全列，按 `name`/`reason`）：`S*.io_read_measured` 16 条（`reason=byte-level IO counters unavailable: read_bytes`，S1–S6d、S5l、S5lf、S5p、S5s、S5a、S7、S8 各 1）；`S5l.zero_ruby_processes`、`S5lf.zero_ruby_processes` 2 条（`reason=resource metric unavailable: ruby_process_count`）；`S7.cpu_measured` 1 条（`reason=CPU split unavailable: read_bytes, cpu_user_s, cpu_system_s, rss_peak_kb`，GNU time 拆分缺项时把四项一并记入该 reason）；`S7.rss_measured` 1 条（`reason=resource metric unavailable: rss_peak_kb`）。reason 文本按 bench 采集器实际输出原样归类，未做合并或改写。
- 本轮改动两处（push 路径策略**未改**）：① 把上述 Linux 基线逐字节入库，文件名加 `-linux` 后缀，与既有 Windows 基线 `docs/roadmap-evidence/bench/m9-gate-baseline.json` 并存；② `.github/workflows/m9-bench.yml` 的 `workflow_dispatch.inputs` 新增 `gate_against`（`type: string`、`required: false`），Gate 步骤之后新增 “Gate against explicit baseline” 步骤（`if: ${{ inputs.gate_against != '' }}`），取同现有 Evaluate/Gate 的 `ls -1t m9-bench-out/bench_m9_*.json | head -n 1` 最新报告，以现有 Gate 写法同参数顺序执行 `ruby script/bench_m9.rb --gate "${{ inputs.gate_against }}" --report "$report"`（不带 `--gate-cross-platform`，显式基线按给定路径全量 enforce），并打印 `explicit gate: <baseline path>`。push 触发时该 input 为空、此步跳过，既有 Evaluate/Gate（ubuntu 仍 `--gate-cross-platform` 对 Windows 基线）行为在 push 下完全不变。
- 未验证项：尚未用该 Linux 基线跑过同平台全量 gate（需另开 dispatch 传 `gate_against` 才能实测，禁跑 bench 之下未在此验证）；未改 gate 规则（容差、skip 策略、contract 均未动）；不宣称 L168/L183 通过（基线入库不等于门禁已在 Linux 上绿跑）。

## task-686：push 策略切换为 Linux 同平台全 gate

- 切换内容：`.github/workflows/m9-bench.yml` 的 ubuntu leg「Gate M9 bench report against baseline」step 改用同平台 Linux 基线 `docs/roadmap-evidence/bench/m9-gate-baseline-linux.json`，去掉 `--gate-cross-platform`（命令结构不变：仍以 `ls -1t m9-bench-out/bench_m9_*.json | head -n 1` 取最新报告，仍按 `--gate <path> --report "$report"` 顺序执行）。step 附近注释已同步说明：ubuntu leg 现对 Linux 基线五规则全量强制，Windows 基线仅作本地/手动参照，explicit `gate_against` 输入仍可覆盖默认策略。「Gate against explicit baseline」step 与 `write_baseline` 逻辑未改动。
- 依据：dispatch run `48304622731`（head `413d4d9`，`gate_against=docs/roadmap-evidence/bench/m9-gate-baseline-linux.json`）ubuntu job success，explicit step 五规则全 PASS 明细：`contract failed 0<=0` / `known_gap 20<=20`、wall max `S6 1.002x`、resources 27 项全在 `1.25x` 内、0 skipped。
- Windows 基线保留声明：`docs/roadmap-evidence/bench/m9-gate-baseline.json` 继续保留，仅作本地/手动参照，不再进入 push 硬门。
- push 首跑结果：见提交后回填（本节先记「push 首跑结果见提交后回填」，run id 以提交后实测回填为准，不编造）。
- 未验证项：切换后首个 push run 结果、噪声稳定性、基线更新周期。不宣称 L168/L183 通过。

## task-687：push 回退 Windows 基线 cross-platform（托管 runner 方差致全 gate 首跑 FAIL）

- 失败 run `48305373047`（push，head `5d7a513`，结论 FAILURE）：`evaluate: PASS`（`116/20/0`，即 passed/known_gap/failed）、`contract` PASS、`no_change` PASS、`coverage` PASS；`wall` FAIL 7 场景均超 `1.15x`：S1 `0.3024 vs 0.2518=1.201x`、S2 `0.1014 vs 0.0513=1.978x`、S3 `1.251x`、S4 `1.201x`、S5s `1.334x`、S6 `0.5078 vs 0.4047=1.255x`、S7 `1.251x`；`resources` FAIL 仅 `S6.write_bytes 1654784 vs 1069056=1.548x`（超 `1.25x`），其余 27 项在容差内。
- 样本级证据：Linux 采集器 `sample_ms=50`，50ms tick 量化下各场景 3 样本极紧且场景间系统性差 `+1~2 tick`——如 S2 基线三样本恒 `0.0513`、本轮恒 `0.1014`（恰多 1 tick，近 2 倍基数放大）；S6 基线 `0.4047` vs 本轮 `0.5078`。基线本身亦不稳定：基线 S4 样本 `[0.2021, 0.2525, 0.4541]` 本身分散（最大值约为最小值 2.25 倍）。S6 `write_bytes` 差恰 `585728B`（`1654784-1069056`）且轮内恒定，属 runner IO 计数环境差，非产品写入量变化。
- 零产品代码改动区间：基线 head `5842041` 与报告 head `5d7a513` 之间 `git diff --name-only 5842041 5d7a513` 仅 `.github/workflows/m9-bench.yml`、`docs/roadmap-evidence/M9-l183-ci-bench.md`、`docs/roadmap-evidence/bench/m9-gate-baseline-linux.json`，`src/**`/`spec/**` 零改动。故失败不是产品回归，是 GitHub 托管 runner 机器差异（CPU 频率/负载、tick 量化）超出 `1.15x`/`1.25x` 容差。对比 dispatch run `48304622731`（同配置曾 PASS、wall max `S6 1.002x`）亦证明同一配置在托管 runner 上结果不可复现。
- 裁断理由：放宽容差直到必然包过即把门禁变成永真门（无判别力），故不调容差；改为回退 push 硬门而非放宽。本次只回退默认 Gate step 至 413d4d9 已批准原文（Windows 基线 + `--gate-cross-platform`，ubuntu 腿 contract/wall/resources `SKIP (cross-platform)`、仅 `no_change`+`coverage` 强制；else 分支仍同基线全量）。
- 保留的手动路径：Linux 基线文件 `docs/roadmap-evidence/bench/m9-gate-baseline-linux.json` 与 explicit `gate_against` dispatch step 保留作手动同平台证据（`workflow_dispatch` 传 `gate_against=docs/roadmap-evidence/bench/m9-gate-baseline-linux.json` 时五规则全量 enforce）；`write_baseline` 逻辑不动。自托管/同机 runner 上再议是否把同平台全 gate 切回 push 硬门，届时须先实测该 runner 的样本稳定性。
- 边界与未验证：不宣称 L168/L183 通过。未验证：回退后 push 首跑复绿（提交后回填 run id 与结论）、自托管 runner 稳定性（无自托管 runner 实测）。
- 回填（task-687 收尾）：回退提交 `0ff88e3` 的 push run `48306292647` completed/success（ubuntu job `148311441039` success、macOS leg skipped），push 复绿确认；同平台全 gate 仍仅经 dispatch 证据路径，不宣称 L168/L183 通过。

## task-694：macOS bench 腿 `--require-measured` 与采集器能力对齐

### 现状（订正 task-693 审计前提）

- `bench-macos` job 仍 `if: github.event_name == 'workflow_dispatch'`（dispatch-only）、`runs-on: macos-14`、`timeout-minutes: 30`。push 事件不跑该腿。
- 历史 workflow_dispatch run（`gh run list --workflow m9-bench.yml --event workflow_dispatch --limit 8`，实测 2026-12-09）：`48304622731`(413d4d9) cancelled、`48302174537`(5842041) cancelled、`48169414688`(397b2a2) cancelled、`48161980966`(fac5143) failure、`48155853731`(45abd7c) failure、`48147080357`(4c66da2) failure。**六条无一条 success**，故 macOS 无绿工件。
- MacCollector 能力表（`script/bench_m9.rb:688-875`，本轮实测行号）：

| 指标 | macOS 状态 | 出处 |
| --- | --- | --- |
| `wall_s` | measured（进程树墙钟） | `script/bench_m9.rb:800` |
| `cpu_total_s` | measured，**仅** `window_saw_root?` 真时非 nil | `script/bench_m9.rb:776-803`（`root_seen` 假时并入 capability_unavailable） |
| `rss_peak_kb` | measured，同上条件 | `script/bench_m9.rb:804` |
| `cpu_user_s` | capability_unavailable（ps 只报合计 CPU，无 user/system 拆分） | `script/bench_m9.rb:801`、`:857-861` |
| `cpu_system_s` | capability_unavailable | `script/bench_m9.rb:802`、`:862-866` |
| `read_bytes` | capability_unavailable（无 /proc、BSD time 无字节计数器） | `script/bench_m9.rb:805`、`:847-851` |
| `write_bytes` | capability_unavailable | `script/bench_m9.rb:806`、`:852-856` |

- 结构性错配确认：改前 macOS 腿要求 `--require-measured wall_s,cpu_user_s,cpu_system_s,rss_peak_kb`，而 `cpu_user_s`/`cpu_system_s` 在 MacCollector 恒为 nil（`:801-802`）；`missing_required_metrics`（`:3328-3340`）只按 `sample[metric].is_a?(Numeric)` 判缺，不看 capability 声明，故**每次 dispatch 必红**，与历史六条 failure/cancelled 一致。

### 改动（只改 workflow + 装具 + 证据，未改产品 `src/**`）

1. `.github/workflows/m9-bench.yml` 的 `bench-macos` job「Run M9 bench contract」步骤：`--require-measured wall_s,cpu_user_s,cpu_system_s,rss_peak_kb` → `--require-measured wall_s,cpu_total_s,rss_peak_kb`，并在该步骤上方加注释写明 macOS 无 cpu_user/cpu_system/IO 分解、属已声明 capability、不作跨平台同口径比较。`bench`（ubuntu）job 的同一列表**未改**（Linux 采集器确实报 user/system 拆分）。
2. `script/bench_m9.rb`：**零改动**（订正任务书前提 2）。实测：`--require-measured` 解析在 `:3673-3675` 仅做 `raw.split(",")`，无固定集合校验、无别名表；`cpu_total_s` 本就是合法指标名（Linux/Win32 采集器路径亦用它，见 `:1139`、`:785`）；`BenchM9::derive_unmeasured_metrics` 已按声明跳过 declared capability（`:571-578`）。故「cpu_total_s 计入 cpu 需求满足」已由现有实现满足，加别名映射属多余。
3. `spec/m9_bench_harness_spec.cr`：新增一例纯函数 spec（task-690 块之前，:520 起），以 macOS 形状 report 钉住 `BenchM9.missing_required_metrics` 契约：`[wall_s,cpu_total_s,rss_peak_kb]` 全 satisfied（空数组）；`[cpu_user_s,cpu_system_s]` 在 macOS 形状下**仍判缺**（证明旧列表必红不是空口断言）。

### 验证（本地实测，基线 HEAD 4847254）

| 门禁 | 命令 | 实测输出 |
| --- | --- | --- |
| ruby 语法 | `ruby -c script/bench_m9.rb` | `Syntax OK`，exit 0 |
| workflow YAML | `ruby -ryaml -e "YAML.unsafe_load_file('.github/workflows/m9-bench.yml'); puts 'yaml ok'"` | `yaml ok`，exit 0（`YAML.load_file` 对 GitHub `${{ }}` 表达式含 alias 时 unsafe_load_file 为准） |
| Crystal 格式 | `crystal tool format --check src spec`（PATH 前置 `C:\msys64\ucrt64\bin;C:\msys64\usr\bin`） | 空输出，exit 0 |
| claims 索引 | `ruby script/compat-claims-index --check` | `compat-claims: 320 claims, index up to date`，exit 0 |
| spec 计数 | `crystal spec spec/m9_bench_harness_spec.cr` | `26 examples, 0 failures, 0 errors, 0 pending`，10.41s，exit 0（父提交同文件 `it "` 计数 25 → 现 26，新增 1 例） |
| 空白 | `git diff --check` | 空输出，exit 0 |
| 改动面 | `git diff --numstat` | `.github/workflows/m9-bench.yml` 6/1、`spec/m9_bench_harness_spec.cr` 25/0 |

### 未验证清单

- **macOS 真机 dispatch 未跑**：本轮禁跑 bench、未触发 workflow_dispatch，故 macOS 无绿工件；`cpu_total_s` 在 macos-14 上是否恒非 nil 依赖 `window_saw_root?`，runner 未实测。
- **macOS 腿改后首次 dispatch 的 evaluate/gate 结果未验证**：Evaluate 步骤的 `contract.satisfied` 与 Gate 步骤（仍 `--gate-cross-platform` 对 Windows 基线）在 macOS 上的实际结论待 run 回填。
- **Linux/Windows 采集器路径未受影响但未实跑**：ubuntu job 的 `--require-measured` 未改，`crystal spec` 只覆盖 harness spec 文件，未跑 bench 全量。
- **不宣称 L168/L183 通过**：本节只消除 macOS 腿的结构性必红，不构成 macOS 证据；L168 ④ 与 L183 ④ 仍缺 macOS/CI 同平台绿工件。

## task-696 macOS dispatch 首跑

- 触发：`gh workflow run m9-bench.yml --ref main`（`write_baseline`/`gate_against` 未设，取默认），run `48342876375`，head `eab7539ce4c1094cafc0c83e22b0ce0c1182af93`（=origin/main，task-694 提交）。
- 结论：**cancelled**（run 整体 conclusion=cancelled）。macOS job `macos-14 / Ruby 4.0 (dispatch only)`（job id `148441942912`）于 `2026-12-09T15:57:37Z` 开始并即刻结束。
- 原因：job API 显示 `steps: 0`、`runner_name: ""`、`runner_group_name: ""`、labels 仅 `["macos-14"]`——runner 未被分配、排队取消，不是采集器或 `--require-measured` 失败。与该仓库历史 dispatch runs（`48304622731`/`48302174537`/`48169414688` cancelled；`48161980966`/`48155853731`/`48147080357` failure）同型：macOS 真机始终未拿到可用 runner。
- 同 run 对照：ubuntu leg（job `148441955580`）success，`Run M9 bench contract`/`Evaluate`/`Gate`/`Upload` 全部绿；此为既有 Linux 路径，不构成 macOS 证据。
- 关键输出：无。macOS 腿 steps 为空，`Run M9 bench contract` 与 `Evaluate` 无日志可抓，无 passed/known_gap/failed/unmeasured 计数，亦无从验证 `--require-measured` 是否仍报缺。
- artifact：无 `m9-bench-macos-14-ruby-4.0` 产出（无步骤运行，无 `m9-bench-out/` 上传）。
- 未验证：task-694 后 `--require-measured wall_s,cpu_total_s,rss_peak_kb` 在 macos-14 上的实际结果（`cpu_total_s`/`rss_peak_kb` 仍依赖 `window_saw_root?`）；evaluate 与 gate 在 macOS 的结论。**L168/L183 不因本节宣称通过。**
- 后续路径：待 macOS runner 可分配时重新 dispatch，或改用自托管 macOS runner；在拿到真机绿工件前，macOS 性能证据仍为空。

## task-697 macOS runner 标签修复

### 根因订正

- GitHub 于 2026-11-02 退役全部 macOS 14 runner 镜像（changelog：https://github.blog/changelog/2026-10-01-github-actions-macos-14-runner-image-retirement/ ）。钉住 `macos-14` 标签的 job 在约 1 秒内 cancelled 并给出注解 `The configuration 'macos-14-arm64-us-default' is not supported`。
- 证据：dispatch run `48342876375`（task-696 首跑）macOS job `148441942912`，`steps: []`、`runner: ""`，注解原文即上句；社区实测 `macos-15`/`macos-latest` 可用（`macos-15-intel` 为 x86_64 变体）。
- 订正：此前「runner 不可分配」的表述应改为「`macos-14` 标签退役」——历史 cancelled 记录（含本仓六条 dispatch）是标签退役所致，不是 runner 队列问题。

### 改动（只改 workflow + 证据，未改产品 `src/**`）

1. `.github/workflows/m9-bench.yml` `bench-macos` job：`runs-on: macos-14` → `macos-15`；job 名 `macos-14 / Ruby 4.0 (dispatch only)` → `macos-15 / Ruby 4.0 (dispatch only)`；artifact 名 `m9-bench-macos-14-ruby-4.0` → `m9-bench-macos-15-ruby-4.0`。
2. 文件顶部与 job 前注释同步更新：写明退役日 2026-11-02、注解原文、run 48342876375 证据、改 `macos-15` 依据、以及「历史 cancelled 记录是标签退役而非 runner 不可用」。ubuntu leg matrix 注释中「runner 不可靠分配」的旧表述一并订正。
3. task-694 的 `--require-measured wall_s,cpu_total_s,rss_peak_kb` 行**未动**。

### 门禁（本地实测，基线 HEAD = origin/main 推送前）

| 门禁 | 命令 | 实测输出 |
| --- | --- | --- |
| workflow YAML | `ruby -ryaml -e "YAML.load_file('.github/workflows/m9-bench.yml'); puts 'YAML OK'"` | `YAML OK`，exit 0 |
| Crystal 格式 | `crystal tool format --check src spec`（PATH 前置 `C:\msys64\ucrt64\bin;C:\msys64\usr\bin`） | 空输出，exit 0 |
| claims 索引 | `ruby script/compat-claims-index --check` | `compat-claims: 320 claims, index up to date`，exit 0 |
| 空白 | `git diff --check` | 空输出，exit 0 |
| 改动面 | `git diff --stat` | `.github/workflows/m9-bench.yml` 20/4（改后仅此文件 + 本证据文档） |

### dispatch 实测结果（run `48348175515`，head `088c132ef8d5ec6ac8e0a460b174964752bf5cd9`）

- 触发：`gh workflow run m9-bench.yml --ref main`（`write_baseline`/`gate_against` 未设，取默认），2026-12-09T16:22:24Z。run 整体 conclusion=**success**。
- macOS job `macos-15 / Ruby 4.0 (dispatch only)`（job id `148461007750`）：started `2026-12-09T16:29:16Z`、completed `16:30:58Z`，conclusion=**success**，全部 13 步（Set up job/Checkout/Install Crystal/Install Ruby/Prepare reference Bundlers/Record toolchain versions/Build celerite binary/Run M9 bench contract/Evaluate/Gate/Upload/Post Checkout/Complete job）均 success。**标签修复生效：runner 正常分配，`macos-15` 不再秒取消。**
- runner 环境：macOS 15.8.2（24H232），镜像 `macos-15-arm64` 20261130.0572.1，`arm64-darwin24`；ruby 4.0.10（arm64-darwin24）、Crystal 1.22.3 [3462c0774]。
- `Run M9 bench contract`：`assertions: 118 passed / 18 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`。known_gap 含每场景 +1 条（macOS 采集器无 cpu_user/cpu_system/IO 分解，属已声明 capability）及 `S8.nochange_write_lower_bound`、`S8.io_measured` unmeasured 两条。**task-694 的 `--require-measured wall_s,cpu_total_s,rss_peak_kb` 在真机 macOS 上首验通过**（`cpu_total_s`/`rss_peak_kb` 依赖 `window_saw_root?`，此次非 nil）。
- `Evaluate M9 bench report`：`evaluate: PASS (m9-bench-out/bench_m9_20261209T163051Z.json; passed=118 known_gap=18 failed=0 unexpected_pass=0 unmeasured=0)`。
- `Gate M9 bench report against baseline`（`--gate-cross-platform` 对 Windows 基线）：`gate contract: SKIP (cross-platform: report arm64-darwin24 vs baseline x64-mingw-ucrt)`、`gate no_change: PASS S5d 0.2276s <= S4 0.3966s (0.574x); S5l 0.0611s <= S1 0.3523s (0.173x)`、`gate wall: SKIP (...)`、`gate resources: SKIP (...)`、`gate coverage: PASS all 16 baseline scenarios present`、**`gate: PASS (0 violations, 3 skipped rules)`**。
- artifact：**`m9-bench-macos-15-ruby-4.0`**，469531 bytes（含 `m9-bench-out/` 报告）。同 run ubuntu artifact `m9-bench-ubuntu-latest-ruby-4.0` 1602774 bytes（ubuntu leg `148461007064` 亦 success，既有 Linux 路径）。
- 边界：**macOS 真机绿工件首次取得**（task-694/696/697 链条闭环）；但 gate 为跨平台策略（3 规则 SKIP），macOS 同平台全量 gate 仍未跑；L168/L183 是否因此宣称通过，由首辅裁断，本节不自行宣称。

## task-700 Bundler 2.7.2 profile CI 取证

### 取证：CI 能否解析 2.7.2 reference lib

- `script/bench_m9.rb:91-94` `BUNDLER_272_LIB_CANDIDATES` 两候选：① `File.join(ROOT, ".upstream-specs", "v2.7.2", "bundler", "lib")`（仓内 vendored）；② `C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-2.7.2/lib`（Windows 绝对路径）。
- `bundler_272_lib`（`script/bench_m9.rb:1070-1072`）取第一个满足 `File.directory?` 的候选；`bundler_ref_env`（`:1058-1068`）在 lib 找到时才注入 `CELERITE_REFERENCE_BUNDLER_LIB`（同时注入 `CELERITE_PROFILE_BUNDLER_VERSION=2.7.2`、`CELERITE_REFERENCE_BUNDLER_VERSION=2.7.2`）。
- `parse_bundler_ref`（`:1075-1081`）只拒 nil/空串，无格式校验；CLI 注入点 `:3672-3673`（`--bundler-ref` 原样透传）。
- `.upstream-specs/` 被 gitignore（`.gitignore:8:.upstream-specs/`），由 `script/upstream-specs:101-104` 拉取（sparse clone rubygems/rubygems @ rev，sparse-checkout `bundler/spec bundler/lib bundler/bin bundler/exe`）→ **CI checkout 不含该目录**。本机实测 `Test-Path .upstream-specs\v2.7.2\bundler\lib` → `False`（候选①本机亦不存在；task-688 日志证实 Windows 跑用的是候选②，跑前核实存在）。
- 候选②为 Windows 绝对路径，Linux/macOS 上不存在。
- **结论（登记为缺口）**：CI（ubuntu/macos）两候选均不可解析 → `CELERITE_REFERENCE_BUNDLER_LIB` 不注入；bridge 退回 RubyGems 激活 `gem "bundler", "2.7.2"`（`assets/bridge/server.rb:166-185`，版本取 `CELERITE_PROFILE_BUNDLER_VERSION`/`CELERITE_REFERENCE_BUNDLER_VERSION`，`:198-202`），gem 来自 `Prepare reference Bundlers` 步的 `gem install bundler -v 2.7.2`。子进程 env 为 `Process.spawn` 的哈希参数（`script/bench_m9.rb:296/341/745`；`base_env` `:1597-1627` 不设 GEM_PATH/GEM_HOME），继承 runner gem 环境，激活路径可达。**即 CI 腿以 gem 激活路径取证 2.7.2 profile，而非 Windows 基线所用的 vendored lib；两路径若发散，表现为对 130/6/0/0 基线的计数差。**

### Workflow 改动（`.github/workflows/m9-bench.yml`）

- 新增 dispatch-only job `bench-bundler-272`（job 名 `ubuntu-latest / Ruby 4.0 / Bundler 2.7.2 (dispatch only)`，`runs-on: ubuntu-latest`，`timeout-minutes: 30`），前置步骤与 ubuntu 腿同构：Checkout/Install Crystal/Install Ruby/Prepare reference Bundlers（`gem install bundler -v 4.0.24` + `-v 2.7.2`）/Record toolchain versions/Ensure GNU time/Build celerite binary（`shards build`）。
- `Run M9 bench contract (Bundler 2.7.2 profile)`：`ruby script/bench_m9.rb --runs 1 --bundler-ref 2.7.2 --artifact-dir m9-bench-out-272 --require-measured wall_s,cpu_user_s,cpu_system_s,rss_peak_kb`（`--require-measured` 与 ubuntu 腿采集能力对齐；`cpu_total_s` 形态为 macOS 专用，task-694）。
- `Evaluate M9 bench report (2.7.2 profile)`：对 `m9-bench-out-272/` 下最新报告重检（断言集合完整、汇总自洽、known_gap 仍红）。
- artifact `m9-bench-272-ubuntu-latest-ruby-4.0`：含 `272`，与既有 `m9-bench-ubuntu-latest-ruby-4.0`/`m9-bench-baseline-*`/`m9-bench-macos-15-ruby-4.0` 不冲突。
- **无 gate 步**：committed 基线为 4.0.24 profile 的 Windows 产物，2.7.2 腿加 gate 即跨 profile 跨平台比较，本腿只作契约取证。
- 既有 ubuntu/macos 两腿零改动（既有 step 与命令行未动）；job 前注释写明：为何 `--runs 1`（profile 取证腿非性能门禁，6 条 known_gap 结构性红，多跑只乘样本不改判定；Windows 基线本身即 `--runs 1`）、6 条 known_gap 属预期（2.7 lock 无 CHECKSUMS → fast path fail closed by design，`script/bench_m9.rb:1083-1100`）、Windows 本机基线 `130 passed / 6 known_gap / 0 failed / 0 unexpected_pass; overall: PASS`（task-688/689，`--runs 1`，HEAD 46bde44 树）、以及上述 CI-vs-Windows lib 缺口。

### 门禁（本地实测，提交前）

| 门禁 | 命令 | 实测输出 |
| --- | --- | --- |
| workflow YAML | `ruby -ryaml -e "YAML.load_file('.github/workflows/m9-bench.yml'); puts 'YAML OK'"` | `YAML OK`，exit 0 |
| Crystal 格式 | `crystal tool format --check src spec`（PATH 前置 `C:\msys64\ucrt64\bin;C:\msys64\usr\bin`） | 空输出，exit 0 |
| claims 索引 | `ruby script/compat-claims-index --check` | `compat-claims: 320 claims, index up to date`，exit 0 |
| 空白 | `git diff --check` | 空输出，exit 0 |
| 改动面 | `git status --short` | 仅 ` M .github/workflows/m9-bench.yml`（另有本证据文档；`.tmp-*` 等为既有 untracked） |

### dispatch 实测（run 48352333553）

- 触发：`gh workflow run m9-bench.yml --ref main`；run **48352333553**，event `workflow_dispatch`，head sha **`1e838697828cb6d350399aae8778003c50e5e69c`**（即本 task 首次提交），run 结论 **failure**。
- jobs：
  - `ubuntu-latest / Ruby 4.0`（job 148476020637）：**success**，全 step 绿（push 触发腿同 run 并跑，`--runs 3` + gate）。
  - `ubuntu-latest / Ruby 4.0 / Bundler 2.7.2 (dispatch only)`（job **148476020900**）：**failure**——Set up/Checkout/Install Crystal/Install Ruby/Prepare reference Bundlers/Record toolchain versions/Ensure GNU time/Build celerite binary/Upload 均 success；**Run M9 bench contract (Bundler 2.7.2 profile) 与 Evaluate M9 bench report (2.7.2 profile) 两步 failure**。
  - `macos-15 / Ruby 4.0 (dispatch only)`（job 148476020974）：**success**。
- bench 步（exit 1）实测：`assertions: 112 passed / 23 known_gap / 1 failed / 0 unexpected_pass; unmeasured: 0; overall: FAIL`；report `m9-bench-out-272/bench_m9_20261209T164247Z.json`；collector `linux-proc-sampling`（cgroup v2 unavailable：`Errno::EACCES ... /sys/fs/cgroup/system.slice/hosted-compute-agent.service/...`，既有平台噪声）。`--require-measured` 四项全部采到（unmeasured: 0），exit 1 源于断言 FAIL 而非采数缺失。
- **唯一 FAIL**：`S8.nochange_write_lower_bound: [20480]`（S8 行 `S8 disk writes 1 ... 50728 0 20480 - - FAIL 5/6 +1 known_gap`）。断言语义（`script/bench_m9.rb` S8 块）：`nochange_write_bytes <= cold_write_bytes`，即 no-change 安装 WriteTransferCount 不得超冷安装；实测 no-change 写 20480 B（5 页）> cold。
- Evaluate 步：`report=m9-bench-out-272/bench_m9_20261209T164247Z.json` → `evaluate: FAIL assertion failed: S8.nochange_write_lower_bound: [20480]`，exit 1。
- Upload 步 success：artifact **`m9-bench-272-ubuntu-latest-ruby-4.0`**，ID 16308322858，346 files，**671554 bytes**，SHA256 `490617d2b20a9a83324b98b6f462f1c75e8b86a12651f5942227a02cebd6306d`。
- **2.7.2 profile 确在 CI 生效**（gem 激活回退路径可达的直接证据）：`TWO_SEVEN_KNOWN_GAPS` 6 条全部出现——`S5d.zero_rpc [{"procs"=>1,"rpc"=>9}]`、`S5d.zero_ruby_processes [1]`、`S5f.fast_path_hit`（`fast-path: install miss (app-cache:checksum:hello-1.0.0)` + `install record`）、`S5f.zero_rpc`、`S5f.zero_ruby_processes [1]`、`S7.checksum_rejected [0]`。其余 17 条 known_gap 为平台来源：15× `io_read_measured`（S1/S2/S3/S4/S5/S5d/S5f/S5l/S5lf/S5p/S5s/S5a/S6d/S7/S8，Linux 字节级读计数不可用）+ `S5l.zero_ruby_processes [nil]` + `S5lf.zero_ruby_processes [nil]`。23 = 6 + 17。
- 同 run 对照：4.0.24 profile ubuntu 腿（同平台、`--runs 3`）`116 passed / 20 known_gap / 0 failed / 0 unexpected_pass; overall: PASS`，S8 无 FAIL（io_write 计 0）。Windows 2.7.2 基线（task-688/689，`--runs 1`）`130/6/0/0 PASS`。
- **判定**：腿接线有效——profile 被真实激活（6 条特征 known_gap 全现）、采数完整、artifact 产出；唯一 FAIL 是 **2.7.2 profile × Linux 的 S8 发散**（Windows 2.7.2 过、ubuntu 4.0.24 过、仅 ubuntu 2.7.2 挂）。候选机制（均未验证）：① 2.7.2 profile fast-path miss（S5f 已证）使 no-change 安装实际写盘 20480 B，而 cold 侧写计数被短命进程采样漏掉（collector 自述 short-lived descendants may be missed）；② Linux /proc 写记账与 Windows WriteTransferCount 口径差异；③ Windows 注入 `CELERITE_REFERENCE_BUNDLER_LIB` 而 CI 走 gem 激活，两条参考 bundler 加载路径的写行为差异。`--runs 1` 单样本，未做重复验证。

### 未验证项

- S8 FAIL 根因：三条候选机制（fast-path miss 写盘 vs cold 采样漏计 / Linux 写记账口径 / LIB 注入 vs gem 激活路径）均未验证；`--runs 1` 单样本，未重复。
- macOS 腿 2.7.2 lib 解析：同不可解析（候选① gitignored、候选② Windows 路径），本任务未在 macOS 加 2.7.2 腿，未实测。
- `parse_bundler_ref` 无格式校验（如 `--bundler-ref abc` 不报错）——装具既有行为，本节只登记，未改。

## task-702 gate 判据改（结构比值 + push 级降级）

### 裁断与理由

- 裁断（hanlin-t701，memlite `ddf616ad` / rsrs `84074ced`）：push ubuntu 腿升级 Linux 同平台全 gate，条件＝**换判据**（同 run 结构比值），绝对 wall/resources 降为报告；不盲目放宽容差。
- 理由（绝对值是 runner 方差函数，三独立证据）：
  1. push run `48305373047`：Linux wall 7 场景 1.201x–1.978x、S6.write_bytes 1.548x；基线 head `5842041` 与报告 head `5d7a513` 零产品代码差；
  2. 本地 n=1 同平台（Windows）：wall 9 场景 1.162x–1.693x、零 src/ 差、resources 48 项 PASS；
  3. run `48304622731`：同配置曾 PASS（wall max S6 1.002x）→ 托管 runner 不可复现。
- 结构 no_change 抗方差（同 run 同机）：Linux 基线实算 0.400x/0.201x/0.400x/0.201x/0.400x/0.250x，全 ≪1.0。

### 新判据（task-702 实现）

- wall：由跨 run 绝对比较改同 run 结构比值。`GATE_NO_CHANGE_PAIRS`（`script/bench_m9.rb`）由 `S5d<=S4`、`S5l<=S1` 扩为六对，加 `S5f<=S4`、`S5lf<=S1`、`S5a<=S4`、`S6d<=S6`；绝对 wall 在 push 级降为报告。
- resources：push 级降为报告（MacCollector 无 IO 分解；Linux /proc 采样下界；S6.write_bytes 1.548x 系 runner IO 环境差；基线单噪声样本）。
- contract：保持原样（`contract.satisfied` + failed/known_gap 增量 <=0）。
- no_change/coverage：保持强制。
- 新 CLI flag：`--gate-wall-report-only` / `--gate-resources-report-only`；降为报告时打印可见 `SKIP (report-only: <rule>)` 行并说明原因，不得静默。既有 flag 实查：仅 `--gate-skip-wall`（detail 硬编码 "SKIP (cross-platform)"）与 `--gate-cross-platform`，无 resources skip、无 report-only → 新增非重复。
- push ubuntu 腿（`.github/workflows/m9-bench.yml`）：`--gate docs/roadmap-evidence/bench/m9-gate-baseline-linux.json --report "${report}" --gate-wall-report-only --gate-resources-report-only`；bench-macos（macos-15，dispatch）与 bench-bundler-272（dispatch，task-700）两腿不受影响。

### 假绿反例（登记）

1. no-change 与 cold 同速下降（固定开销加到所有 install）→ 比值 <=1.0 但绝对退化，wall 降报告 → 假绿。
2. 仅 hit 路径（S5a/S6d）变慢仍 <cold → 未扩对则无人抓；扩对后 1.3x 慢仍 <cold → 假绿。
3. RSS/write 翻倍（resources 降报告）→ 假绿。
4. contract 计数守恒替换（修一坏一计数不变）→ 增量 0<=0 → 假绿。

### 验证命令与输出（2026-12-10 实测，Windows 本地，Crystal 1.22.1）

| # | 命令 | 结果 |
| --- | --- | --- |
| 0 | 父树对照：新增 4 spec 例、扩对未入 | `44 examples, 4 failures`（全为新例红：仅 2 对、unknown keywords、unexpected arguments） |
| 1 | 扩对后 `crystal spec spec/m9_bench_harness_spec.cr spec/m9_bench_gate_spec.cr` | `44 examples, 0 failures, 0 errors, 0 pending`（2:15 minutes） |
| 2 | `shards build` | 16.5s；2 个既有 deprecation warning（`src\celerite\cli\commands_install.cr:2585`、`:2682`，与本任务无关） |
| 3 | `ruby script/bench_m9.rb --runs 1 --artifact-dir <workspace>\.tmp-t702` | 16 场景全 PASS；`assertions: 136 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`；report `.tmp-t702/bench_m9_20261209T172636Z.json` |
| 4 | self-gate：`--gate m9-gate-baseline-linux.json --report <同文件>` | 5 PASS；`gate: PASS (0 violations, 0 skipped rules)`，exit 0 |
| 5 | cross-platform：`--gate m9-gate-baseline.json --report <t702报告> --gate-cross-platform` | contract/wall/resources SKIP；no_change+coverage PASS；`gate: PASS (0 violations, 3 skipped rules)`，exit 0 |
| 6 | 本地同平台全 gate（新判据）：`--gate m9-gate-baseline.json --report <t702报告>` | contract PASS；no_change PASS（六对全 <=1.0）；wall FAIL（S5f 1.396x、S6 1.218x，2 violations）；resources FAIL（S1.write_bytes 1.889x，1 violation）；coverage PASS → `gate: FAIL (3 violations, 0 skipped rules)`，exit 1 |
| 7 | push-leg 模拟：`--gate m9-gate-baseline-linux.json --report <t702报告> --gate-wall-report-only --gate-resources-report-only` | contract PASS（known_gap 0 <= 20）；no_change PASS；wall/resources SKIP (report-only)；coverage PASS → `gate: PASS (0 violations, 2 skipped rules)`，exit 0 |

- 结构比值实测（行 6/7 no_change 行原文）：`S5d 0.2127s <= S4 1.4651s (0.145x); S5l 0.0864s <= S1 0.8204s (0.105x); S5f 0.3167s <= S4 1.4651s (0.216x); S5lf 0.1425s <= S1 0.8204s (0.174x); S5a 0.2770s <= S4 1.4651s (0.189x); S6d 0.2196s <= S6 6.0573s (0.036x)`——扩入的四对全 ≪1.0。
- 本地 n=1 wall 仍 FAIL（2 场景 >1.15x，少于 task-700 实测的 9 场景）；resources 1 violation（S1.write_bytes 1.889x）。新判据下这两项 push 级降为报告（行 7 实测 PASS）；本地全 gate 仍计违规，照实登记。
- 环境怪癖（登记）：任务书指定 `--artifact-dir C:\Temp\t702` 失败——celerite.exe 二进制在 C:\Temp 下报 `Unable to create directory: '...vendor\bundle': 拒绝访问。`（t702/t702b 两次复现；手工 `bin\celerite.exe install --local` 同 env 复现；crystal run 同目录 mkdir_p 成功、PowerShell New-Item 成功）；换 workspace artifact 目录（`.tmp-t702`）成功。根因未验证（疑 C:\Temp ACL/Defender 对新二进制干扰）。
- spec 父树对照（行 0）四条失败原文锚点：`pins the task-702 structural pair list`（实际仅 `[["S5d", "S4"], ["S5l", "S1"]]`）、`fails when a widened structural pair regresses...`（`no_change["pass"] Expected: false got: true`）、`demotes wall and resources...`（`unknown keywords: :wall_report_only, :resources_report_only`）、`passes end to end with --gate-wall-report-only...`（`unexpected arguments: --gate-wall-report-only --gate-resources-report-only`）。

### push run 回填（2026-12-10 实测）

- push run `48362272223`（push，head `ae5417b`）：**success**。Gate 步原文：
  - `assertions: 116 passed / 20 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`
  - `gate contract: PASS satisfied; failed 0 <= 0; known_gap 20 <= 20`
  - `gate no_change: PASS S5d 0.1012s <= S4 0.2528s (0.400x); S5l 0.0507s <= S1 0.2523s (0.201x); S5f 0.1012s <= S4 0.2528s (0.400x); S5lf 0.0507s <= S1 0.2523s (0.201x); S5a 0.1011s <= S4 0.2528s (0.400x); S6d 0.1011s <= S6 0.4559s (0.222x)`
  - `gate wall: SKIP (report-only: wall absolute comparison vs baseline demoted to report; same-run structural ratios stay enforced via GATE_NO_CHANGE_PAIRS; task-702)`
  - `gate resources: SKIP (report-only: resources absolute comparison vs baseline demoted to report; collectors have no uniform IO breakdown and Linux /proc sampling is a lower bound; task-702)`
  - `gate coverage: PASS all 16 baseline scenarios present`
  - `gate: PASS (0 violations, 2 skipped rules)`
  - 期望命中：contract/no_change/coverage PASS，wall/resources report-only SKIP。
- dispatch run `48362369233`（workflow_dispatch，同 head `ae5417b`，`gh workflow run m9-bench.yml --ref main` 触发）：**failure**，contract 规则假红——`gate contract: FAIL known_gap 20 -> 25 (S5d.S5d.zero_ruby_processes, S5f.S5f.zero_ruby_processes, S6d.S6d.zero_ruby_processes, S8.S8.io_measured, S8.S8.nochange_write_lower_bound)`；同 run 其余四规则：no_change PASS（0.251x/0.251x/0.251x/0.251x/0.251x/0.143x）、wall/resources SKIP (report-only)、coverage PASS，`gate: FAIL (1 violations, 2 skipped rules)`。
- 新方差证据（第四独立证据）：同 head 下 push run known_gap=20（与基线一致，contract PASS）、dispatch run known_gap=25（多 5 项：S5d/S5f/S6d zero_ruby_processes、S8 io_measured、S8 nochange_write_lower_bound）→ contract 的 known_gap 增量 <=0 判据在 runner 方差下会假红（基线 known_gap=20 本身即单噪声样本）。该 dispatch run 的 wall 亦显著更快（S4 0.2019s vs push run 0.2528s），与「托管 runner 不可复现」结论一致。
- dispatch-only 两腿（macos-15、Bundler 2.7.2）均 success，不受本次判据改动影响。

### 未验证项

- C:\Temp mkdir 失败根因（上条）。
- 假绿反例 (2)「扩对后 1.3x 慢仍 <cold」未单独构造 fixture（spec 仅钉比值回归与 report-only 形状）。
- contract known_gap 增量判据后续 push 是否常假红：基线 known_gap=20 单样本 vs dispatch run 25，样本数仍 2，未验证。

## task-707：bench tree_snapshot 权限 mode 断言

- 前提：父提交 `fca16f1`（HEAD==origin/main）。task-706 裁断现状：`script/bench_m9.rb` 的 `tree_snapshot`（父提交 `:1965-1993`）中 `file_records`（`:1983`）只有 sha256/bytes/mtime，`digest`（`:1981`）只含 relative+hash，`mtime_digest` 在 `:1990`；全文件 grep mode/permissions 零命中。
- 代码改动（最小切片，未扩大）：
  1. `tree_snapshot` 每文件新增 `mode = File.stat(path).mode & 0o7777` 写入 `file_records`，新增 `mode_digest` 仿 `mtime_digest` 构造（相对路径+mode 以 `\0` 连接、`"\n"` 连接后 SHA256）；不改既有 `digest` 与 `mtime_digest` 算法（保基线兼容与 S8 前后对照）；不存在目录分支同步补 `"mode_digest" => nil`。
  2. `tree_size_sha_map`（定义约 `:2762`，调用点 `:2429,:2437,:2548,:2556,:2659,:2667,:2850,:2866`，改后行号后移）值由 `"<bytes>:<sha256>"` 改为 `"<bytes>:<sha256>:<mode>"`，使既有 S5p/S5s/S5a/S6d 的 `tree_equal` 断言自动含权限，断言名与计数不变；场景 definition 与断言 description 文本未改。
  3. fixture 见证：`hello` gemspec 的 files 由 `["lib/hello.rb"]` 改为 `["lib/hello.rb", "exe/hello"]`；`build_hello_gem` 与 `build_tampered_hello_gem` 均经新增 `write_hello_exec` 写 `exe/hello`（`#!/bin/sh\nexit 0\n`）并 `File.chmod(0o755, ...)`，tampered gem 内容与原 gem 仅 `lib/hello.rb` 不同。
- spec 覆盖（`spec/m9_bench_harness_spec.cr` 新增 2 例，均经 throwaway Ruby 子进程 require bench 脚本，不跑 bench）：
  1. `records file modes in the tree snapshot, mode_digest and size:sha map (task-707)`：断言 file record 的 mode 等于 `File.stat & 0o7777`、mode_digest 按 mtime_digest 同构独立重算一致、content digest 与 mtime_digest 算法未变、map 值为三元组。
  2. `flags mode-only tree changes and asserts absolute modes on POSIX only (task-707)`：两棵相同树 map 相等（parity）；对一棵 chmod 篡改后 content digest 与 mtime_digest 不变、mode_digest 变化、`tree_content_diff` 恰红在被篡改文件（tree_equal 红的自检）；POSIX 段断言 0o755/0o644/0o444 精确读回，Windows 段只断言 0755 不再现、0444 清零写位（见下）。
- 父子红绿（父=`fca16f1` 干净导出树 `.tmp-t707-parent`，仅拷入新版 harness spec）：
  - 子（主树）：`crystal spec spec/m9_bench_harness_spec.cr -e "task-707"` → `2 examples, 0 failures, 0 errors, 0 pending`。
  - 父：同命令 → `2 examples, 2 failures, 0 errors, 0 pending`（exit 1）；失败点均为 `status.success?.should be_true / Expected: true got: false`（`spec/m9_bench_harness_spec.cr:739`、`:807`）。父树 Ruby 侧原文：`tree_snapshot` 的 file record 为 `{"sha256" => ..., "bytes" => 1, "mtime" => ...}`（无 mode 键）、`mode_digest=nil`、`tree_size_sha_map` 值为 `"1:<sha256>"` 两元组——即新 spec 红在新行为缺失，非既有路径回归。
  - 主树两 spec 全量：`crystal spec spec/m9_bench_harness_spec.cr spec/m9_bench_gate_spec.cr` → `46 examples, 0 failures, 0 errors, 0 pending`（2:06 minutes）。
- bench 数字（`ruby script/bench_m9.rb --runs 1`，只跑一次，exit 0）：16 场景全 PASS，`assertions: 136 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`；report `.tmp-scratch/bench-m9/bench_m9_20261209T180040Z.json`。报告内核查：S5a 的 hit_tree 与 compat_tree 中 `ruby/4.0.0/gems/hello-1.0.0/exe/hello` 均为 `19:<sha256>:420`（420 十进制 = 0o644，Windows 读回值，见下），两侧 map 全等；S8 首快照含该文件 record（mode=420）与 mode_digest。fixture 新增 `exe/hello` 一文件，未触发任何既有断言计数变化（136 passed 与改动前同口径）。
- Windows 二分（显式实现与披露）：相对 parity（measured vs compat，同机同 OS）恒强制——map 含 mode 后两侧必须逐位相等，bench 实测绿。绝对值断言仅 POSIX 强制：新增 spec 的 Windows 段只断言 chmod 0755 在 Windows 读回非 0755、chmod 0444 使写位清零；POSIX 段才断言 0o755/0o644/0o444 精确读回（与 `spec/m9_payload_permissions_spec.cr:77-79` 的 Windows `pending!` 说明及 `:107-114` 的 POSIX `mode & ~umask` 断言同口径）。本机探针实测（Ruby 4.0.6 x64-mingw-ucrt）：新建文件 mode=0o100644；`File.chmod(0o755)` 后仍 0o100644；`File.chmod(0o444)` 后 0o100444。故 Windows 上 `exe/hello` 安装后读回 0o644 而非 0755——fixture 仅作同机 parity 见证，不作绝对权限声明。
- 门禁数字（2026-12-10 本地实测）：`ruby -c script/bench_m9.rb` → `Syntax OK`；`shards build` → exit 0（2 个既有 deprecation warning，`src/celerite/cli/commands_install.cr:2585`、`:2682`，与本次无关）；`crystal tool format --check src spec` → exit 0 无输出；`ruby script/compat-claims-index --check` → `compat-claims: 320 claims, index up to date`（本次未改 claims 枚举）；`git diff --check` → 空。
- 未验证：POSIX（Linux/macOS）上 bench 的 mode parity 与 0755 绝对值未在本机 Windows 验证（仅 spec 的 POSIX 分支按构造存在，本机未执行该分支）；`exe/hello` 在 POSIX 上的 tar/install 模式保持依赖既有 payload 权限路径，本次未在 POSIX 实测。本节不宣称任何 roadmap 条目通过。

## task-709

### 2.7.2 dispatch 重跑（run 48373937031，head `1c70a8f`）

- 触发：`gh workflow run m9-bench.yml --ref main`；run **48373937031**，event `workflow_dispatch`，headSha **`1c70a8f9269cccc1c25c5325b29bcf23c68e0135`**（=HEAD），started `2026-12-09T18:27:01Z`，updated `18:42:04Z`，run 结论 **failure**（因 macOS job 被 cancelled，非 2.7.2 腿）。
- jobs（job id / conclusion）：
  - `ubuntu-latest / Ruby 4.0`（**148553439904**）：**success**
  - `ubuntu-latest / Ruby 4.0 / Bundler 2.7.2 (dispatch only)`（**148553439951**）：**success**
  - `macos-15 / Ruby 4.0 (dispatch only)`（**148553439308**）：**cancelled**（18:27:02Z 起，18:42:03Z 止；runner 15 分钟未分配）
- 2.7.2 bench 步：`assertions: 111 passed / 25 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`；report `m9-bench-out-272/bench_m9_20261209T182755Z.json`；collector `linux-proc-sampling`（cgroup v2 unavailable，`Errno::EACCES ... /sys/fs/cgroup/system.slice/hosted-compute-agent.service/...`，平台噪声同 task-700）。
- Evaluate 步原文：`evaluate: PASS (m9-bench-out-272/bench_m9_20261209T182755Z.json; passed=111 known_gap=25 failed=0 unexpected_pass=0 unmeasured=0)`。
- 6 条 `TWO_SEVEN_KNOWN_GAPS` 全现：`S5d.zero_rpc [{"procs"=>1,"rpc"=>9}]`、`S5d.zero_ruby_processes [1]`、`S5f.fast_path_hit`（`fast-path: install miss (app-cache:checksum:hello-1.0.0)` + record）、`S5f.zero_rpc [{"procs"=>1,"rpc"=>9}]`、`S5f.zero_ruby_processes [1]`、`S7.checksum_rejected [0]`。
- 其余 19 条 known_gap：16× `io_read_measured`（S1/S2/S3/S4/S5/S5d/S5f/S5l/S5lf/S5p/S5s/S5a/S6/S6d/S7/S8，Linux 字节级读计数不可用）+ `S5l.zero_ruby_processes`、`S5lf.zero_ruby_processes`、`S6d.zero_ruby_processes`（`ruby_process_count` unavailable）。25 = 6 + 19。
- S5a/S6d 一致性断言：**绿**。S5a `exit_codes_equal`/`stdout_equal`/`stderr_equal`/`spec_deps_equal`/`spec_deps_nonempty`/`tree_equal`/`lock_unchanged`/`hit_observed`（procs=0 rpc=0）/`hit_zero_bridge`/`compat_exit_zero`/`cpu_measured`/`rss_measured` 全 pass，唯一 known_gap `S5a.io_read_measured [nil]`；S6d `zero_procs_rpc`/`install_root_unchanged`/`hit_observed`/`tree_equal`/`lock_unchanged`/`exit_codes_equal`/`stdout_equal`/`stderr_equal`/`spec_deps_equal`/`compat_exit_zero`/`cpu_measured`/`rss_measured` 全 pass，known_gap `S6d.zero_ruby_processes`（`ruby_process_count` unavailable）+ `S6d.io_read_measured [nil]`。
- `S8.nochange_write_lower_bound` = **`[0]`**（pass）；`S8.io_measured` = `measured`；`S8.nochange_no_rewrite` = `[[]]`；`S8.cold_install_wrote_root` = `[9]`。
- artifact `m9-bench-272-ubuntu-latest-ruby-4.0`：361 files，**677032 bytes**，zip SHA256 `95ff7b514706f2bc3389e350e72e22fe638407510a062f3efe59527cba1f1c97`，artifact ID 16317459039。

### 与基线 run 48352333553 对照

| 项 | 48352333553（head `1e83869`） | 48373937031（head `1c70a8f`） |
| --- | --- | --- |
| 2.7.2 腿汇总 | 112 passed / 23 known_gap / 1 failed / 0 unexpected_pass；overall FAIL | 111 passed / 25 known_gap / 0 failed / 0 unexpected_pass；overall PASS |
| S8.nochange_write_lower_bound | `[20480]` FAIL（task-703 裁接受） | `[0]` PASS |
| 2.7.2 特征 known_gap（6 条） | 全现 | 全现 |
| 其余 known_gap | 17 | 19（+`S6.io_read_measured`、+`S6d.zero_ruby_processes`） |
| run 总结论 | failure（2.7.2 腿失败；macos 腿 success） | failure（macOS cancelled；2.7.2 与 ubuntu 腿 success） |

- 红绿都记：S8 由红转绿；known_gap +2；2.7.2 腿 overall PASS 但 run 结论仍 failure。两 run 差异不可归因于单一改动（head 不同、runner 环境不同、均单样本）。

### `docs/roadmap.md:184`/`:199` 订正

- `:184` ④：旧文「CPU/RSS/IO 已入 JSON/表与断言但仍缺 Linux/macOS/CI 证据」已陈旧。订正为 CI 现状：Linux push 腿同平台全 gate（run 48369207961 实测 `gate: PASS (0 violations, 2 skipped rules)`，contract/no_change/coverage PASS，wall/resources report-only SKIP）、macOS 15 dispatch-only 历史绿 run 48348175515、2.7.2 dispatch-only 本轮 run 48373937031 结果与基线对照。
- `:199` ②：按 task-706 草案，旧测 `procs=1 rpc=9`（`5984e28`）已陈旧；task-622 后默认 hit 形态为 `procs=0 rpc=0`，该 9 为 compat 形态推定。K4–K7 不启动理由改为 `:168` ③④ 部分与 M1–M5 未测。四点结构不变。
- 未改勾选状态、未改 `:168`/`:183` 四句原文、未改 `:192-195`。
- 门禁：`ruby script/compat-claims-index --check` → `compat-claims: 320 claims, index up to date`；`git diff --check` → 空；tracked 改动仅 `docs/roadmap.md` 与本文件。

### 未验证

- macOS 腿本轮 cancelled（runner 未分配），本轮未实测；`:184` 引用的 macOS 绿是历史 run 48348175515，非本轮。
- S8 `[20480]` → `[0]` 的根因未查（单样本；fast-path miss、Linux /proc 写记账口径、runner 方差均可能）。
- 新增 known_gap `S6.io_read_measured`、`S6d.zero_ruby_processes` 的机制未查。
- 2.7.2 腿仍为 dispatch-only 取证腿（无 gate），不构成性能门禁，也不代表 L168/L183 通过。

## task-713：S5x 组合 plugin/source/native miss

- 前提：父提交 `9fad338`（HEAD==origin/main）。task-706 裁断的组合场景此前因 hit 与 plugin/source 互斥而字面不可达；`script/bench_m9.rb` 场景表 `:150-265`（父提交行号），S5p `:217-222` / `run_s5_plugin_boundary`、S5s `:224-229` / `run_s5_source_boundary`、S5a `:231-236`、S6d `:245-250`。结构性原因：`src/celerite/lock_fast_path.cr:59` `REMOTE_SOURCE_TYPES = %w(Rubygems Metadata)`、`:192` plugin root 非空即 plugin-index miss、`:424-425` source 非全远程不得 hit。
- 改动（最小切片，未扩大）：
  1. 场景表在 S5s 之后新增 S5x（14 条断言），新增 `run_s5_combined_boundary`（`run_s5_source_boundary` 之后）并在 `run_scenario` 分派。
  2. fixture：单目录同时含三边界——`write_boundary_plugin` + `celerite plugin install --path`（`.bundle/plugin/index` 存在）、Gemfile 的 path source（`gem "hello_dep", path: "./hello-dep-src"`）、`native-two-1.0.0.gem` 放入 `vendor/cache`。path source 取 hello_dep 而非 hello：path gem 本身不装进 `vendor/bundle`，若 path-source hello 则 installed-spec 依赖集为空，`spec_deps_nonempty` 会退化为空集相等于空集；hello 仍从 vendor/cache 安装，其 gemspec 的 `hello_dep >= 0` 使该轴非空。
  3. seed（default env + msys toolchain，native 扩展需编译）后删 `vendor/cache`（同 S5p/S5s/S6d），measured 默认 env（仅加 `CELERITE_FAST_PATH_DEBUG=1` 诊断）与 compat `CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0` 在同一目录对照。
  4. `docs/roadmap.md:184` 的 ③ 注记由「未覆盖命中后 plugin/source/native 组合、跨 ABI、Ruby 2.7.2」改为「命中腿 S5a/S6d + miss 腿 S5p/S5s/S5x 分解覆盖，跨 ABI、Ruby 2.7.2 未覆盖」；未动 `[x]/[ ]`、未动 `:168` 四句原文。
- 断言：六轴 `exit_codes_equal`、`stdout_equal`、`stderr_equal`、`spec_deps_equal`、`tree_equal`、`lock_unchanged`；`spec_deps_nonempty`（仿 S5a `:228`）；`miss_plugin_source`、`no_ruby_hit`、`exit_zero`、`compat_exit_zero` 与 CPU/RSS/IO 三条。
- 优先级断言（先实测，不猜）：本机两次独立观察（S5x-only 探针、全 bench）miss 原因均为 `plugin-index`，原文 `fast-path: install miss (plugin-index)` + `fast-path: install record miss (fingerprint-Unknown)`，hit=false。断言接受 `plugin-index`/`sources`/`record` 三码：plugin-index 门先于 source/record 判定，实测即 plugin-index；后两码是 plugin 门被绕过时的下一道门，不在本次观察中。没有把单一观察码写成唯一允许值。
- 父子红绿（父=`9fad338` 干净导出树 `.tmp-t713\parent`，仅拷入新版 harness spec）：
  - 父：`crystal spec spec/m9_bench_harness_spec.cr -e "task-713"` → `1 examples, 0 failures, 1 errors, 0 pending`；原文节选（完整 `.tmp-t713\parent-red.txt`）：
    ```text
    E

    Failures:

      1) M9 L181 benchmark harness declares S5x combined plugin/source/native boundary miss (task-713)

           Nil assertion failed (NilAssertionError)
             from C:\msys64\ucrt64\share\crystal\src\nil.cr:113:7 in 'not_nil!'
             from C:\msys64\ucrt64\share\crystal\src\nil.cr:109:3 in 'not_nil!'
             from spec\m9_bench_harness_spec.cr:459:13 in '->'

    Finished in 430.41 milliseconds
    1 examples, 0 failures, 1 errors, 0 pending
    ```
    失败点是 `matrix.find { |item| item["id"].as_s == "S5x" }.not_nil!`：父树 SCENARIOS 无 S5x，非既有路径回归。
  - 子（主树）：同命令 → `1 examples, 0 failures, 0 errors, 0 pending`（473.08 ms）。
  - 主树 m9 spec 全量：`crystal spec spec/m9_bench_harness_spec.cr` → `29 examples, 0 failures, 0 errors, 0 pending`（9.41 s）。
- bench 数字（`ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-t713\full-bench`，只跑一次，exit 0）：17 场景全 PASS，`assertions: 150 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`；report `.tmp-t713/full-bench/bench_m9_20261209T201147Z.json`。S5x：`PASS 14/14`，`med_s 1.4280`、`cpu_u_s 0.641`、`cpu_s_s 0.703`、`rss_kb 42220`、`read_B 3322878`、`write_B 295004`、`ruby_process_count 1`。
- 六轴（S5x sample 原值，measured vs compat）：exit `0/0`；stdout 两侧均以 `Bundle complete! 3 Gemfile dependencies, 3 gems now installed.` 开头，第二行均为 `Bundled gems are installed into ./vendor/bundle`；归一化 stderr 两侧均 `""`；installed-spec deps 两侧均 `["runtime:hello_dep [\">= 0\".freeze]"]`（非空）；`tree_diff []`（两侧各 16 文件，`size:sha256:mode` 全等）；Gemfile.lock SHA-256 seed=hit=compat=`96d67355142f98c5a9b3fee706d8223e3a3c9d231eef7e75aaf74cfdcfb566cc`。
- 门禁数字（2026-12-10 本地实测）：`shards build` → exit 0（2 个既有 deprecation warning，`src/celerite/cli/commands_install.cr:2585`、`:2682`）；`crystal tool format --check src spec` → exit 0 无输出；`ruby script/compat-claims-index --check` → `compat-claims: 320 claims, index up to date`（本次无 claim 变更）；`git diff --check` → 空。
- 未验证：仅 Windows x64-mingw-ucrt / Ruby 4.0.6 / Bundler 4.0.24 / Crystal 1.22.1 单机单样本；Linux/macOS 与 2.7.2 profile 未跑，ubuntu push 腿未 dispatch。本节只证明该场景覆盖的组合 miss 分解（miss 原因、六轴与 no-hit），不宣称 L168/L183/M9 通过；跨 ABI 与 Ruby 2.7.2 仍是 `docs/roadmap.md:184` 的未覆盖项。

## task-715：S5x miss 归因与 native 取证加严

- 前提：父提交 `636c85d`（HEAD==origin/main）。task-714 对 636c85d 的独立核验指出两条 caveat：`S5x.miss_plugin_source` 的原因扫描可被同一 stderr 里的 `record` miss 行满足，不能区分 `plugin-index` 与 `record`；`native_gem_seeded` 为硬编码 true。
- 判定顺序（committed blob）：`src/celerite/lock_fast_path.cr:192` plugin root 判定（`plugin-index`）先于 `:197` record 加载与 `:212` sources 判定；`src/celerite/install_fast_path.cr:107-110` 的 `install record miss` 是 Ruby 路径之后的记录铸造诊断，不是阻塞门。
- 改动（最小切片）：
  1. `fast_path_report`（`script/bench_m9.rb:1960` 起）按行解析并分开两类：`blocking_reasons`（`install miss (reason)`）、`record_miss_reasons`（`install record miss (reason)`）、`sequence`（按出现顺序的 `miss:`/`record:` token）。
  2. S5x 的 `miss_plugin_source` 断言改为：`blocking_reasons == ["plugin-index"]` 且 `sequence` 精确等于实测序列 `["miss:plugin-index", "record:fingerprint-Unknown"]` 且 hit=false。不再接受 `plugin-index`/`sources`/`record` 任一；两者同时出现时断言完整序列，不用包含关系。
  3. `native_gem_seeded` 改为从安装树取证：`hit_tree` 中必须同时存在 `specifications/native-two-1.0.0.gemspec` 与 `extensions/.../native-two-1.0.0/.../native_two.(so|dll|bundle)`；新增断言 `S5x.native_extension_seeded`（S5x 由 14 条变 15 条）。
- 实测 S5x stderr（本机；报告 `.tmp-t715/full-bench/bench_m9_20261209T205213Z.json`）：
  ```text
  fast-path: install miss (plugin-index)
  fast-path: install record miss (fingerprint-Unknown)
  ```
  `blocking_reasons=["plugin-index"]`、`record_miss_reasons=["fingerprint-Unknown"]`、`sequence=["miss:plugin-index","record:fingerprint-Unknown"]`、hit=false；`native_gem_paths=["ruby/4.0.0/extensions/x64-mingw-ucrt/4.0.0/native-two-1.0.0/native_two/native_two.so","ruby/4.0.0/specifications/native-two-1.0.0.gemspec"]`。
- 六轴（S5x sample 原值，measured vs compat）：exit `0/0`；归一化 stdout 相等；归一化 stderr 相等；installed-spec deps 两侧均 `["runtime:hello_dep [\">= 0\".freeze]"]`（非空）；`tree_diff []`；Gemfile.lock SHA-256 seed=hit=compat=`96d67355142f98c5a9b3fee706d8223e3a3c9d231eef7e75aaf74cfdcfb566cc`。
- 父子红绿（父=`.tmp-t715/parent`，636c85d 干净导出树，仅拷入新版 harness spec）：
  - 父 `crystal spec spec/m9_bench_harness_spec.cr -e "task-715"` → `1 examples, 1 failures`；原文：
    ```text
    Failure/Error: error.to_s.should eq("")

      Expected: ""
           got: "-e:8:in '<main>': blocking reasons: nil (RuntimeError)\r\n"
    ```
    （父 `fast_path_report` 没有 `blocking_reasons` 字段。）
  - 父 `crystal spec spec/m9_bench_harness_spec.cr -e "task-713"` → `1 examples, 1 failures`；原文：
    ```text
    Failure/Error: entry["assertions"].as_a.map { |assertion| assertion["id"].as_s }.should eq(expected)

      Expected: ["S5x.exit_zero",
       "S5x.miss_plugin_source",
       "S5x.native_extension_seeded",
       "S5x.no_ruby_hit",
       "S5x.exit_codes_equal",
       "S5x.stdout_equal",
       "S5x.stderr_equal",
       "S5x.spec_deps_equal",
       "S5x.spec_deps_nonempty",
       "S5x.tree_equal",
       "S5x.lock_unchanged",
       "S5x.compat_exit_zero",
       "S5x.cpu_measured",
       "S5x.rss_measured",
       "S5x.io_read_measured"]
           got: ["S5x.exit_zero",
       "S5x.miss_plugin_source",
       "S5x.no_ruby_hit",
       "S5x.exit_codes_equal",
       "S5x.stdout_equal",
       "S5x.stderr_equal",
       "S5x.spec_deps_equal",
       "S5x.spec_deps_nonempty",
       "S5x.tree_equal",
       "S5x.lock_unchanged",
       "S5x.compat_exit_zero",
       "S5x.cpu_measured",
       "S5x.rss_measured",
       "S5x.io_read_measured"]
    ```
  - 子（主树）：`-e "task-715"` 与 `-e "task-713"` 各 `1 examples, 0 failures`；全量 `crystal spec spec/m9_bench_harness_spec.cr` → `30 examples, 0 failures, 0 errors, 0 pending`（9.29 s）。
- bench 数字（`ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-t715\full-bench`，只跑一次，exit 0）：17 场景全 PASS，`assertions: 151 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`。S5x `PASS 15/15`：`med_s 1.3042`、`cpu_u_s 0.422`、`cpu_s_s 0.750`、`rss_kb 41628`、`read_B 3322878`、`write_B 295004`。
- 门禁（2026-12-10 本地实测）：`shards build` exit 0（2 个既有 deprecation warning，`src/celerite/cli/commands_install.cr:2585`、`:2682`）；`crystal tool format --check src spec` exit 0；`ruby script/compat-claims-index --check` → `compat-claims: 320 claims, index up to date`；`git diff --check` 空。
- 未验证：仅 Windows x64-mingw-ucrt / Ruby 4.0.6 / Bundler 4.0.24 / Crystal 1.22.1 单机单样本；Linux/macOS、跨 ABI、2.7.2 profile 未跑。本节只证明 S5x 的 miss 归因与 native 取证断言有真实杀伤力，不宣称 L168/L183/M9 通过。
## task-717：S5abi 跨 ABI 失效 bench 场景

- 场景：`script/bench_m9.rb` 的 SCENARIOS 新增 `S5abi`（17→18），dispatch `run_s5_cross_abi`；`spec/m9_bench_harness_spec.cr` 断言矩阵同步为 18 条。
- fast-path record schema（committed blob d635696）：`src/celerite/fast_path_store.cr:74-89` 定义 `Abi`（`:77` `getter ruby_api_version`，`:87` 三个 ABI 字段均非空才算 complete），`:100` `RuntimeRecord`，`:120` `KEYS` 含 `abi`，`:474` decision 的 ABI 对照 `{name: "ruby_api_version", local: facts.ruby_api_version, recorded: rec.abi.ruby_api_version}`。ABI 取值由 `src/celerite/resolution.cr:170-173` 的 `ruby_abi_for` 派生为 major.minor.0。
- 篡改方式：seed 一次默认环境 install 后，只把 record JSON 的 `abi.ruby_api_version` 改为 `0.0.0`；脚本断言篡改前后顶层键集与 abi 键集完全一致、值确实变化，不改 manifest、Gemfile.lock 或 eval entry。
- 实测（非崩溃）：篡改腿 exit 0，stderr 为 `fast-path: install miss (entry)`，bridge procs=1 rpc=10。原因：record 的 abi 参与 evaluation fingerprint 的 runtime 比对，`find_entry` 先于 `FastPathStore.decision` 拒绝该 record，故 store 级 `facts-mismatch:ruby_api_version` 分支在此路径不可达；断言 pin 的是实际原因 `entry`，未伪造 miss 原因。
- 恢复腿：miss 腿会重新 mint record 与 certificate，仅恢复 record 文件会 miss（observed reason `hooks`）；场景在 seed 后快照整个 `.celerite-cache`，篡改与 compat 之后再整体恢复，重跑为 hit 且 bridge procs=0 rpc=0。
- 六轴（篡改腿 vs compat：`CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0`）：exit code 相等（均 0）；归一化 stdout 相等；归一化 stderr 相等；installed-spec 依赖集相等且非空；`vendor/bundle` 的 size:sha256 树相等；Gemfile.lock SHA-256 在 seed/miss/compat/restored 四腿相同。
- 父红：在 d635696 干净导出树（用新 spec 覆盖旧 spec）运行 `crystal spec spec\m9_bench_harness_spec.cr -e "declares all eighteen"`，exit 1：
  ```
  Failure/Error: matrix.size.should eq(18)
    Expected: 18
         got: 17
  # spec\m9_bench_harness_spec.cr:238
  ```
  子树上同一 spec：`30 examples, 0 failures, 0 errors, 0 pending`。
- bench（子树，`ruby script/bench_m9.rb --runs 1`，只跑一次）：18 场景，S5abi PASS 15/15；`assertions: 166 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`；report `.tmp-scratch/bench-m9/bench_m9_20261209T214452Z.json`。
- 门禁：`shards build` 0；`crystal tool format --check src spec` 0；`ruby script/compat-claims-index --check` → `compat-claims: 320 claims, index up to date`；`git diff --check` 空。
- 未验证：只跑一次 `--runs 1`，未做多次采样稳定性；store 级 `facts-mismatch:ruby_api_version` 分支仍由既有 unit spec（`spec/m7_ruby_constraints_spec.cr:24-26`）覆盖，本 bench 不能到达它；本节不声称 L168/L183/M9 通过。
