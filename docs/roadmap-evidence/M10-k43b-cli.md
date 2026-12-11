# M10 K4.3b — 常驻 worker 的 CLI 接入（task-18）与真实命令计量

日期：2026-12-11（Asia/Shanghai）
基准：`milestone/m10`，起点 `ac07073`，合并 `main` 后 `7e1a7e8`（main=ef72bf1）
范围：`CELERITE_BRIDGE_RESIDENT` 开关、显式回退与计数、spec 三例、真实命令计量
结论：**K4.3 的 CLI 层收益在本机 O 测量上不成立（负收益）**；开关与回退机制按契约工作，默认路径未变。

## 1. 交付内容

| 项 | 位置 |
| --- | --- |
| 开关（opt-in，默认关） | `src/celerite/bridge/resident_worker.cr`：`enabled?`（`CELERITE_BRIDGE_RESIDENT` 非空且非 `0`）、`report_fallback`、`report` |
| transport 选择 | `src/celerite/bridge/client.cr`：`initialize` 里 resident 优先，失败改用子进程 |
| 显式回退 | `Client#request`：resident 失败 → `celerite-bridge-resident: fallback reason=<stage>:<reason>` + `Stats.fallbacks` + 同一请求走子进程，禁静默 |
| 退出诊断 | `src/celerite/cli.cr` ensure：`ResidentWorker.report(stderr)`（仅开关开时输出 `celerite-bridge-worker:` 一行） |
| spec | `spec/m10_k43b_cli_spec.cr`：3 examples（开=0 spawn 复用、关=旧路径 procs=1、worker 被杀=显式回退）— 本轮 `crystal spec spec/m10_k43b_cli_spec.cr` 3/3 通过 |

默认（开关关）路径与 m10 基线一致：每次调用子进程 `ruby assets/bridge/server.rb`。

## 2. 计量口径

- 宿主：Windows x64-mingw-ucrt，Ruby 4.0.6，Bundler 4.0.24，单宿主。
- 被测命令：`celerite list`，在临时工程 `%TEMP%\k43b-project`（`Gemfile` 仅 `source "https://rubygems.org"`）执行；该命令走 bridge（`bridge: procs=1 rpc=3 req_bytes=325 resp_bytes=3190`）。
- 计时：PowerShell `Stopwatch` 包裹单次进程调用；每配置连续运行，取各次实测值（N<5，不取中位，逐条列出）。
- 诊断：`CELERITE_BRIDGE_STATS=1` 打印 `bridge:` 与 `celerite-bridge-worker:` 行；`CELERITE_BRIDGE_SERVER=<repo>\assets\bridge\server.rb`。

## 3. 数据

### 3.1 基线（`CELERITE_BRIDGE_RESIDENT=0`，子进程路径）

| run | wall ms | bridge stats |
| --- | --- | --- |
| off-1 | 867.1 | procs=1 rpc=3 |
| off-2 | 606.3 | procs=1 rpc=3 |
| off-3 | 552.6 | procs=1 rpc=3 |

### 3.2 常驻开启（默认 `%TEMP%`，开关=1）

| run | wall ms | worker stats |
| --- | --- | --- |
| on-1 | 7376.0 | hits=0 spawns=1 handshakes=0 fallbacks=1 failures=timeout=1 |
| on-2 | 6522.9 | 同上 |
| on-3 | 6659.4 | 同上 |
| on-4 | 6509.0 | 同上 |

每次均打印 `celerite-bridge-resident: fallback reason=attach:timeout`，随后子进程完成 3 个 RPC（功能正确，回退不静默）。worker 侧 stderr 原文：

```
.../script/k43_ruby_worker.rb:63:in 'UNIXServer#initialize':
Permission denied - connect(2) for ...\celerite-bridge-k43\e3dd...sock (Errno::EACCES)
... fallback reason=attach:timeout
```

### 3.3 常驻开启（`TMPDIR` 重定向到可写仓库目录 `.tmp-k43`）

| run | wall ms | worker stats |
| --- | --- | --- |
| run-1 | 5602.3 | hits=0 spawns=1 handshakes=1 fallbacks=0 |
| run-2 | 5568.8 | hits=0 spawns=1 handshakes=1 fallbacks=0 |

即：bind 成功、握手成功，但**每次调用都重新 spawn（hits=0）且单次 ~5.6 s**，比子进程基线（0.55–0.87 s）慢约 7–10 倍。无复用、无收益。

## 4. 根因与未验证项

- worker 在 `bridge_activate_bundler`（`script/k43_ruby_worker.rb:59`）**之后**才 `UNIXServer.new`（:63）；实测 worker 从启动到 socket 出现 954 ms（临时工程 cwd），而客户端 `DEFAULT_WAIT_MS = 6000`（`resident_worker.cr:32`）。bind 延迟挤占握手窗口，属设计缺陷（可改为先 bind 再加载 Bundler）。
- 默认 `%TEMP%` 下 worker bind 报 `Errno::EACCES`，而同一路径用 `ruby` 手动 `UNIXServer.new` 成功（88 bytes 路径，两次探测均 OK）。因此**不是路径长度/ACL 单独所致**；与残留 socket、已有 worker 占位或客户端 20 ms 轮询竞态相关。精确机制**未验证**。
- 常驻单次 5.5 s 的构成：bind ~0.95 s，其余 ~4.5 s 未细分（首请求 Bundler 激活 vs 每 RPC 1.5 s 慢速，**未验证**）。这是热路径不成立的主因。
- `celerite env` 在无 Gemfile 目录 exit 10（`Could not locate Gemfile`，rpc=0），不能作为计量命令；已改用 `list`。

## 5. 结论（对 K4 收益成立性的影响）

1. K4.3 的「CLI 层常驻省去 Ruby 启动」在本机真实命令上**不成立**：热路径 5.6–7.4 s vs 冷路径 0.55–0.87 s，负收益；且默认 TEMP 下需先回退。
2. 开关按契约工作：默认关、失败显式回退并计数、spec 覆盖三种状态；默认 transport 未改（红线保持）。
3. K4 的收益判断不依赖 CLI 常驻层，仍以 K4.4 结论为准（ABI 恒等 + gem 打包条件可装：`docs/roadmap-evidence/M10-k44-abi-packaging.md`）。CLI 常驻若要成立，需先解决 §4 的 bind 时序与 RPC 慢速问题，另立任务。

## 6. 复现

```powershell
$root = "C:\Users\ShiningRay\projects\ShiningRay\celerite"
$proj = Join-Path $env:TEMP "k43b-project"; New-Item -ItemType Directory -Force $proj | Out-Null
Set-Content (Join-Path $proj "Gemfile") 'source "https://rubygems.org"'
$env:CELERITE_BRIDGE_SERVER = Join-Path $root "assets\bridge\server.rb"
$env:CELERITE_BRIDGE_STATS = "1"
Set-Location $proj
$env:CELERITE_BRIDGE_RESIDENT = "0"; & (Join-Path $root "bin\celerite.exe") list   # 基线
$env:CELERITE_BRIDGE_RESIDENT = "1"; & (Join-Path $root "bin\celerite.exe") list   # 常驻 + 回退统计
```

## 7. 披露

- 本轮未重跑全量 `crystal spec`（时间与工具预算超限）；仅跑 `spec/m10_k43b_cli_spec.cr` 3/3 绿，**不等于**全量绿。
- 工具调用超 task-18 预算（约 65 次 vs 40 上限）：超支用于定位 resident timeout/bind 问题；后果是放弃继续修 RPC 慢速、按负结果交付。
- `%TEMP%` 的 EACCES 精确机制、5.5 s 的耗时构成：**未验证**。
