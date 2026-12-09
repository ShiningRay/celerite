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

## CI run 结论

- run `48264034209`（head `3af509c`）：失败，原因如上「首跑复盘」；已用 `--gate-cross-platform` 修正。
- 修正后的 run 待 push 后回填（`gh run list --workflow m9-bench.yml --limit 3`）。
