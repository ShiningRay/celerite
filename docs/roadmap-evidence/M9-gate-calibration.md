# M9 门禁校准（task-23，2026-12-12）

## 结论

M9 `--gate` 的硬门禁改为**语义、平台无关**的一组规则：contract、fast-path 语义、
场景覆盖、unmeasured 上限（≤2/run）。绝对 wall/resources 对比与同 run 结构比值
（`GATE_NO_CHANGE_PAIRS`）一律降为 **REPORT-ONLY**：照常测量、打印
`REGRESSION_SUSPECT` / `::warning::`，但不再改变退出码。unmeasured 上限按
「declared（report 级＋场景级）＋implicit（合同要求但报告缺失）」合计计数：
**≤2 允许通过，≥3 红**；因此单个场景只删一个未声明缺失度量仍可通过（task-23
行为差异，显式披露，见「既有 spec 对齐」）。

这不是把红门禁关掉，而是把「不可复现的计时」换成「可复现的语义」：A/B 两次 run
（head `1926501`，K5 已并入）S5d 实测 5.979x（红）与 0.996x（绿），差异来自宿主，
不来自产品代码（见下表）。C 臂 head `faa04896`（K5 未入），除 K5 diff 外与 A/B
代码树等价。按旧门禁，B 的绿只是换了一台机器，不是修复；按新门禁，A/B 都 PASS，
但 5.979x 仍以 suspect 留在输出里。

## 证据：A/B/C 三次 run（A/B head `1926501`、C head `faa04896`；同 workflow；Ruby 4.0.6）

| run | job | S5d/baseline | S4/baseline | S6/baseline | S6d/baseline | S8/baseline | gate 结论 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| [48846231686](https://github.com/sparklerdao/celerite/actions/runs/48846231686) | m9-bench (ubuntu, 4.0.24) | 0.3026s/0.0506s = **5.979x** | 1.501x | 1.438x | 2.002x | 1.778x | FAIL（wall 1 violation） |
| [48846231718](https://github.com/sparklerdao/celerite/actions/runs/48846231718) | m9-bench (ubuntu, 4.0.24) | 0.0504s/0.0506s = 0.996x | 0.999x | 0.998x | 0.996x | 1.000x | PASS |
| [48847547994](https://github.com/sparklerdao/celerite/actions/runs/48847547994) | m9-bench (ubuntu, 4.0.24) | 0.3027s/0.0506s = **5.983x**（artifact 同 run） | 见 artifact | 见 artifact | 见 artifact | 见 artifact | FAIL（wall 1 violation） |

另：A/B 的 `fast_path_semantics` 全部通过（S5d/S5f/S5l/S5lf/S5a/S6d：exit=0、
`rpc=0`、`procs=0`，S5a/S6d 的 hit=true）；B 的 2.7.2 profile 腿另有采集缺失，
旧门禁把 `S5d.write_bytes missing but not declared unmeasured` 当硬失败——采集
缺口不是产品回归，新门禁将其记为 implicit unmeasured 并计入上限。

## 新规则集

硬规则（可红）：

1. `contract`：`contract.satisfied=true`；failed/known_gap 相对 baseline 不得增长。
2. `fast_path_semantics`：`S5d S5f S5l S5lf S5a S6d` 每个样本须
   `exit_code=0`、`bridge.rpc=0`、`bridge.procs=0`；样本带 `fast_path` 时
   `hit=true`。S5a/S6d 把 bridge 计数合并在 `fast_path` 对象里，规则读两种形状。
3. `unmeasured`：本 run 的 declared（report 级＋场景级）＋implicit unmeasured
   ≤ 2；超出即红。
4. `coverage`：baseline 场景必须在 report 中出现。

REPORT-ONLY 规则（永不红，但全量打印）：

- `wall` / `resources`：>2.5x 记 `REGRESSION_SUSPECT`，>1.15x（wall）/>1.25x
  （rss/io）记结构化 warning；缺失指标记 implicit unmeasured。
- `no_change`：`GATE_NO_CHANGE_PAIRS` 的 6 对结构比值 >1.0 记 suspect，仍打印
  比值与两侧绝对耗时。
- `--gate-wall-report-only` / `--gate-resources-report-only` 保留为 no-op 兼容；
  `--gate-skip-wall` 与 `--gate-cross-platform` 仍输出显式 SKIP 行（cross-platform
  下 contract/wall/resources SKIP，语义/上限/覆盖强制）。

阈值常量：`DEFAULT_GATE_WALL_TOLERANCE=1.15`、`DEFAULT_GATE_RSS_TOLERANCE=1.25`、
`DEFAULT_GATE_IO_TOLERANCE=1.25`、`GATE_ABSOLUTE_HARD_TOLERANCE=2.5`、
`GATE_UNMEASURED_LIMIT=2`。基线文件不回写。

## 验证

- `spec/m9_bench_gate_spec.cr`：20 examples, 0 failures（本地 Windows，运行命令
  `crystal spec spec/m9_bench_gate_spec.cr`）。覆盖四个红例：contract failed 增长、
  S5d `rpc=1`、未声明缺 measurement→cap、unmeasured>2；另覆盖 wall 2.6x→suspect、
  1.16x→warn、no_change 结构比超标→suspect、S5a 合并形状、saved report 端到端
  PASS、语义丢失端到端 exit 1。
- 真实 artifact 回放：m9-bench run `48783330911` 的
  `bench_m9_20261211T123349Z.json` 对新门禁 PASS（0 violations、15 warnings、
  fast_path_semantics PASS、6/6 结构对 ≤1.0）；旧门禁下该 report 的 S5d 1.998x
  仅 warn，不构成反例。

## 既有 spec 对齐（task-729 harness）

`spec/m9_bench_harness_spec.cr` 的 task-729 例改前用「wall 3.0x」当硬 violation：
旧门禁下 `gate wall` 可红，例断言 exit≠0。task-23 把 wall 降为 REPORT-ONLY 后，
该 fixture 不再产生任何硬 violation，例必然红（CI `specs (1.21.1)` 即死在此处）。
同一 fixture 还缺 `S5d/S5f/S5l/S5lf/S5a/S6d` 的 `samples`，rule e 会报
`samples missing`。改法不是放宽断言，而是换用**仍然硬**的 violation 并补齐样本：

- a1 PASS+warn：S1 wall 1.5x → exit 0、stdout 含 `evaluate: PASS`、
  `::warning::gate S1.wall_s`、`gate: PASS`；fixture 注入 rule e 所需 samples
  （exit=0、rpc=0、procs=0、fast-path hit=true）。
- a2 硬 violation：从 report 删除 S1 场景 → `gate coverage: FAIL`、
  `missing scenario S1`、`gate: FAIL`，exit≠0；断言 `should_not(be_true)`。
- a3 report-not-silent：S1 wall 3.0x → exit **0**、`gate wall: REPORT-ONLY`、
  `REGRESSION_SUSPECT`、`gate: PASS`，证明降级是「报告」而非静默。

断言仍钉死 0/1 退出码与具体 violation 名，未改成任意非零，也未删除任何断言。
改动只涉及本 PR 内的 spec fixture；`script/bench_m9.rb` 行为不变（若代码已按上述
规则工作，不另改）。本地 `crystal spec spec/m9_bench_harness_spec.cr
spec/m9_bench_gate_spec.cr`：51 examples, 0 failures。

复核口径（dalisi rev5）：`contract` 对象只有 `satisfied`/`violations`，向其添加
`failed` 键不会被 gate 读取——failed 增长判据读的是报告 `assertions.failed`
（`spec/m9_bench_gate_spec.cr:272-278` 的 failed 1→2 例）；contract 硬判另由
`contract.satisfied=false` 路径验证（同文件 `:280-285`）。故不把
「contract failed+1」写成已验证，复验以 `satisfied=false` 为准。

## 偏差与后续

- `spec/m9_bench_gate_spec.cr` 与 `script/bench_m9.rb` 同 commit：旧 spec 断言
  「>2.5x 必红」「未声明缺指标必红」「--gate-*-report-only 才降级」，与 task-23
  政策冲突；不改 spec 则 CI 恒红，故同 commit 更新，并在本文件披露。
- `.github/workflows/m9-bench.yml:207-222` 的注释仍描述 task-729 两档硬门禁；
  该文件不在本任务写入范围，未改；实际行为以 `script/bench_m9.rb` 为准，注释待
  后续任务同步。
- `probe/k44-c-arm` 远程分支已删除（C 取证完成）；`milestone/k44-ci-legs` 未改。

## §main 复跑（2026-12-12）

校准进入 main 后的端到端复跑：PR #12 squash 合并为 **`9747c80`**，在 main 上
`gh workflow run m9-bench.yml --ref main` 得 run **48907976840**。

- main head：`9747c800ce87fa2366ddb03947b6ac9ba803e653`（squash #12）
- 三腿：`ubuntu-latest / Ruby 4.0.6`、`ubuntu-latest / Ruby 4.0 / Bundler 2.7.2`
  （dispatch only）、`macos-15 / Ruby 4.0`（dispatch only），全部 completed/success
- host（Ruby 4.0.6 腿）：bundler_ref=`4.0.24`、platform=`x86_64-linux`
- artifact：`bench_m9_20261212T004659Z.json`（本 run，549 KB）

gate 原文（job 150415745009）：

```
gate wall: REPORT-ONLY 18 scenarios compared against baseline; absolute wall comparison report-only (task-23) (max S8 1.999x)
gate coverage: PASS all 18 baseline scenarios present
gate: PASS (0 violations, 0 skipped rules, 9 warnings)
```

9 warnings（本 run 实测 vs `m9-gate-baseline-linux.json`）：

| 场景 | 实测 | 基线 | 比值 |
| --- | --- | --- | --- |
| S1 | 0.2528s | 0.2015s | 1.255x |
| S3 | 0.2030s | 0.1516s | 1.339x |
| S4 | 0.2523s | 0.2018s | 1.250x |
| S5d | 0.1011s | 0.0506s | 1.997x |
| S5f | 0.1010s | 0.0506s | 1.998x |
| S5a | 0.1010s | 0.0506s | 1.996x |
| S6d | 0.1010s | 0.0506s | 1.998x |
| S7 | 0.2020s | 0.1513s | 1.335x |
| S8 | 0.1010s | 0.0505s | 1.999x |

同 run 比值：**S5d/S4 = 0.101091s / 0.252253s = 0.4007**（与 K5 前的 0.40 一致）。
S4 本 run 三样本 `0.25225/0.25225/0.25239s`，**单峰**，未出现 0.30 峰；跨 run 相对
基线仍为 **1.25x**，属 REPORT-ONLY，不阻断。

结论：**校准在 main 生效：0 violations，wall/resources 全部降报告**（不再影响退出码）。
9 条 warning 均 < 2.5x 硬线，未出现 `REGRESSION_SUSPECT`；语义硬规则（contract /
fast-path / coverage / unmeasured）在 main 上全绿。
