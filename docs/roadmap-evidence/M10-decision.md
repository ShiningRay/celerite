# M10 裁定：未启动（前置未满足、未评估）

日期：2026-12-08；基线 `5984e28`（tracked 工作树干净）。

结论：M10 未启动，维持 `docs/roadmap.md:23` 的默认架构（独立 Crystal 可执行程序 + Ruby 适配层）。本裁定按「前置未满足、未评估」记录，不是「评估后否决」；`docs/roadmap.md:192-195` 四行保持未勾。

## 1. 裁定与范围

- 对象：`docs/roadmap.md:186-197` 的 M10（可选 Ruby 原生扩展嵌入 spike）。
- 依据一（前置）：`docs/roadmap.md:188` 限定「仅在 M8/M9 后证明独立进程边界仍是主要瓶颈时」才评估嵌入。该前置未满足，见 §2。
- 依据二（证据）：「独立进程边界是主瓶颈」没有同条件 A/B、边界成本分解或纯 Ruby 启动基线支撑，见 §3。
- 口径：`docs/roadmap.md:5` —— `[x]` 只表示已有实现或场景证据，不表示里程碑达到完整产品验收。本裁定只写文档，不改任何 `- [ ]`。
- 「未启动 ≠ 评估后否决」：`docs/roadmap.md:197` 的否决分支（「否则保留独立 Crystal + Ruby 适配层并记录否决原因」）以「已评估」为前提。M10 从未启动、没有评估，也就没有否决理由。故本条不写「评估后否决」。
- 范围：只改 `docs/**`。未跑 bench；未改 `src/`、`spec/`、`.github/`、`assets/`；未改 `docs/roadmap.md:192-195` 四行。

## 2. 前置状态

- `docs/roadmap.md:168`（M8 验收：无变化 lock/install 的 Ruby 启动次数为零）未达成。默认路径实测 `procs=1 rpc=9`，三个样本一致（工件 `docs/roadmap-evidence/bench/m9-l181-20261206.json` 的 S5d 两条 `known_gap`，`generated_at=2026-12-06T21:05:48Z`）。
- 原文两处（`docs/roadmap-evidence/M9-l181-bench.md`）：
  - `:438`（task-493/495 节，S5f 种子样本）：`bridge: procs=1 rpc=9 req_bytes=2249 resp_bytes=290596`
  - `:502`（task-496 节，S5 默认形态）：`bridge: procs=1 rpc=9 req_bytes=2262 resp_bytes=290613`
- `docs/roadmap.md:183`（M9 验收）未达成，原文：「常规 `.gem` 安装只需要一次元数据读取；原生扩展仍由真实 Ruby 工具链构建；目标 fixture 的 Ruby 应用无需完整 Bundler 即可加载，且安装文件内容/权限、运行结果和失败清理与参考一致。任何性能下降或兼容回归均阻止合入。」
- `docs/roadmap.md:184` 状态注记原文：「task-467 状态：Ruby 侧读取已收敛（plain/fallback/native 1/1、4.0.24 插件 0/0、2.7.2 插件 1/0）；L168 未完成；L179 已按 task-530 裁定勾选（默认路径切 adapter，附 D-def-1..9 与强制披露）；L180、L181 已按 task-508/task-519 裁定勾选并附 D1–D9。」
- 结论：M8 与 M9 均未完成，`:188` 的「M8/M9 后」不成立。`:184` 的 L179 勾选只覆盖 adapter 路径，不改变默认路径 `procs=1` 的事实。

## 3. 现有证据能与不能

数据来源：`docs/roadmap-evidence/bench/m9-l181-20261206.json`（`--runs 3`，`generated_at=2026-12-06T21:05:48Z`，`host.git_head=5e3d7b0`，Windows x64-mingw-ucrt / Ruby 4.0.6 / Bundler 4.0.24）。median 与 S2/S3 的比值取工件字段；S5/S5f 的比值由 median 相除得到，是本任务计算，不是工件字段。

| ID | 场景 | N | median wall (s) | 比值 vs S1 |
| --- | --- | ---: | ---: | ---: |
| S1 | `bundle exec ruby app.rb`（参考） | 3 | 1.4441 | 1.0000（基准） |
| S2 | `ruby -r<adapter>/setup.rb app.rb` | 3 | 0.3010 | 0.2084（工件字段） |
| S3 | `celerite exec ruby app.rb`（默认路径） | 3 | 1.9721 | 1.3656（工件字段） |
| S5 | no-change install（默认关闭形态） | 3 | 1.8297 | 1.2670（本任务计算） |
| S5f | no-change install（快路径 opt-in） | 3 | 0.3031 | 0.2099（本任务计算） |

- S5f 仅在 `CELERITE_FAST_PATH=1` + `CELERITE_EVAL_CACHE=1` 下成立，该形态实测 `procs=0 rpc=0`（工件 `S5f.zero_rpc` / `S5f.zero_ruby_processes` 三样本全 0）。默认路径的 S5 仍是 `procs=1 rpc=9`。
- 早期另一轮（`docs/roadmap-evidence/M9-l181-bench.md:483-493`，task-496 @ `e924719`）median 与本表不同（S1 1.4318、S2 0.2218/0.1549、S3 1.3493/0.9424、S5 1.5864、S5f 0.3980）。同为单宿主 N=3 的不同时段样本；本表以入库工件为准，不与旧轮做速度比较。

逐条能/不能：

| 观察 | 能支撑 | 不能支撑 |
| --- | --- | --- |
| S2/S1 = 0.2084 | 完整 Bundler 启动可被 adapter 路径移除，wall 有量级差 | 差值来自进程边界；S2 本身就是一条 `ruby -r…` 命令（1 个 Ruby 进程），未分解 spawn 与 RPC |
| S3/S1 = 1.3656 | 默认 `celerite exec` 仍走参考 `-rbundler/setup`，不比参考快 | 边界是主瓶颈；S3 是默认路径，没有同条件 A/B |
| S5 = 1.8297 s、`procs=1 rpc=9` | 默认 no-change install 仍有 1 Ruby / 9 RPC，L168 未归零 | 9 次 RPC 的成本占比；逐 RPC 耗时与字节未测，9 次构成仍是推定 |
| S5f = 0.3031 s、`procs=0 rpc=0` | opt-in 快路径可以归零，该路径存在 | 默认路径可归零；opt-in 不等于默认，0.3031 s 不代表产品默认性能 |
| 全表 | 尚无证据表明边界是主瓶颈 | 边界不是主瓶颈，反之亦然：无同条件 A/B、无边界成本分解、无纯 Ruby 启动基线、单宿主 N=3、默认路径未归零 |

结论：现有证据只能支撑「尚无证据表明独立进程边界是主瓶颈」。它不能支撑任一方向的因果结论，也不能支撑「评估后否决」。

## 4. 复评所需实测 M1–M5

前提：先满足 `docs/roadmap.md:168`。M1–M5 须在 `:168` 达成后重测，否则测到的仍是「默认路径带 1 Ruby / 9 RPC」的形态。

- **M1 四层基线**：`ruby -e 'p 1'`、`ruby -r assets/runtime/setup.rb -e 'p 1'`、`ruby -rbundler/setup -e 'p 1'`、`bin/celerite exec ruby -e 'p 1'`；每层 wall + CPU + RSS；N≥5；Windows 与 Linux 各一宿主。
- **M2 spawn 分解**：进程 start → bridge 首 RPC 返回的时延，含 Ruby 启动、`bundler/setup` 加载与握手；`celerite exec`、S5、S5f 三形态各测。
- **M3 RPC 分解**：no-change install 的 9 次 RPC 逐次耗时与请求/响应字节。9 次构成见 `docs/roadmap-evidence/M8-batch-protocol.md:77`（`plugin_gemfile_eval`×1、`evaluate_gemfile`×1、`ruby_environment`×1、`bundler_cache_file`×1、`installed_specs`×1、`exec_plugin_hook`×4）；该构成是推定，未逐 op 实测。
- **M4 阶段分解**：把 wall 拆成装具与进程启动、Gemfile 求值/指纹、候选获取、解析、安装计划、bridge 握手、I/O 写入七段，给出绝对值与占比。
- **M5 上界计算**：`(spawn + handshake) / wall`。该比值是嵌入收益的上界；只有它能证明「边界是主瓶颈」，且须与 M1–M4 同条件。

## 5. 复评若通过的最小 spike 范围与成本估

以下为「未实测估算」，只用于复评排期，不是承诺工期。切片对应 `docs/roadmap.md:192-195`。

| 切片 | 范围 | 预估人时 | 风险 |
| --- | --- | ---: | --- |
| K1 基线复测 | M1 四层基线，Windows + Linux，N≥5 | 8–16 h | 低（脚本化可行，跨宿主需 CI） |
| K2 分解埋点 | M2 spawn + M3 逐 RPC + M4 七段 | 24–40 h | 中（bridge 首 RPC 与逐 op 计时需改装具） |
| K3 上界计算 | M5 比值与判定口径 | 4–8 h | 低 |
| K4 单热点 spike | `:192`：整批 lockfile 解析或安装计划之一，一次批量调用，禁止逐对象/逐版本 FFI | 40–80 h | 高（Crystal 链到 ruby、VALUE 生命周期、GC 保活、异常跨边界、GVL、runtime init、ABI） |
| K5 回退与分发 | `:194`：纯 Ruby fallback、feature detect、失败行为、分发 | 24–40 h | 中（fallback 与 detect 路径需差分） |
| K6 三方对比 | `:195`：standalone vs 内嵌 vs Bundler + YJIT 的 wall/CPU/RSS | 16–24 h | 中（同条件、同宿主、N≥5） |
| K7 兼容回归 | 4.0.24/2.7.2 双 profile、Rails 规模、`:183` 全部判据 | 40–80 h | 高（ABI 与平台打包） |

合计（未实测估算）：156–288 人时；K4–K7 占 120–224 h，K4 风险最高。若 M5 上界低于可感知阈值，K4–K7 不启动。

## 6. 未验证

- 未跑 bench：本文所有数字均引自入库工件与既有证据文档，没有本轮新测。
- 未做 M1–M5：四层基线、spawn 分解、逐 RPC 耗时与字节、阶段分解、上界计算全部未测。
- 平台：仅 Windows x64-mingw-ucrt 工件；Linux/macOS 未测，CI 未跑。
- 版本：仅 Ruby 4.0.6 + Bundler 4.0.24 + Crystal 1.22.1；跨版本矩阵未测。
- 默认路径未归零：`docs/roadmap.md:168` 未达成，`procs=1 rpc=9` 仍是默认形态。
- S5f 为 opt-in，不代表默认路径；其 0.3031 s 不能外推为产品默认性能。
- 未做同条件 A/B，故 §3 的「能支撑」仅指「尚无相反证据」，不是正面结论。
- 未核对 `docs/roadmap-gantt.md`、`docs/architecture.md` 是否需同步；本任务写入范围不含。
