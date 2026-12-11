# M10 · K6 三路对比：独立进程 / 内嵌扩展 / Bundler + YJIT

- 日期：2026-12-11
- 任务：task-21（首辅派发 rev2；顺序 ①yjit 日志归类 → ②ci.yml 加 bench 步 → ③等 CI 出腿结论与 yjit 比值 → ④K6 文档）
- 分支：`milestone/k6-docs`（自 `milestone/m10` `7488c4b`）
- 门禁提交：`milestone/k44-ci-legs` `faa0489`（PR#10；ci.yml 对齐 yjit 腿 + K6 bench 步）
- 对应 roadmap 行：`docs/roadmap.md:200`（`milestone/k44-ci-legs` 上为 `:198`，该分支早于 K5 合并；`:199` 为 K5 核查注记）
- 边界：不改断言、不改 m9 基线/gate、不编数字、不宣称 M10 完成；`:200` 保持未勾。

## 0. 口径

- **A 独立进程**：**主数** m9-bench run `48815334604`（dispatch 到 `milestone/k44-ci-legs`，head `faa0489`；artifact `m9-bench-ubuntu-latest-ruby-4.0.6`，`bench_m9_20261211T153659Z.json`，`generated_at=2026-12-11T15:36:59Z`，host `x86_64-linux` / Ruby `4.0.6` / Bundler ref `4.0.24`，n=3 中位；`passed=true`、`contract.satisfied=true`、`known_gaps=21`、`unmeasured=[]`）。**旁证**：m9 run `48783330911`（Ruby `4.0.10`，CI 漂移期）仅用于说明比值量级稳定，不与 C 臂混算。collector `linux-proc-sampling`；cgroup v2 不可用（`EACCES`）→ `read_bytes` 结构性 `null`，短命后代可能漏采。
- **C Bundler + YJIT**：同一 CI 门禁提交（`faa0489`）的 yjit 腿，`script/k6_yjit_bench.rb`。两工作负载复刻 bridge 实现：`installed_specs`（`assets/bridge/server.rb:1250-1284`）与 `plugin_gemfile_eval`（`assets/bridge/server.rb:2194-2199`，fixture `spec/fixtures/bridge/batch_plugins/Gemfile`）；每臂独立子进程 `RUBY_YJIT_ENABLE=0/1`，warmup 2 + reps 5，wall=`CLOCK_MONOTONIC`，CPU=`Process.times` 差，RSS/整进程 CPU 取 `/usr/bin/time -v`（Linux 下界）。
- **B 内嵌扩展**：无实测（见 §2）。

## 1. A 独立进程（m9-bench run 48815334604，Ruby 4.0.6，同门禁 `faa0489`）

| 场景 | wall s | CPU user+sys s | RSS peak KB | write B | bridge procs/rpc |
|------|--------|----------------|-------------|---------|------------------|
| S1 `bundle exec` 参考 | 0.2523 | 0.18+0.04 | 21996 | 0 | not-sampled |
| S3 `celerite exec` 默认 | 0.2023 | 0.14+0.04 | 54992 | 4096 | not-sampled |
| S4 冷安装 | 0.2526 | 0.18+0.04 | 56472 | 32768 | — |
| S5 无变化安装 | 0.1011 | 0.04+0.01 | 20324 | 4096 | 0 / 0 |
| S5d 默认路径无变化安装 | 0.1012 | 0.04+0.01 | 20968 | 4096 | 0 / 0 |
| S5l 无变化 lock（默认路径） | 0.1011 | 0.01+0.00 | 18856 | 8192 | 0 / 0 |
| S6 原生扩展安装+加载 | 0.5071 | 0.35+0.11 | 90480 | 2379776 | — |
| S6d 默认路径无变化原生扩展 | 0.1012 | 0.04+0.01 | 20400 | 8192 | 0 / 0 |
| S8 磁盘写入 | 0.1012 | 0.04+0.01 | 20408 | 4096（冷装 `cold_write=53248`） | — |

同 run 同宿主比值（同一 Ruby 4.0.6，与 C 臂同版本）：

- S3/S1 = **0.802**（默认 `celerite exec` 比 `bundle exec` 快约 20%）
- S5d/S4 = **0.401**（无变化安装比冷装快 2.5×）
- S6d/S6 = **0.200**（无变化原生扩展比冷装快 5.0×）
- S8：冷装写 53248 B，无变化写 4096 B（约 13× 少写）。

旁证（旧 run `48783330911`，Ruby 4.0.10）：S3/S1=0.837、S5d/S4=0.399、S6d/S6=0.199——比值与主数差 ≤4%，且该 run 的 `S4.write_bytes=4096` 是 write 低位离群（roadmap `:187` 已记 write_bytes 跨 runner 噪声 4096–61440；主数 S4=32768），故旧数只作量级旁证。

限制：S1/S3/S4/S6 的 bridge RPC 为 `not-sampled`（短命进程落在采样窗外）；RPC 计数另见 `M10-measurements.md`（exec-bridge 2 RPC / compat 11 RPC）与 S5 的 `procs=0 rpc=0`，本表不重复推导。

## 2. B 内嵌扩展：不可测

- K4.1（`docs/roadmap-evidence/M10-k41-minimal-loop.md:106-142`）：Crystal 宿主嵌入 CRuby 4.0.6 三假设全败——H1 工具链/CRT 推翻（mingw-ucrt gcc 宿主成功 `init_ok`/`eval=2`）；H2 故障收敛于 `rb_w32_sysinit` 的 `C0000005 at 0x38`（`ruby_init_stack` 正常返回）；H3 替代入口 `ruby_sysinit`/`ruby_setup` 同崩。裁断：判据 A 在 Windows 本机**不可行**（非「暂未调通」）；Windows 嵌入项「移 CI 腿」未完成（无 Linux/macOS embed spike）。
- 因此本机无同条件嵌入 A/B；B 记「**不可测**」，不给占比、不推算收益。
- K4.3 已按裁断转常驻 Ruby worker；K4.3b CLI 开关实测**负收益 7–10×**（`docs/roadmap.md:199`：热 5.5–7.4 s vs 冷 0.55–0.87 s；默认 `%TEMP%` 下 worker bind `EACCES`、`fallback=timeout`），说明常驻/嵌入路径的可得收益尚未在真实命令兑现。
- K4.0 分解（`M10-k40-installed-specs-decomposition.md`）：`installed_specs` 温边际 459.7 ms 中 `Marshal.dump`+`load` 458.4 ms（96.1%）——嵌入后若保留 Ruby Marshal 往返，收益不成立。

## 3. C Bundler + YJIT（`faa0489` 同 run，双路径）

实测（`faa0489` CI）：同一 CI run `48808065501` 的 `yjit` 腿（job `150063754783`，成功；日志经 API 取回），Ruby `4.0.6 +YJIT +PRISM [x86_64-linux]`，warmup 2 / reps 5。

| 工作负载 | off wall µs | on wall µs | ratio wall | off CPU µs | on CPU µs | ratio CPU | YJIT 观测 |
|----------|-------------|------------|------------|------------|-----------|-----------|-----------|
| `installed_specs` | 179.15 | 129.90 | 0.7251 | 177.00 | 121.00 | 0.6836 | disabled/enabled，observed=8 |
| `plugin_gemfile_eval` | 92.52 | 225.22 | 2.4342 | 90.00 | 222.00 | 2.4667 | disabled/enabled，observed=1 |

判读：`installed_specs` 上 YJIT 把壁钟降到 72.5%（−27.5%）、CPU 降到 68.4%；`plugin_gemfile_eval` 上 YJIT 反而 2.43× 慢（单次观测、observed=1，样本 `225.2` µs 是 5 个样本中位，波动 92.5–225.2 µs 需复测，不外推）。两路径分开给值，不合并成单一「YJIT 收益」。

同 run 的 `yjit` 腿 spec：`2066 examples, 0 failures, 0 errors, 84 pending`（装具修复前为 `2060 examples, 28 failures`，28 项四类全部归零；证据：PR#10 run `48808065501` 的 `yjit` 腿日志，job `150063754783`）。

## 4. 成本对比（兼容维护 / ABI / 分发）

| 路径 | 兼容维护 | ABI | 分发 |
|------|----------|-----|------|
| 独立进程（现状） | 现有差分矩阵（M8/M9 各 D1–D9 披露），Crystal 与 Ruby 各自演进 | 单一 Ruby ABI 由 bridge 进程承载；跨 ABI 需重装/重编平台件（K4.4 条件可装三条未测） | 平台自包含 `.gem`（K4.4 §4 一次性 GEM_HOME 冒烟），无 C 扩展编译链要求 |
| 内嵌扩展 | 高：Crystal⇄CRuby 生命周期/GC/异常/GVL 未评估（K4.1 本机不可行，CI 腿未做） | 随 Ruby ABI × 编译器 × 平台组合爆炸（H1 仅证明 CRT 非原因） | 每平台每 ABI 二进制 + 工具链；Windows 需 MSVC/ucrt 组合验证 |
| Bundler + YJIT | 低：Ruby 内建，仅 CI bench 步 + 本档复刻负载 | 随 Ruby 版本（YJIT 3.3+ 内建；4.0 可用） | 无额外平台件；收益仅覆盖 Ruby 侧负载，不改变 Crystal 边界成本（candidate-fetch 等） |

K4 成本：`M10-decision.md:72` 的 40–80 h 粗估已作废，`M10-plan.md` 细化关键路径 100–192 h、K4–K7 124–232 h（见 `docs/roadmap.md:204` task-740 注）。

## 5. 结论与建议

- A 已具备可复现 CI 数（run `48815334604` gate 绿；S3/S1=0.802、S5d/S4=0.401、S6d/S6=0.200，Ruby 4.0.6，与 C 同版本）。
- B 不可测（K4.1 本机不可行 + CI 嵌入腿未完成），不支持任何「嵌入收益」结论。
- C 双路径：`installed_specs` YJIT wall 0.7251×/CPU 0.6836×（有收益）；`plugin_gemfile_eval` wall 2.4342×/CPU 2.4667×（YJIT 更慢，单次观测需复测）。收益只覆盖 Ruby 侧负载，不能抵消 Crystal 边界成本；维持 `docs/roadmap.md:23` 的独立 Crystal + Ruby 适配层仍是默认结论，是否继续嵌入式投入按 `:200` 的成本栏另判。
- 本档不勾 `:200`、不宣称 M10 完成；`:192-195` 与 `:200` 均未达成。

## 6. 强制披露

- D1：A 与 C 不同宿主/不同负载（A 为 m9 bench 场景，C 为 bridge op 复刻），不可直接相除。
- D2：C 为进程内微负载（warmup 2/reps 5），非端到端 CLI；YJIT 收益不含进程启动与 handshake。
- D3：A 的 cgroup v2 不可用（`EACCES`），`read_bytes` 结构性 `null`，短命后代可能漏采。
- D4：S1/S3/S4/S6 的 bridge RPC 为 `not-sampled`。
- D5：单 CI runner、单次运行；A/C 同为 Ruby 4.0.6（A run `48815334604`，C run `48808065501`），跨平台未测。
- D6：本机 Windows smoke 的 YJIT 为 `unavailable`（Ruby 4.0.6），C 数仅 Linux CI。
- D7：`plugin_gemfile_eval` 的 on 臂 5 个样本跨度 92.5–225.2 µs（`observed=1`），单 run 单宿主，2.43× 只作「无收益」证据，不作精确倍数；`installed_specs` `observed=8`。
- D8：C 的 CPU 为子进程 `Process.times` 差、wall 为 `CLOCK_MONOTONIC`，未扣进程启动；RSS 字段本次未采样（`parent=nil`），故 C 无 RSS 数，A 的 RSS 见 §1。
- D9：旧 A run `48783330911` 解析到 Ruby 4.0.10（CI 钉版前的漂移），主数已换为 4.0.6 的 `48815334604`；两者不混算，旧数仅作比值量级旁证。A 的 `write_bytes` 存在 runner 噪声（旧 S4=4096、新 S4=32768，roadmap `:187` 记 4096–61440），IO 轴只作量级参考。
