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
