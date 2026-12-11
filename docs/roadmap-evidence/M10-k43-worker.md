# M10 · K4.3 常驻 Ruby worker（实现与实测）

- 基线：`milestone/m10`，起点 `ec30f03`（K4.1 spike-2 裁断：本机进程内嵌入不可行）。
- 任务：task-8（K4.3）。K4.1 的结论是「进程内嵌入不可行」，K4.3 因此改为「进程常驻」：把每次 celerite 调用都要付的 Ruby 启动＋握手成本从热路径上拿掉。
- 环境：Windows x64-mingw-ucrt、Ruby 4.0.6、Bundler 4.0.24、Crystal 1.22.1（msys2 UCRT64，`PATH` 需含 `C:\msys64\usr\bin` 与 `C:\msys64\ucrt64\bin`，否则 `sh` 缺失导致编译失败）、单宿主。

## §1 设计

### 1.1 传输

任务书给了「Windows 命名管道 / POSIX Unix socket」两个选项。实测**AF_UNIX 在本机两侧都可用**，因此不需要按 OS 分叉，也不需要引入命名管道封装：

| 侧 | 探针 | 输出 |
| --- | --- | --- |
| Ruby 4.0.6 | `UNIXServer`/`UNIXSocket` 回环 | `ruby_afunix: "hello\n"` |
| Crystal 1.22.1 | `UNIXServer`/`UNIXSocket` 回环 | `crystal_afunix: "hello"` |

socket 路径：`%TEMP%\celerite-bridge-k43\<fingerprint[0,24]>.sock`，同目录 `<path>.json` 为发现文件（pid / socket / fingerprint / ruby / server / started_at）。协议就是 bridge server 自己的 JSON 行信封（`{"id","proto","op","payload","fingerprint"}` 进，`{"proto","id","ok","result"|"error"}` 出），Crystal 侧不做任何 op 转译。

### 1.2 env 指纹键控

`Celerite::Bridge::ResidentWorker.fingerprint`（`src/celerite/bridge/resident_worker.cr`）对下列内容做 SHA256：

- `GEM_HOME`、`GEM_PATH`、`RUBYOPT`、`PATH`；
- 所有 `BUNDLE_*` 环境变量（排序）；
- 当前工作目录；
- 可选 lockfile 路径＋mtime。

**一个指纹一个 worker**。请求里带指纹，worker 侧不匹配就回 `EnvMismatch` 错误而不是照跑——这是跨项目状态泄漏的硬边界，而不是「默认应该没事」。

### 1.3 请求隔离（Windows 无 fork）

- 每个指纹一个常驻进程；同一 worker 内请求按 server.rb 的串行循环逐条服务（Windows 上不 fork）。
- 两个项目指纹不同 ⇒ 两个 worker，进程级 Ruby/Bundler 状态不共享；同项目内的请求共享进程，但 server.rb 的 op 本身按请求求值（`op_installed_specs` 每次都从 `Gem::Specification.to_a` 重算）。
- **泄漏边界**：同一 worker 内如果某个 op 把状态写进 Ruby 进程全局（例如 `Gem`/`Bundler` 的 memo），后续同指纹请求可见；spec「两项目交替」覆盖的是**跨指纹**不泄漏，同指纹内的全局状态复用属于设计取舍，已在下文 §6 披露。
- 未做 POSIX `fork` 变体：本机（Windows）无法验证，且任务口径是「Windows 无 fork 下选预热 pool 或 fork 变体」——这里选的是「按指纹的预热进程池」，POSIX fork 变体标未实现。

### 1.4 生命周期与失败语义

- **空闲 TTL**：worker 用 `IO.select([server], nil, nil, idle_ms)` 等连接；超时无请求即自行退出，`at_exit` 删除 socket 与发现文件。客户端崩溃不会留下 orphan。
- **显式失败**：`ResidentWorker::Error#reason` 取值固定：`worker_script_missing` / `spawn_failed` / `timeout` / `worker_unavailable` / `worker_eof` / `worker_error` / `io_failed` / `worker_closed`；server 侧异常会带 `class: message` 原样透出。
- **禁静默回退**：`ResidentWorker.installed_specs(fingerprint, fallback: proc)` 只有在调用方给了 block **且** `CELERITE_BRIDGE_WORKER_FALLBACK` 非空非 `0` 时才走 fallback；否则失败直接抛出，并计入 `fallback_refusals`。回退次数、拒绝次数、失败原因分布都在 `ResidentWorker::Stats`，`Stats.line` 一行输出，供证据档记录回退比例。
- **不默认接管**：现有 `Bridge::Client` 子进程路径原样保留，CLI 没有任何调用点被改成走 worker（见 §6）。

## §2 实现

| 文件 | 作用 |
| --- | --- |
| `script/k43_ruby_worker.rb` | 常驻 worker。把 `assets/bridge/server.rb` 按入口标记切片加载（切在 `server.rb:2262` 的 `bridge_activate_bundler` 之前），再自行调用 `bridge_activate_bundler` 并跑 socket 循环。所有 `op_*` / `bridge_dispatch` 都是原文件定义，**零重复实现**；找不到该标记就拒绝启动。 |
| `src/celerite/bridge/resident_worker.cr` | Crystal 客户端：指纹、socket 路径、attach-or-spawn、JSON 行请求、TTL、`Stats`、显式 fallback 开关。 |
| `spec/m10_k43_worker_spec.cr` | 四件 spec（§4）。 |
| `script/k43_bench.cr` | 冷/热对照实测（§3），N 由 `K43_BENCH_N` 控制。 |

关键复用点：worker 服务的就是 bridge server 自己的 op 集，`installed_specs` 与 `assets/bridge/server.rb:1225` 的 `op_installed_specs` 完全同源，不存在「worker 版语义不同」的问题。

## §3 实测（N=5，中位，本机 Windows）

命令：

```powershell
$env:PATH = 'C:\msys64\usr\bin;C:\msys64\ucrt64\bin;' + $env:PATH
crystal run script/k43_bench.cr
```

原始输出（第 2 次运行，作为文档引用口径；第 1 次见下方）：

```
k43 resident worker bench: host=win32 n=5 ruby=ruby

segment                       cold median   warm median   unit
process boundary + handshake         403.5           0.0  ms
ping round trip                        9.5           0.2  ms
installed_specs op                   612.7          40.4  ms

cold start samples: 302.7, 856.7, 403.5, 277.6, 418.5
cold specs samples: 612.7, 597.9, 704.0, 549.6, 710.7
warm specs samples: 722.8, 40.4, 45.2, 34.1, 39.0

process boundary: measured 403.5 ms vs estimate 538.5 ms (34.4% of the 1564.4 ms compat wall)
share of M4 compat wall = 403.5 / 1564.4 = 25.8%

celerite-bridge-worker: hits=0 spawns=6 handshakes=6 fallbacks=0 fallback_refusals=0 failures=
```

第 1 次运行（同脚本、同机器，20:29 前后）：cold boundary+handshake 277.8 ms、warm 0.0；ping 9.9/0.2；installed_specs 571.4/25.7；样本 cold start `279.7, 236.5, 790.1, 234.7, 277.8`、warm specs `565.7, 24.8, 25.3, 25.7, 25.7`。两次热 specs 中位 25.7 vs 40.4 ms、冷边界 277.8 vs 403.5 ms——**单宿主噪声大**（cold start 样本跨 277.6–856.7 ms），故以「两次运行区间」表述，不用单次数字冒充精确值。

读法：

- **进程边界＋握手**：冷 277.8–403.5 ms（单样本离群至 790.1/856.7 ms，受杀软/文件缓存影响），热 **0 ms**——热路径不 spawn、不握手，只读发现文件 + 连 socket。
- **ping 往返**：冷路径里是握手后的首次 RPC（9.5–9.9 ms），热路径 0.2 ms。
- **`installed_specs`**：冷 571.4–612.7 ms；热中位 25.7–40.4 ms（热路径首个样本 565.7/722.8 ms 是 worker 内首次真正加载 `Gem::Specification`，之后稳定）。即常驻后该 op 只剩「按需枚举已装 spec」的边际成本，重复调用比冷启动低约 15–22 倍。
- **计数**：`spawns=6 handshakes=6` 对应 5 次冷 + 1 次预热，热路径未新增任何 spawn/handshake——「热命中 0 握手」由计数直接证明。

**34.4% 估算核验**：出处已定位——roadmap `:199` 的 K4.1 spike-2 追记自述「(handshake 429.0＋process_boundary 109.5)≈538.5 ms≈34.4%」，分母为 M4 compat wall 1564.4 ms。本机实测边界 277.8–403.5 ms，占 1564.4 的 **17.8%–25.8%**，低于估算 538.5/34.4%。结论：**方向与量级成立（边界成本确为数百 ms），具体 34.4% 未复现**；估算的 429.0/109.5 两项在本机无同条件 A/B 可复核，标「估算、本机偏高」。不外推，不写作「验证通过」。

## §4 spec（`spec/m10_k43_worker_spec.cr`）

```
crystal spec spec/m10_k43_worker_spec.cr
# 4 examples, 0 failures, 0 errors, 0 pending
```

1. **热命中 0 握手**：两次 `Worker.shared(fp)` 返回同一 Session；`spawns` 与 `handshakes` 各只 +1（仅首启），第二次请求不产生握手。
2. **两项目交替无状态泄漏**：两个 Gemfile（`rake` 与 `json`）经同一 worker 交替 `evaluate_gemfile`；A 的第二三次结果与 A 首次一致、B 同理、A≠B。
3. **worker 崩溃 → 显式失败**：杀掉 worker 后下一次 `request` 抛 `ResidentWorker::Error`，`reason ∈ {worker_eof, io_failed, worker_error}`；无静默回退（fallback 计数不变）。
4. **空闲 TTL 清理无 orphan**：`idle_ms=400` 的 worker 在空闲后 socket 与 `<socket>.json` 都被删除（worker 自退路径），`taskkill` 探测时进程已不存在。

## §5 全量 spec

**默认全量 `crystal spec` 在本 HEAD 不可绿**：编译通过后运行即崩于 K4.1 遗留的未跟踪文件 `spec/ruby_vm_spec.cr`（该 spec 在进程内嵌 libruby），与本任务无关但会中断整套：

```
Invalid memory access (C0000005) at address 0x38
[0x7ffc20a827f0] Sleep +64 in C:\Ruby40-x64\bin\x64-ucrt-ruby400.dll
[0x7ffc23d081bb] GC_unregister_my_thread +491 in C:\msys64\ucrt64\bin\libgc-1.dll
[0x7ffc23cfa9ee] GC_finalize_all +3934 in C:\msys64\ucrt64\bin\libgc-1.dll
```

处置：不改、不删 K4.1 遗留（写入范围不含），改为对 `git ls-files spec` 的 295 个 tracked spec 文件跑同一 `crystal spec`；结果在下方补记。

（tracked-only 全量结果：**exit 1，未绿**。295 个 tracked spec 编译后运行，尾部 rerun 清单列出 60+ 条失败，集中在 `spec/m8_lock_fast_path_spec.cr`、`spec/m8_whole_command_matrix_spec.cr`、`spec/m9_runtime_adapter_spec.cr`、`spec/m9_runtime_require_spec.cr`、`spec/m7_git_source_reuse_spec.cr`、`spec/m7_lock_rewrite_fidelity_spec.cr`、`spec/m8_installed_index_spec.cr`；输出被截断在最后 60 行，失败总数与逐条归因**未取得**（未验证）。这些文件均属 M7/M8/M9，本任务未改动；失败是否源于「单进程跑 295 个 spec」的全局状态/环境串扰，未定位。本任务新增 `spec/m10_k43_worker_spec.cr` 单独跑 4/4 绿。结论：**本机无法给出「全量 spec 绿」证据**，门禁不能据此判为通过。）

## §6 披露与未验证

- **CLI 未接入**：本任务只交付「可切换的常驻路径＋实测」，`src/celerite/**` 里 `Bridge::Client.shared` 的 60 余处调用点一个都没改。收益要在真实命令上兑现，还需要把这些调用点切到 worker 并保留 fallback——这是 K4.3 的后续项，未做，不算完成。
- **同指纹内全局状态**：同一 worker 服务同指纹的所有请求，Ruby 进程级 memo（如 `Gem` 缓存）会跨请求保留；spec 只证明跨指纹不泄漏。若后续接入 CLI，需要按「一次命令一个指纹」使用，或加显式重置。
- **POSIX 变体未实现**：任务书允许「POSIX fork 变体」，本机无法验证，未写。
- **发现文件与 stale socket**：客户端在 connect 失败时会删掉同路径残留 socket 再 spawn；若两个客户端同时抢同一指纹，可能出现一次 `worker_unavailable`/重试，未做加锁仲裁（单宿主、串行使用下未观察到）。
- **34.4% 口径**：见 §3——出处已定位（roadmap `:199` K4.1 spike-2 追记的 538.5/1564.4），本机实测 17.8%–25.8%，未复现具体值。
- **离群样本**：冷启动样本跨 277.6–856.7 ms、热 specs 跨 25.7–40.4 ms，均未剔除；两次运行并列以显示噪声，不作精确值使用。
- **K4.1 遗留**：`spec/ruby_vm_spec.cr`、`spec/fixtures/k41_spike_client.rb`、`spec/k41_fiddle_probe.rb` 仍未跟踪且 `crystal tool format --check src spec` 会因 `spec/ruby_vm_spec.cr` 报「produced changes」；本任务未触碰（写入范围不含），因此门禁结论按「`src` 与本任务新增文件 format 0，全量 check 仅因 K4.1 遗留未跟踪文件失败」披露。

## §7 复现

```powershell
cd C:\Users\ShiningRay\projects\ShiningRay\celerite
$env:PATH = 'C:\msys64\usr\bin;C:\msys64\ucrt64\bin;' + $env:PATH
crystal spec spec/m10_k43_worker_spec.cr
crystal run script/k43_bench.cr          # K43_BENCH_N 可调 N，默认 5
crystal tool format --check src          # 0
```
