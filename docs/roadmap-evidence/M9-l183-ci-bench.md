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
- Ubuntu/macOS：`wall` 以 `gate wall: SKIP (cross-platform)` 可见跳过（不做跨平台 wall 数值比较）；`contract` / `no_change` / `resources` / `coverage` 仍强制执行。
- 默认容差（脚本内默认）：wall `1.15x`、rss `1.25x`、io `1.25x`（跨平台未启用 wall 比较；资源容差按默认保留）。
- 未声明/未验证：Ubuntu/macOS 上 wall 绝对值与 Windows 基线可比（本次明确不比较）。

## 已知限制

- macOS leg 为 `workflow_dispatch` only（按 task-640 约束）；本次未把它改为自动触发。
- macOS 证据的 runner 可用性/调度缺口按 task-640 记录处理；本次仅修正接线与可见性。
- 基线为 Windows 单机 3-run 产物；CI 专机噪声/基线漂移需后续按 host/platform 版本化基线（本次不引入新基线）。
- 本次未跑真实 bench（`--runs 3` 耗时长）；仅做语法/spec/smoke 与门禁命令校验。

## 本地验证（原文关键行）

```text
$ ruby -c script/bench_m9.rb
Syntax OK
```

```text
$ crystal spec spec/m9_bench_gate_spec.cr
...........

Finished in 33.38 seconds
11 examples, 0 failures, 0 errors, 0 pending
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

- push 后观察（待回填 / 以 closing message 为准）：`gh run list --workflow m9-bench.yml --limit 3` / `gh run watch <id>`。
- 预期：ubuntu leg 执行 runs=3 + evaluate + gate（wall SKIP visible）；macOS leg 仅 workflow_dispatch 触发时同样执行。
