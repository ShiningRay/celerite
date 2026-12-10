# M10 M1 四层 Ruby 启动基线测量

任务：task-711（工部尚书 gongbu-t711）。日期：2026-12-10。
层定义出自 [`M10-decision.md:57`](M10-decision.md)，四层命令原文照录，未改层。

本文件只是**本机单次会话的测量记录**：不是 M10 验收，不证明「独立进程边界是主瓶颈」，不外推 bridge 收益，也不表示 M10 完成。
按 [`M10-decision.md:55`](M10-decision.md)，M1–M5 本应在 `docs/roadmap.md:168` 达成后重测；本次测量在 `:168` 未达成时进行，测到的是当前形态，不是 `:168` 达成后的形态（见 [`M10-decision.md`](M10-decision.md) §2）。

## 环境与条件

| 项 | 值 |
| --- | --- |
| 平台 | Windows x64-mingw-ucrt（单宿主；Linux 宿主未测） |
| Ruby | `ruby 4.0.6 (2026-07-14 revision 03b6d3f889) +PRISM [x64-mingw-ucrt]` |
| Bundler | 4.0.24 |
| celerite HEAD | `dedd7d484f106021df0eb3d63415daae52c3a2c8`（与 origin/main 同，task-709 提交） |
| `bin/celerite.exe` | 本任务先跑 `shards build`（exit 0），产物存在，与 HEAD 对齐 |
| 工作目录 | 仓库根 `celerite`（另有一组补充测量在 `$env:TEMP\m10-bundle-probe`，见 §4） |
| 采样 | 每层 1 次 warmup（丢弃）后 N=9 次；取中位数 |
| 冷/暖 | 暖态：warmup 之后、OS 文件缓存已热；不是冷启动 |
| 负载控制 | 无。单会话前台串行测量，未隔离后台负载 |
| PATH | `C:\msys64\ucrt64\bin;C:\msys64\usr\bin;` 前置 |
| 仓库根 Gemfile | 不存在（仓库根及祖先目录均无 Gemfile） |

口径：
- wall_s：`time.perf_counter()` 包住进程创建到退出（含进程创建与 I/O 管道读取）。
- cpu_user_s / cpu_system_s：Windows Job 对象 `TotalUserTime` / `TotalKernelTime`，覆盖该层整个进程树（含 `celerite exec` 派生的 ruby 子进程）；单进程层即该进程。
- RSS：轮询直接进程工作集得到的峰值（约 5 ms 间隔）。另记 Job `PeakJobMemoryUsed`（提交内存峰值，不是 RSS），单列为 job_peak_mem。
- 全部样本的原始 JSON 由测量脚本输出；本文件只列 wall 全样本与 CPU/RSS 汇总。

## 1. L1：`ruby -e 'p 1'`

- 命令：`ruby -e 'p 1'`
- 有效性：9/9 次 exit 0，stdout 均为 `1`。
- **中位数 wall：0.1583 s**
- 全部样本（s）：`[0.1578, 0.1553, 0.7687, 0.1645, 0.1583, 0.1693, 0.1575, 0.1545, 0.1590]`
- cpu_user 中位数：0.0625 s；cpu_system 中位数：0.0781 s
- RSS 峰值工作集：18,194,432 B（约 17.4 MiB）；job_peak_mem：53,526,528 B
- 备注：第 3 个样本 0.7687 s 为明显离群，未剔除；中位数不受其影响。

## 2. L2：`ruby -r assets/runtime/setup.rb -e 'p 1'`

- 命令（原文）：`ruby -r assets/runtime/setup.rb -e 'p 1'`
- 有效性：**0/9 次成功**，全部 exit 1。错误：

  ```
  <internal:C:/Ruby40-x64/lib/ruby/4.0.0/rubygems/core_ext/kernel_require.rb>:139:in 'Kernel#require':
  cannot load such file -- assets/runtime/setup.rb (LoadError)
  ```

- 中位数 wall：0.6850 s（样本 `[0.6742, 0.6839, 0.6776, 0.6850, 0.6702, 0.6948, 0.7561, 0.6956, 0.7024]`）。这是「启动到报错」的耗时，**不是有效基线**。
- 直接进程 RSS 峰值工作集：20,717,568 B；CPU 不记（无有效运行）。
- 诊断：Ruby 的 `-r` 按 `$LOAD_PATH` 查找，仓库根不在 load path，相对路径须写 `./assets/runtime/setup.rb`。另测 `ruby -r ./assets/runtime/setup.rb -e 'p 1'` 也失败：`celerite-runtime: CELERITE_RUNTIME_ROOT is required`（[`assets/runtime/setup.rb`](../../assets/runtime/setup.rb) 需要 `CELERITE_RUNTIME_ROOT` 与 runtime manifest 环境）。
- 结论：文档原命令在本仓库根不可运行；本任务未提供 runtime root/manifest，故 **L2 未测得有效数字**。

## 3. L3：`ruby -rbundler/setup -e 'p 1'`

- 命令：`ruby -rbundler/setup -e 'p 1'`
- 有效性：9/9 次 exit 0，stdout 均为 `1`（仓库根无 Gemfile，Bundler 4.0.24 下该命令仍正常退出）。
- **中位数 wall：0.2210 s**
- 全部样本（s）：`[0.2180, 0.2181, 0.2295, 0.2210, 0.2293, 0.2301, 0.2196, 0.2248, 0.2130]`
- cpu_user 中位数：0.0938 s；cpu_system 中位数：0.1094 s
- RSS 峰值工作集：20,385,792 B（约 19.4 MiB）；job_peak_mem：56,324,096 B

## 4. L4：`bin/celerite exec ruby -e 'p 1'`

### 4a. 文档原命令，仓库根

- 命令：`bin/celerite.exe exec ruby -e 'p 1'`
- 有效性：**0/9 次成功**，全部 exit 10，stderr `Could not locate Gemfile`。
- 中位数 wall：0.0341 s（样本 `[0.0342, 0.0339, 0.0331, 0.0334, 0.0337, 0.0341, 0.5685, 0.0350, 0.0347]`）。这是「启动到报错」的耗时，**不是有效基线**。
- 直接进程 RSS 峰值工作集：14,888,960 B。
- 结论：`celerite exec` 需要 Gemfile；仓库根没有，故原命令在本仓库根不可运行。

### 4b. 补充变体（明确不是文档原层）：临时目录 + 空 Gemfile

为取得第四层可运行的数字，在 `$env:TEMP\m10-bundle-probe` 建空 `Gemfile` 后重测同一命令；同目录同时重测 L1、L3 作对照。**这是补充变体，不是 `M10-decision.md:57` 的原条件。**

| 层 | 命令 | 有效 | 中位数 wall (s) | cpu_user 中位 (s) | cpu_system 中位 (s) | RSS 峰值工作集 (B) | job_peak_mem (B) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| L1' | `ruby -e 'p 1'` | 9/9 | 0.1491 | 0.0781 | 0.0625 | 18,153,472 | 53,473,280 |
| L3' | `ruby -rbundler/setup -e 'p 1'` | 9/9 | 0.3630 | 0.1563 | 0.2031 | 25,575,424 | 62,300,160 |
| L4' | `bin/celerite.exe exec ruby -e 'p 1'` | 9/9 | **0.7745** | 0.3438 | 0.4375 | 16,850,944 | 133,177,344 |

- L4' 全部样本（s）：`[1.3174, 0.7732, 0.7606, 0.7638, 0.7819, 1.3880, 0.7691, 0.7951, 0.7745]`
- L3' 全部样本（s）：`[0.3645, 0.3836, 0.3593, 0.3715, 0.3579, 0.4606, 0.3616, 0.3463, 0.3630]`
- L1' 全部样本（s）：`[0.1578, 0.1423, 0.1491, 0.1476, 0.1582, 0.1515, 0.1474, 0.1436, 0.1537]`
- L2' 在该目录仍失败（无 `assets/runtime/setup.rb`），不计。
- L4' 的 RSS 工作集只是 celerite 直接进程（约 16.1 MiB）；ruby 子进程体现在 job_peak_mem（约 127 MiB 提交内存峰值）。两者口径不同，不可混用。

## 汇总（有效基线）

| 层 | 可运行 | 中位数 wall (s) | 条件 |
| --- | --- | ---: | --- |
| L1 `ruby -e` | 是 | 0.1583 | 仓库根 |
| L2 `ruby -r setup` | 否（需 runtime root/manifest，且原文缺 `./`） | — | 仓库根 |
| L3 `ruby -rbundler/setup` | 是 | 0.2210 | 仓库根（无 Gemfile） |
| L4 `celerite exec` | 否（仓库根无 Gemfile） | — | 仓库根 |
| L1' 对照 | 是 | 0.1491 | 临时目录 + 空 Gemfile |
| L3' 对照 | 是 | 0.3630 | 临时目录 + 空 Gemfile |
| L4' 补充 | 是 | 0.7745 | 临时目录 + 空 Gemfile |

## 能支撑与不能支撑

- 能支撑：本机本会话内，`ruby -e` 启动量级约 0.15 s；空 Gemfile 下 `bundler/setup` 约 0.36 s；`celerite exec ruby -e` 约 0.77 s；`celerite exec` 的进程树提交内存峰值约 127 MiB。
- 不能支撑：不能据此算 M5 上界，不能证明或否定「独立进程边界是主瓶颈」，不能外推内嵌 Ruby 的收益，不能代表其它宿主、Ruby/Bundler 版本或冷启动，也不是 M10 验收。

## 未验证

- Linux 宿主未测（文档要求 Windows 与 Linux 各一宿主）。
- L2 未测得有效数字：缺 `CELERITE_RUNTIME_ROOT` 与 runtime manifest；文档原命令的相对 require 也缺 `./`。
- L4 只在补充变体（临时目录 + 空 Gemfile）测得；文档原命令在仓库根失败。
- CPU 为 Job 账户总量、RSS 为轮询工作集峰值，不是硬件性能计数器级别的权威值；未做统计检验。
- 未做冷启动、未变 Ruby/Bundler 版本、未隔离后台负载；N=9 单会话一次。
- `docs/roadmap.md:168` 前置未达成，故本次不是该文档要求的「`:168` 达成后」复测。

## task-719

T1 骨架：`script/spike_m10.rb`（M1 可跑，M2–M5 仅声明）与 `src/celerite/bridge/client.cr` 的 `CELERITE_BRIDGE_TRACE` 插桩。本机 Windows x64-mingw-ucrt、Ruby 4.0.6、HEAD `1e65b87`。不是 M10 验收，不代表 K4–K7 启动。

### 插桩点与环境变量

- 唯一 RPC 漏斗 `Client#request`（`src/celerite/bridge/client.cr:1634`）外包 `BridgeTrace.measure(op)`（`client.cr:1635-1657`）；op 即 wire op 名，计时覆盖请求写入、响应读取与解析。
- `BridgeTrace` 模块 `client.cr:123-163`：默认关闭；`CELERITE_BRIDGE_TRACE` 未设、空串或 `"0"` 为关，其它值为开。
- `CELERITE_BRIDGE_TRACE` 已加入 `EvaluationCache::IGNORED_ENVIRONMENT`（`client.cr:296`；同列 `CELERITE_BRIDGE_STATS :292`、`CELERITE_BRIDGE_SERVER :304`），指纹不随开关变化。
- 输出格式固定：`celerite-trace: <op> <elapsed_ms>`，毫秒三位小数，写 stderr 并 flush（`client.cr:159-160`）。关闭时不写任何字节，`request` 的返回值与异常路径不变。

### 父子红绿

父 `1e65b87` 干净导出（`git archive 1e65b87 src spec shard.yml` + 工作树 `lib` junction），复制新 spec 后：

```
In spec\m10_bridge_trace_spec.cr:72:10
 72 | describe Celerite::Bridge::BridgeTrace do
               ^----------------------------
Error: undefined constant Celerite::Bridge::BridgeTrace
```

`crystal spec` exit 1；父树无 `script/spike_m10.rb`（Test-Path False）。

子树：

- `crystal spec spec/m10_bridge_trace_spec.cr`：3 examples, 0 failures。覆盖：常量在 `IGNORED_ENVIRONMENT` 且开关前后 `environment_signature` 相同；开启时每 RPC 一行、op 依次为 `ping`、`ruby_environment`；关闭（未设与 `"0"`）时同一项目两次 `lock` 的 exit/stdout/stderr 逐字节相同且无 trace 行。
- 相关套件 `spec/bridge/client_spec.cr spec/m8_bridge_stats_spec.cr spec/m8_eval_cache_state_spec.cr spec/m8_eval_fingerprint_cache_spec.cr spec/m8_eval_cache_store_spec.cr spec/m8_bridge_reuse_spec.cr spec/m8_bridge_proto_spec.cr spec/m8_plan_cache_spec.cr spec/m10_bridge_trace_spec.cr`：106 examples, 0 failures。

### spike M1 实跑

`ruby script/spike_m10.rb --runs 5 --warmup 1 --timeout 60`（N=5 取中位；win32-process-sampling）：

| 层 | 命令 | 有效 | wall (s) | CPU user | CPU sys | RSS (KB) |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| L1 | `ruby -e 'p 1'` | 是 | 0.1623 | 0.0625 | 0.0781 | 17612 |
| L2 | `ruby -r assets/runtime/setup.rb -e 'p 1'` | 否 | 0.6833 | 0.1562 | 0.5156 | 20092 |
| L3 | `ruby -rbundler/setup -e 'p 1'` | 是 | 0.2166 | 0.0625 | 0.1406 | 19700 |
| L4 | `bin/celerite exec ruby -e 'p 1'` | 否 | 0.0824 | 0.0156 | 0.0156 | 14520 |

- L2 无效：5/5 `exit_code=1`，`cannot load such file -- assets/runtime/setup.rb (LoadError)`（原文缺 `./`，且需 runtime root/manifest）。
- L4 无效：5/5 `exit_code=10`，`Could not locate Gemfile`（仓库根无 Gemfile）。
- 与 task-711 的 M1 记录方向一致（L1/L3 有效，L2/L4 在原命令下不可用）；exit 1 表示有层无效，不是脚本崩溃。
- 机器可读：`--format json` 或 `--output <path>`；条件记录含 `RUBY_DESCRIPTION`、`ruby_platform`、`git_head`、`git_branch`、`git_dirty`、platform、collector、workdir 与完整命令。

### bench 与门禁

- `ruby script/bench_m9.rb --runs 1`：18 场景全 PASS，`166 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`，exit 0。单样本中位（`--runs 1`，仅供回归，不作容量结论）：S1 0.8151 s、S4 cold install 1.2952 s、S5 0.2155 s、S5d 0.2166 s、S6 native extension 4.4535 s。报告 `.tmp-scratch/bench-m9/bench_m9_20261209T221610Z.json`。
- `shards build` exit 0；`crystal tool format --check src spec` exit 0；`ruby script/compat-claims-index --check` → `compat-claims: 320 claims, index up to date`；`git diff --check` 空。

### 未验证 / 未做

- 只测了 Windows 宿主；M1 定义要求 Windows 与 Linux 各一宿主，Linux 未测。
- M2–M5 只有声明（owner T3/T4），未测量；trace 目前只有 op 与耗时，没有 request/response 字节数；M5 阈值待裁断，脚本不输出通过/失败。
- 未跑全量 `crystal spec`；只跑了上述相关套件。
- 不是 M10 完成，也不是 `docs/roadmap.md:168` 的验收。

## task-721

任务：task-721（工部尚书 gongbu-t721），M10 的 T3「M2/M3 测量」。本机 Windows x64-mingw-ucrt，Ruby 4.0.6；测量时工作树基于 HEAD `b458f5e`，唯一未提交改动是 `script/spike_m10.rb`（JSON conditions 记 `git_dirty=true`）。本节不是 M10 验收，不判 K4–K7 启动，不判 M5 阈值。

### 定义出处与口径

- M2 定义原文 [`M10-decision.md:58`](M10-decision.md)：进程 start → bridge 首 RPC 返回，覆盖 Ruby 启动、bundler/setup 加载与握手；三形态 celerite exec、S5、S5f。
- M3 定义原文 [`M10-decision.md:59`](M10-decision.md)：no-change install 的 9 次 RPC 逐次耗时与请求/响应字节（9 次构成引 `M8-batch-protocol.md:77`，原文已注明是推定）。
- 三形态订正（task-704 结论，不是新定义）：task-622 后 S5/S5f 的默认形态在 bridge 启动前就 fast-path hit，0 RPC，「首 RPC 等待」不存在。故本轮实际测三形态：① exec+bridge（非默认形态：bridge 由可执行文件相对路径解析）；② compat install（`CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0`）；③ hit（默认 install，0 RPC，上界退化为 spawn）。S5/S5f 的默认形态即第③形，未另跑。
- 采集：`CELERITE_BRIDGE_TRACE=1`，stderr 每 RPC 一行 `celerite-trace: <op> <elapsed_ms>`。`first_rpc_ms` = t0（spawn 前）到首行到达，含 stderr 管道读取调度，是上界；`spawn_ms` = `Process.spawn` 调用本身；`handshake_ms` = `first_rpc_ms - spawn_ms`。
- 条件：Ruby `4.0.6 (2026-07-14 revision 03b6d3f889) +PRISM [x64-mingw-ucrt]`；宿主 Windows PowerShell 5.1；Bundler profile 4.0.24（默认）与 2.7.2（`CELERITE_PROFILE_BUNDLER_VERSION=2.7.2`，`CELERITE_REFERENCE_BUNDLER_LIB=C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-2.7.2/lib`）；命令 `ruby script/spike_m10.rb --mode m2m3 --runs 5 --format json --output .tmp-scratch/spike-m10/m2m3.json`。
- 样本：每形态/每 profile N=5，每次都是独立新种子目录（seeded hello app），取中位数；M2/M3 不套用 M1 的 warmup。完整样本 JSON 在测量产物 `.tmp-scratch/spike-m10/m2m3.json`（未提交）。

### M2 实测（N=5 中位）

| 形态 | 有效 | exit | RPC/次 | wall_ms | spawn_ms | first_rpc_ms | handshake_ms | 首 op |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| exec-bridge | 5/5 | 0 | 2 | 620.4 | 8.8 | 305.5 | 287.3 | ruby_environment |
| compat | 5/5 | 0 | 11 | 1069.5 | 8.4 | 328.7 | 320.1 | plugin_gemfile_eval |
| hit | 5/5 | 0 | 0 | 226.1 | 10.3 | null | null | — |

- hit：5/5 `fast-path: install hit (digest=cc2bfd2ec0e5)`，bridge stats `procs=0 rpc=0 req_bytes=0 resp_bytes=0`；无 RPC，first/handshake 为 null，M5 的 handshake 项不存在（上界只剩 spawn）。
- exec-bridge 的 op（5 次相同）：`ruby_environment, evaluate_batch`；bridge stats `procs=1 rpc=2 req_bytes=293 resp_bytes=3874`。
- compat 的 op 构成与 M3 同一批样本（见下）。

### M3 实测（N=5 中位；compat 形态）

两个 profile 都可跑：4.0.24 默认 profile、2.7.2 兼容 profile。

| profile | RPC/次 | 构成稳定 | Σ op 中位 ms | req_bytes | resp_bytes |
| --- | ---: | --- | ---: | ---: | ---: |
| 4.0.24 | 11 | 是（5/5） | 888.7 | 3147 | 294105 |
| 2.7.2 | 11 | 是（5/5） | 923.6 | 3327 | 294198 |

4.0.24 每 op：

| op | 次数/轮 | 中位 ms | 最小 | 最大 | 占比 |
| --- | ---: | ---: | ---: | ---: | ---: |
| installed_specs | 1 | 476.8 | 467.1 | 589.6 | 0.536 |
| plugin_gemfile_eval | 1 | 294.2 | 287.0 | 299.2 | 0.331 |
| evaluate_batch | 1 | 59.7 | 56.7 | 65.0 | 0.067 |
| read_gem_spec | 2 | 38.8 | 2.5 | 78.2 | 0.044 |
| ruby_environment | 1 | 19.0 | 17.8 | 25.0 | 0.021 |
| exec_plugin_hook | 5 | 0.3 | 0.2 | 102.7 | 0.000 |

2.7.2 每 op（中位 ms / 占比）：installed_specs 500.2 / 0.542；plugin_gemfile_eval 297.0 / 0.322；evaluate_batch 68.1 / 0.074；read_gem_spec 37.7 / 0.041；ruby_environment 19.4 / 0.021；exec_plugin_hook 1.1 / 0.001。

- op 构成（顺序，两个 profile 均 5/5 相同）：`plugin_gemfile_eval, ruby_environment, evaluate_batch, exec_plugin_hook, installed_specs, read_gem_spec, read_gem_spec, exec_plugin_hook, exec_plugin_hook, exec_plugin_hook, exec_plugin_hook`。
- 实测 **11** 次，与 `M10-decision.md:59` 所引 9 次构成不同：`evaluate_batch` 而非 `evaluate_gemfile`；无 `bundler_cache_file`；`read_gem_spec` ×2；`exec_plugin_hook` 实测 5 次而非 4 次。不改定义，只登记差异，以本轮实测为准。
- 占比以「各 op 中位之和」为分母，是近似分解，不是对总 wall 的精确拆分。
- 每 op 的 request/response 字节不可得：trace 行只有 op 与 elapsed_ms（`client.cr:159`）；上表字节是 `CELERITE_BRIDGE_STATS` 的整轮合计。

### trace 完整性交叉核对

- 每个样本 `CELERITE_BRIDGE_STATS` 的 `rpc=` 与 trace 行数逐一相等：exec-bridge 2/2、compat 11/11、hit 0/0、4.0.24 11/11、2.7.2 11/11。未见漏 op、重复计时或关闭不干净；未改 `src/celerite/bridge/client.cr`。
- `exec_plugin_hook` 的最大值（102.7 / 124.2 ms）远高于中位（0.3 / 1.1 ms）：单次离群，未剔除，中位不受影响。

### 父子红绿

父 `b458f5e` 干净导出 `script/`（`git archive b458f5e script`）后运行同一命令：

```
$ ruby .tmp-t721-parent/script/spike_m10.rb --mode m2 --dry-run --format json
spike_m10: unknown argument: --mode
try: ruby script/spike_m10.rb --help
$ echo $?
2
```

子树（本工作树）同一命令 exit 0，JSON 含 `"forms": ["exec-bridge", "compat", "hit"]`、`"metrics": ["wall_ms", "spawn_ms", "first_rpc_ms", "handshake_ms", "first_rpc_elapsed_ms", "rpc_count"]` 与 `"sample_schema"`；`--mode m3 --dry-run` 含 `"profiles": ["4.0.24", "2.7.2"]` 与 `"op_schema": ["op", "count_per_run", "median_ms", "min_ms", "max_ms", "share"]`。

### 门禁与实跑

- `crystal spec spec/m10_bridge_trace_spec.cr`：3 examples, 0 failures（trace 行为未变）。
- `crystal tool format --check src spec`：exit 0。
- `ruby script/compat-claims-index --check`：`compat-claims: 320 claims, index up to date`。
- `ruby -c script/spike_m10.rb`：Syntax OK；`git diff --check`：空。
- 未跑全量 `crystal spec`。

### 未验证 / 未做

- 只测 Windows 宿主；M2/M3 未在 Linux/macOS 测。
- 每形态/每 profile N=5、单会话；未隔离后台负载，未做统计检验。`first_rpc_ms` 含管道读取调度，是上界而非精确 RPC 返回时刻。
- M3 的 per-op request/response 字节未测得（trace 不输出），只有整轮合计。
- 2.7.2 profile 只测了 no-change compat 形态，未覆盖它的 6 项 known_gap 断言。
- 未做 M4/M5；不判 M5 阈值，不判 K4–K7，不代表 M10 完成。

## task-724

任务：task-724（工部尚书 gongbu-t724），M10 的 T4「M4 阶段分解 + M5 上界计算」。本机 Windows x64-mingw-ucrt，Ruby 4.0.6；测量时工作树基于 HEAD `d201348`，未提交改动为本任务的 `src/celerite/phase_trace.cr`、若干插桩文件与 `script/spike_m10.rb`（JSON conditions 记 `git_dirty=true`）。本节不是 M10 验收，不启动 K4–K7。

### 定义出处与口径

- M4 定义原文 [`M10-decision.md:60`](M10-decision.md)：把 wall 拆成装具与进程启动、Gemfile 求值/指纹、候选获取、解析、安装计划、bridge 握手、I/O 写入七段，给出绝对值与占比。
- M5 定义原文 [`M10-decision.md:61`](M10-decision.md)：`(spawn + handshake) / wall`，是嵌入收益的上界；只有它能证明「边界是主瓶颈」，且须与 M1–M4 同条件。本节不据 M5 写结论，只出数字与判定表。
- M4 开关：`CELERITE_PHASE_TRACE`，语义与 `CELERITE_BRIDGE_TRACE` 一致（未设/空串/`"0"` 关，其余开）；默认关且零输出。每段打印一行 `celerite-phase: <name> <elapsed_ms>`（毫秒三位小数）到 stderr 并 flush。
- M4 命令：`ruby script/spike_m10.rb --mode m4 --runs 5 --output .tmp-scratch/m4.json`；形态为 no-change install 的 compat 形态（`CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0`）加 `CELERITE_PHASE_TRACE=1`；每次都是独立新种子目录（seeded hello app），N=5 取中位。
- `wall_external`：spike 侧用 `Process.clock_gettime` 包住整条命令；`wall_in_process`：PhaseTrace 内部 Σ段 + finalize + unaccounted；`process_boundary` = 二者差（推导值，含进程启动与退出收尾）。
- `unaccounted` = wall_external − Σ内部段 − finalize。它是推导值非实测值，含进程启动（PhaseTrace 加载前）与收尾。
- M5 命令：`ruby script/spike_m10.rb --mode m5 --runs 5 --output .tmp-scratch/m5.json`；分子 = 首 RPC 返回时延（`first_rpc_ms`，spawn 前 t0 到首行到达），它含 Ruby 启动、setup 加载与握手，不等于纯 spawn；wall 取同条件同轮次样本中位。
- 判定口径（已定）：`ratio >= 0.3` 且绝对值 `>= 100 ms`，两条件缺一不可；敏感性同时给 0.2/0.3/0.5 三档。仅 compat 与 exec-bridge 形态适用；hit 形态 0 RPC，不适用。

### M4 实测（N=5 中位，compat 形态，5/5 有效 exit 0）

| 阶段 | ms | 占 external wall | 来源 / 说明 |
| --- | ---: | ---: | --- |
| 装具与进程启动 | — | — | 无法在进程内自测（PhaseTrace 加载前）；只能从 process_boundary 推导 |
| gemfile-eval | 80.0 | 5.1% | PhaseTrace（首 RPC 归入 bridge-handshake） |
| candidate-fetch | 788.3 | 50.4% | PhaseTrace（index 取候选） |
| resolution | 1.4 | 0.1% | PhaseTrace（除 candidate-fetch 外的求解时间） |
| install-plan | 0.4 | 0.0% | PhaseTrace |
| bridge-handshake | 429.0 | 27.4% | PhaseTrace（bridge spawn + 首 RPC 返回） |
| io-write | 0.1 | 0.0% | PhaseTrace（本轮无变更写入） |
| finalize | 0.9 | — | PhaseTrace 收尾 |
| unaccounted（推导） | 264.3 | — | wall_external − Σ内部段 − finalize |

- wall_external = 1564.4 ms；wall_in_process = 1454.8 ms；process_boundary = 109.5 ms（推导）；Σ内部段 = 1299.2 ms；unaccounted_in_process = 154.8 ms。
- 合并段说明：本轮 candidate-fetch 与 resolution 实测可分离（788.3 / 1.4）；但在 solve_batch 路径上二者由一次 RPC 完成、不可分，届时并入 resolution。没有拆假数字。
- 七段中第一段无法进程内自测，不伪造；process_boundary 只是上界性的推导值，不能把它全归于启动。

### M5 实测（N=5 中位）

| 形态 | 有效 | 分子 ms | wall ms | ratio | 绝对值 ms | ratio>=0.3 | 绝对>=100ms | 两条件 |
| --- | --- | ---: | ---: | ---: | ---: | --- | --- | --- |
| exec-bridge | 5/5 | 341.7 | 710.8 | 0.481 | 341.7 | 是 | 是 | 通过 |
| compat | 5/5 | 368.1 | 1303.8 | 0.282 | 368.1 | 否 | 是 | 不通过（ratio 不足） |
| hit | 5/5 | — | 234.1 | — | — | — | — | 不适用（0 RPC） |

敏感性（绝对值固定 100 ms，两条件）：

| 形态 | ratio>=0.2 | ratio>=0.3 | ratio>=0.5 |
| --- | --- | --- | --- |
| exec-bridge | 通过 | 通过 | 不通过 |
| compat | 通过 | 不通过 | 不通过 |
| hit | 不适用 | 不适用 | 不适用 |

- 分子含 Ruby 启动 + setup 加载 + 握手，不等于纯 spawn；不据 M5 写「独立进程边界是主要瓶颈」类结论，结论留给裁定。

### 能支撑

- M4：本机 compat 形态下，可归因的内部段以 candidate-fetch（约 50%）与 bridge-handshake（约 27%）为主，gemfile-eval 约 5%。
- M5：exec-bridge 形态两条件皆满足（0.481 / 341.7 ms）；compat 形态绝对值满足（368.1 ms）但比值 0.282 < 0.3，按两条件口径不通过。

### 不能支撑

- 不能说明七段完整（第一段未进程内实测，unaccounted 未分解）。
- 不能说明 M5 比值在 Linux/macOS 或其他轮次同样成立。
- 不能据此判 K4–K7 或 M10 完成。

### 实现与门禁

- 新增 opt-in `CELERITE_PHASE_TRACE`（`src/celerite/phase_trace.cr`）：默认关；未设时 stdout/stderr/退出码不变（spec 覆盖）；无新增依赖。
- 新增 `spec/m10_phase_trace_spec.cr`（3 examples）：开关语义（未设/空串/`"0"` 关，其余开）与默认零影响。父 `d201348` 干净导出树上原文红：
  `In spec\m10_phase_trace_spec.cr:52:33 ... Error: undefined constant Celerite::PhaseTrace`（exit 1）；子树绿：3 examples, 0 failures。
- 相关套件：`crystal spec spec/m10_phase_trace_spec.cr spec/m10_bridge_trace_spec.cr` → 6 examples, 0 failures。
- `crystal tool format --check src spec`：exit 0。
- `ruby script/compat-claims-index --check`：`compat-claims: 320 claims, index up to date`（未改 claims 索引）。
- `git diff --check`：空。

### 未验证 / 未做

- 只测 Windows 宿主；未测 Linux、macOS。
- 每形态 N=5 单会话，未隔离后台负载，未做统计检验。
- per-op 字节未测得（trace 只有 op 与耗时）。
- 七段中 unaccounted 的构成未分解（进程启动、退出收尾与未打点路径混在一起）。
- 未跑全量 `crystal spec`；只跑上述相关套件。

## task-727

更正 task-724 的缺陷（不改写上文已发布数字）：`EvaluationCache::IGNORED_ENVIRONMENT` 漏收 `CELERITE_PHASE_TRACE`，开启它会使 eval-cache 环境签名漂移、命中率下降；`CELERITE_BRIDGE_TRACE` 本已在列。

- 修复：`src/celerite/bridge/client.cr` 在 `IGNORED_ENVIRONMENT` 中紧邻 `CELERITE_BRIDGE_TRACE` 加入 `CELERITE_PHASE_TRACE`。
- 加强 spec：`spec/m10_phase_trace_spec.cr` 新增「is ignored by the evaluation-cache environment signature」（断言常量集合含该项，且设置/未设置时 `environment_signature` 不变）。
- 父红：在父 `1088240` 干净树上（仅新增 spec，未含修复）原文：

  ```
  1) CELERITE_PHASE_TRACE is ignored by the evaluation-cache environment signature
     Failure/Error: Celerite::Bridge::EvaluationCache::IGNORED_ENVIRONMENT.should contain("CELERITE_PHASE_TRACE")

       Expected:   ["CELERITE_FAST_PATH",
       ...（中间略）
        "CELERITE_BRIDGE_SERVER"]
       to include: "CELERITE_PHASE_TRACE"

     # spec\m10_phase_trace_spec.cr:64

  Finished in 6.75 milliseconds
  1 examples, 1 failures, 0 errors, 0 pending
  ```

- 子树绿：`crystal spec spec/m10_phase_trace_spec.cr` → 4 examples, 0 failures。

## task-729

替代判据（hanlin-t726 裁定）：L183④ 字面「无回归」在共享 runner 上不可满足，故绝对 wall 改为两级：**>2.5× 硬失败；>1.15× 输出 WARN（不失败）**；resources（rss/io）**>2.5× 硬失败；>1.25× WARN**。六对 no_change 结构比值、contract、coverage 仍强制。该替代判据仍属已披露偏差：1.15×–2.5× 的 wall 回归与 1.25×–2.5× 的资源回归不阻止合入。

### 实现

- `script/bench_m9.rb`：新增 `GATE_ABSOLUTE_HARD_TOLERANCE = 2.5`；`gate_wall_rule`/`gate_resource_rule` 两级判定，warn 阈值沿用可配置的 `--gate-wall-tolerance`（默认 1.15）与 `--gate-rss-tolerance`/`--gate-io-tolerance`（默认 1.25）。
- 每条 gate 规则的 JSON 增加 `warnings` 数组，元素为 `{"metric","ratio","threshold","message"}`；warning 不影响 `pass` 与退出码。`run_gate` 以 `::warning::gate ...` 注解打印，并在汇总后追加 `N warning(s)`。
- `--gate-wall-report-only`/`--gate-resources-report-only` 语义不变：完全关闭该阈值检查（含 warn 层），保留给 macOS/2.7.2 等跨平台 dispatch 腿；`--gate-skip-wall`/`--gate-cross-platform` 不变。
- `.github/workflows/m9-bench.yml`：ubuntu push 腿去掉两个 report-only 参数，改为两级硬/软阈值；macOS 腿仍 `--gate-cross-platform`，2.7.2 腿无 gate。
- 结构六对比值、contract、coverage 的强制逻辑未改动。

### 阈值边界实测（spec 级，`spec/m9_bench_gate_spec.cr`）

| 项 | 不 warn | warn（仍通过） | 硬失败 |
| --- | --- | --- | --- |
| wall | 1.14× | 1.16×、2.49× | 2.51× |
| resources(rss) | 1.24× | 1.26×、2.49× | 2.51× |

- 2.51× wall：`violations=1`、`warnings=[]`；2.49×：`pass=true`、1 条 warning。
- warning 字段断言：`metric` 为 `S1.wall_s`/`S1.rss_peak_kb`，`ratio`≈1.16/1.26，`threshold`=1.15/1.25，`message` 含实际比值。
- `--gate --report` 在 1.5× wall 时 exit 0，打印 `::warning::gate S1.wall_s ...` 与 `gate: PASS (0 violations, 0 skipped rules, 1 warning)`。
- `--evaluate --gate`：1.5× 时 exit 0（evaluate PASS），3.0× 时 exit 1（只对 violations 失败）。

### 真机实测（本机 Windows，`ruby script/bench_m9.rb --runs 1`）

- 18 场景全部 PASS：166 assertions passed / 0 known_gap / 0 failed / 0 unexpected_pass，exit 0；report 在本次运行的 `.tmp-scratch/bench-m9/` 下（时间戳 20261210T013428Z）。
- 以 `docs/roadmap-evidence/bench/m9-gate-baseline.json` 跑 gate：contract/no_change/coverage PASS，wall 最大 S5 1.325×，resources 48 项均未超 1.25×；输出 3 条 warning（S5 1.325×、S5f 1.259×、S8 1.261×）与 `gate: PASS (0 violations, 0 skipped rules, 3 warnings)`，exit 0。按旧的单一 1.15× 阈值这三条会直接失败。

### 父红 / 子绿

- 父红：在 `464ef61` 干净树上（临时恢复 HEAD 的 `script/bench_m9.rb`，仅新 spec）：

```
1) M9 bench gate (task-666) fails when a wall median exceeds the 2.5x hard baseline budget
   Failure/Error: wall["detail"].as_s.should contain("2.50x")
     Expected:   "S1 2.6000s vs baseline 1.0000s (2.600x > 1.15x)"
...
4) M9 bench gate (task-666) tiers wall regressions: warn above 1.15x, pass below, hard-fail above 2.5x (task-729)
     Missing hash key: "warnings" (KeyError)
53 examples, 3 failures, 3 errors, 0 pending
```

- 子绿：`crystal spec spec/m9_bench_gate_spec.cr spec/m9_bench_harness_spec.cr` → 53 examples, 0 failures。

### 门禁

- `crystal tool format --check src spec`：exit 0。
- `ruby script/compat-claims-index --check`：`compat-claims: 320 claims, index up to date`（未改 claims 索引）。
- `git diff --check`：空。

### 未验证 / 偏差

- 跨平台方差未验证：只在 Windows 宿主实测 18 场景与 gate；Linux/macOS runner 的绝对比值与 warn 触发频率未测。
- 1.15×–2.5× wall、1.25×–2.5× resources 不阻止合入，是对 L183④ 字面判据的已披露偏差。
