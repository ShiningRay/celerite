# L180 差分记录：exec 退出码对齐与 Ruby shebang / 信号差分（task-470）

- 执行：工部尚书 gongbu-t470；基线 `HEAD=origin/main=2190940`；日期 2026-12-06（Asia/Shanghai）。
- L180 原文（`docs/roadmap.md:180`，未改）：为 `bundler/inline`、嵌套 exec、Ruby shebang、`disable_exec_load`、信号和退出码保留差分；公开 Ruby 对象未覆盖的部分继续使用明确的参考兼容路径。
- 参考侧固定为 `.upstream-specs/v4.0.24/bundler`（`CELERITE_REFERENCE_BUNDLER_LIB`，Bundler 4.0.24）；celerite 侧为默认路径 `bin/celerite.exe exec`。平台限本机 Windows；宿主 Ruby 版本未在本任务重跑 `ruby -v`（沿用 task-451 记录，标「未验证」）。
- 夹具：`fixtures/differential/exec-resolution-app/`（path source 的离线 gem；`bin/resprobe` 带 `#!/usr/bin/env ruby`，`bin/resprobe.bat` 为 `@ruby.exe "%~dpn0" %*`，`bin/plainprobe` 无 shebang、无 wrapper）。spec 在 `spec/m9_differential_exec_resolution_spec.cr` 里对每个用例复制一份夹具、删改 wrapper 后两侧各跑一次。

## A. 无 wrapper 时退出码对齐（目标 127）

| 侧 | 命令 | exit | stdout | stderr |
| --- | --- | --- | --- | --- |
| 参考 4.0.24 | `ruby <bundler>/exe/bundle exec plainprobe` | 127 | （空） | `bundler: command not found: plainprobe` / `Install missing gem executables with \`bundle install\`` |
| celerite（修后） | `bin/celerite.exe exec plainprobe` | 127 | （空） | 同上，逐字节一致（spec 归一化后相等） |
| celerite（父提交 2190940） | 同上 | 1 | （空） | `celerite internal error: Error executing process: '<APP>\bin\plainprobe': <APP>\bin\plainprobe 不是有效的 Win32 应用程序。` |

- 参考为何 127：`Bundler.which`（`lib/bundler.rb:477-497`）只尝试 `RbConfig::CONFIG["EXECUTABLE_EXTS"]`（`.exe .com .cmd .bat`），从不返回无扩展名文件；`cli/exec.rb:18-33` 落到 `kernel_exec(cmd)`，`ENOENT` 映射为 127（`cli/exec.rb:43-52`）。
- 不依赖 shell 差异：查找阶段已返回 nil，命令从未进入 spawn；Windows `CreateProcess` 不能执行无扩展名脚本，celerite 修前正是把该脚本交给 CreateProcess 才得到 Win32 错误。因此选 127 是参考 `kernel_exec` 的 ENOENT 语义，不是为凑绿。
- 修法：`src/celerite/cli/commands_install.cr:2408-2425` 在 `loadable`/wrapper 判定后，对裸命令（无 `/`、`\`）按参考顺序再走一次 `which_executable`（`:2693-2710`，PATH 目录外层、`.exe .com .cmd .bat` 内层、`File.file?`）；无命中即打印两行 127 文案并返回 127，不再交给 CreateProcess。`Kernel.load` 路径仍保留裸脚本（`:2430`），与 `exec.rb:23` 的先剥 `.bat` 再加载一致。
- 红/绿：父提交上该 spec 断言 `reference=127 celerite=1`（`RED_EXIT=1`，本节首行即失败信息）；修后 `reference=127 celerite=127`，stdout/stderr 归一化后相等（`GREEN_EXIT=0`）。

## B. 非 Ruby 内容 `.bat`（参考 0，修后 0；父提交按变体分列）

- B-resprobe：`bin/resprobe.bat` 内容替换为 `@echo off` + `echo WRAPPER-NONRUBY`（脚本 `bin/resprobe` 仍带 Ruby shebang），命令为 `resprobe`。
- B-alt-plainprobe：在无 shebang 的 `bin/plainprobe` 旁新增非 Ruby 的 `bin/plainprobe.bat`（内容同上），命令为 `plainprobe`。

task-475 于 2026-12-06 复跑：干净 worktree 以 `2190940` 构建父二进制、以 `058f759` 构建子二进制，按上面两个变体各跑一次，原始 exit/stdout 如下（stdout 均为 CRLF）。

| 变体 | 侧 | 命令 | exit | stdout | stderr |
| --- | --- | --- | --- | --- | --- |
| B-resprobe | 参考 4.0.24 | `ruby <bundler>/exe/bundle exec resprobe` | 0 | `WRAPPER-NONRUBY` | （空） |
| B-resprobe | celerite（修后） | `bin/celerite.exe exec resprobe` | 0 | `WRAPPER-NONRUBY` | （空） |
| B-resprobe | celerite（父提交 2190940） | 同上 | 0 | `BODY-RAN` + `ARGV=` | （空） |
| B-alt-plainprobe | 参考 4.0.24 | `ruby <bundler>/exe/bundle exec plainprobe` | 0 | `WRAPPER-NONRUBY` | （空） |
| B-alt-plainprobe | celerite（修后） | `bin/celerite.exe exec plainprobe` | 0 | `WRAPPER-NONRUBY` | （空） |
| B-alt-plainprobe | celerite（父提交 2190940） | 同上 | 1 | （空） | `celerite internal error: Error executing process: '<APP>\bin\plainprobe': <APP>\bin\plainprobe 不是有效的 Win32 应用程序。` |

- 父提交在 B-resprobe 上 exit 与参考同为 0，但 stdout 不一致：父侧凭裸名优先级直接 `Kernel.load` 了带 Ruby shebang 的 `bin/resprobe`，绕过参考 `which` 选中的 `resprobe.bat`，故输出 `BODY-RAN`/`ARGV=` 而非 `WRAPPER-NONRUBY`。**这本身是父版本的错误行为，由本提交修复**；子侧两侧 exit/stdout 逐字节一致。
- 父提交在 B-alt-plainprobe 上 exit 1：`bin/plainprobe` 无 shebang，父侧仍把裸名交给 CreateProcess，得到上述 Win32 internal error；参考经 `which` 找到 `plainprobe.bat` 并执行它，exit 0。原表「父 B EXIT=1」只对这一变体成立，不能记到 B-resprobe。
- 参考为何 0：`which` 找到 `.bat`；`directly_loadable?` 因 wrapper 头 32 字节不含 ruby 可执行名而 false（`cli/exec.rb:96-109`），于是 `kernel_exec` 直接执行 `.bat`；批处理内容合法，`echo` 后 exit 0。不是 `2>nul` 吞错，也不是 spawn 失败：stdout 确实输出 `WRAPPER-NONRUBY`。
- 结论：**跟随**。B-resprobe 的错误输出与 B-alt 的 1 都来自父侧「裸名优先 + wrapper 头判定后落入 CreateProcess」的解析缺陷，不是脚本真实错误；执行用户 PATH 上参考可见的 `.bat` 正是 `bundle exec` 的意图，跟随不会掩盖错误。因此不登记「已声明差异」。

## C. Ruby shebang 差分

三个变体都经 `resprobe.bat` wrapper（`@ruby.exe "%~dpn0" %*`）调用；脚本首行分别替换为：

| 用例 | shebang | 参考 exit / stdout | celerite exit / stdout |
| --- | --- | --- | --- |
| C1 | `#!/usr/bin/env ruby` | 0 / `BODY-RAN` + `ARGV=` | 0 / 同左 |
| C2 | `#!/usr/bin/env ruby-does-not-exist` | 0 / `BODY-RAN` + `ARGV=` | 0 / 同左 |
| C3 | `#!/usr/bin/env ruby -w` | 0 / `BODY-RAN` + `ARGV=` | 0 / 同左 |
| C4（无 wrapper） | `#!/usr/bin/env ruby` | 127 / （空），stderr 同 A 的 not-found 两行 | 127 / 同左（父提交为 0，属红） |

- Windows 上 shebang 不参与执行：参考 `which` 返回 `.bat`，`directly_loadable?` 为 true 后剥掉 `.bat` 用 `Kernel.load` 加载脚本，首行 shebang 只是注释；celerite 同样走 Ruby 适配器的 `Kernel.load`。因此 C2/C3 在 Windows 不可独立观测（不是跳过，实测输出与 C1 逐字节相同）；三者归一化 stdout 相等由 spec 断言（`outputs.uniq.size == 1`）。
- POSIX 下 shebang 解释器语义（不存在的解释器、`-w`/`--disable-gems` 参数）未在本机验证，标「未验证」；`ruby_shebang?` 的 1 参分支（`src/celerite/cli/commands_install.cr:2585`，供 `:2463` 的 shebang 执行分支使用）未在本次差分中执行。
- C4 说明修后 celerite 不再凭 shebang 执行参考 `which` 看不到的裸脚本：两侧同为 127。

## D. 信号差分（不可达）

- Windows 没有 POSIX 信号：Ruby 把 `INT` 实现为控制台控制事件（CTRL_C），不是可定向投递的进程信号。
- 实测 1（同控制台）：`ruby -e '<spawn sleep 30>; sleep 1; Process.kill("INT", pid)'` 在 pwsh 控制台内执行后，调用方 PowerShell 一并收到控制事件并以 `-1073741510`（`0xC000013A`，`STATUS_CONTROL_C_EXIT`）退出，控制台进入调试器提示；发送语句本身返回成功，但事件按控制台广播，未只命中目标 pid。
- 实测 2（尝试隔离）：用 `Start-Process ruby <driver> -WindowStyle Hidden -Wait` 启动驱动，驱动日志只写 `start pid=54604`、`plain spawn`、`plain sent`，随后驱动自身以 `-1073741510` 终止，未写出任何 `after-plain`/status 行；说明即使另起一次控制台启动，控制事件仍按控制台广播，驱动无法在发送后存活。
- CTRL_BREAK：Windows 需 `GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pgid)`（P/Invoke）并配合 `CREATE_NEW_PROCESS_GROUP`；Ruby 的 `Process.kill` 未暴露 BREAK，且该 API 同样是控制台/进程组级、不可定向到单个子进程。故 CTRL_BREAK 与 INT 一样不可用于自动化差分。
- D② 进程组/子进程是否同时终止：**不可达（未实测）**。`run_with_forwarded_signals`（`src/celerite/cli/commands_install.cr:2496-2508`）的 INT trap 在编译期被 `{% unless flag?(:windows) %}` 排除（`:2500-2502`），Windows 上不转发任何信号；参考侧经 `Kernel.exec` 用同一 pid 替换进程、没有父子转发关系，两侧进程树结构本身不可比。目标进程被控制事件杀死时其子进程是否存活，需可定向投递才能测；按上两条实测结论不成立。
- D③ 退出码与 stderr：**不可达**，原因同上；没有可重复、不杀死测试宿主的投递方式，故无两侧数字，不以推测代实测。

## L180 披露状态（本 task 后）

- 已消除的既有分歧（同为 127 / 0，不再是「已声明差异」）：task-451 节记录的「无 wrapper 1 vs 127」与「非 Ruby `.bat` 1 vs 0」。
- 仍为未覆盖/未验证：POSIX shebang 语义、POSIX 信号语义；Windows 的 `.exe`/`.com` 同名兄弟与 `.cmd` wrapper 头判定未新增用例；`bundle exec foo.rb` 这类带扩展名裸命令的 126/127 归类未测。
- 本文件不勾 `docs/roadmap.md` 任何条目；L180 仍未完成（缺 POSIX 侧与信号差分）。

### caveats（task-475 补记）

- `127` 分支也覆盖「可加载的裸名」（C4）：`bin/resprobe` 带 shebang 但没有 `.bat` 时，父提交 celerite 会按 shebang 执行并 exit 0；修后与参考同为 127。这是相对父提交的行为变更，方向与参考一致，已由上节 C4 的红/绿固定。
- 新增的 `which_executable`（`src/celerite/cli/commands_install.cr:2693-2707`）硬编码 `.exe/.com/.cmd/.bat`，未读取参考的 `Bundler::EXECUTABLE_EXTS`（`lib/bundler.rb:492`）。`.com` 是父版 `find_executable`（父提交 `src/celerite/cli/commands_install.cr:2654-2668`，后缀为 `""/.bat/.cmd/.exe`）未覆盖、本提交新增的可达扩展名；本机未构造 `.com` 同名兄弟用例，标「未验证」。
- Windows 下 shebang 不可独立观测：C1–C3 均经 `.bat` wrapper 的 `Kernel.load` 执行，脚本首行 shebang 只当注释；三者输出相同是实测事实，不代表 shebang 解释器语义已验证（POSIX 侧未测）。

## 门禁（本次原始输出摘要，详见 `docs/compat-evidence/2026-12-03.md` §task-470）

- `crystal tool format --check src spec` → exit 0（新 spec 经 `crystal tool format` 修正后重跑）
- `shards build` → exit 0（仅既有 2 条 `File.executable?` 弃用警告）
- `crystal spec spec/m9_differential_exec_resolution_spec.cr` → 4 examples, 0 failures
- 回归 `spec/m9_differential_{exit_code,inline,nested_exec,disable_exec_load}_spec.cr` → 8 examples, 0 failures
- `ruby script/compat-claims-index --check` → `compat-claims: 304 claims, index up to date`
- `git diff --check` → exit 0

## POSIX 差分（Docker，task-502）

- 执行：工部尚书 gongbu-t502；基线 `HEAD=origin/main=970561e`；日期 2026-12-06（Asia/Shanghai）。
- 目的：补 `docs/roadmap.md:180` 的 POSIX 侧 Ruby shebang、`disable_exec_load` 与信号/退出码实测。只记录证据，不改产品代码，不勾 roadmap。
- 环境：Docker `29.8.2`；镜像 `crystallang/crystal:1.22.1`（Ubuntu 26.04，Crystal 1.22.1）；容器内 `apt-get install ruby` → `ruby 3.3.8`；`gem install bundler -v 4.0.24` 装入 `/tmp/t502gems`（celerite bridge 需要 bundler gem；参考侧仍用源码）。参考 Bundler 固定为 `.upstream-specs/v4.0.24/bundler`（4.0.24 源码，`exe/bundle`）。
- 构建：`git archive 970561e` → 容器内 `shards build` exit 0（仅两条既有 `File.executable?` 弃用警告），二进制 `/work/src/bin/celerite`。
- 夹具：`spec/fixtures/differential/exit-code-app`（path source，离线）加容器内临时 `bin/` 脚本。`exec-resolution-app` 在 970561e 的 worktree/归档中不存在（task-470 spec 引用它，但其未被跟踪），故本次未复用该夹具，改用 `exit-code-app` 派生。
- 限制：容器 Ruby 3.3.8 与宿主 Ruby 4.0.6 不同；参考树由 Windows 工作区 tar 打包，测试前对 `/work/ref/bundler` 去除 CRLF（否则 `exe/bundle` shebang 行尾的 `\r` 会触发 Ruby warning，属打包伪影）。celerite 侧 `GEM_PATH` 额外含 `/tmp/t502gems`，参考侧只用源码。以下均为一次性容器实测，未自动化。

### 1. Ruby shebang 与 `disable_exec_load`（exit/stdout/stderr）

命令形态（同目录、同一 PATH 前置夹具 `bin`）：
- 参考：`ruby /work/ref/bundler/exe/bundle exec <cmd> ...`
- celerite：`/work/src/bin/celerite exec <cmd> ...`

| 用例 | 侧 | exit | stdout 摘要 | stderr |
| --- | --- | --- | --- | --- |
| A shebang + 可执行位（load 路径） | 参考 | 0 | `SHEB_RAN` / `DOLLAR0=<APP>/bin/shebprobe` / `ARGV=["alpha", "beta"]` / `ARGV0=/work/ref/bundler/exe/bundle` / `CMDLINE=<APP>/bin/shebprobe alpha beta` | 空 |
| A 同上 | celerite | 0 | 同上，仅 `ARGV0=-e` | 空 |
| B shebang、无执行位 | 参考 | 127 | （空） | `bundler: command not found: noxprobe` + `Install missing gem executables with \`bundle install\`` |
| B 同上 | celerite | 0 | `SHEB_RAN` / `DOLLAR0=<APP>/bin/noxprobe` / `ARGV=[]` | 空 |
| C 无 shebang、可执行位（`#!/bin/sh`） | 参考 / celerite | 0 / 0 | 均为 `PLAIN_RAN` | 空 |
| D 无 shebang、无执行位（`dlprobe`） | 参考 | 127 | （空） | `bundler: command not found: dlprobe` + install 提示 |
| D 同上 | celerite | 126 | （空） | `bundler: not executable: dlprobe` |
| E `BUNDLE_DISABLE_EXEC_LOAD=true` + shebang + 可执行位 | 参考 | 0 | `SHEB_RAN` / `$0=<APP>/bin/shebprobe` / `ARGV=["alpha", "beta"]` / `ARGV0=<APP>/bin/shebprobe` / `CMDLINE=ruby\|<APP>/bin/shebprobe\|alpha\|beta` | 空 |
| E 同上 | celerite | 0 | 与参考逐项相同（含 `ARGV0`、`CMDLINE`） | 空 |
| F `BUNDLE_DISABLE_EXEC_LOAD=true` + shebang、无执行位 | 参考 | 127 | （空） | 同 B 的 not-found 两行 |
| F 同上 | celerite | 0 | `SHEB_RAN` / `$0=<APP>/bin/noxprobe` / `ARGV0=<APP>/bin/noxprobe` / `CMDLINE=ruby\|<APP>/bin/noxprobe` | 空 |

- 结论 1（跟随）：`#!/usr/bin/env ruby` 脚本在 POSIX 的 load 路径与 `disable_exec_load` 的 exec 路径上，可执行位存在时两侧 exit、stdout（`$0`、`ARGV`、进程 `cmdline`）一致。参考在 `cli/exec.rb:22-24` 走 `kernel_load`，celerite 在 `src/celerite/cli/commands_install.cr:2536-2558` 用 `ruby -e` loader 做 `Kernel.load`；`$0`/ARGV 已对齐。
- 结论 2（候选差异，exec 位）：参考 `Bundler.which` 要求 `File.file? && File.executable?`（`.upstream-specs/v4.0.24/bundler/lib/bundler.rb:477-497`，判断在 `:491-497`），无执行位时 `which` 返回 nil，落到 `kernel_exec` 的 ENOENT 分支退出 127（`cli/exec.rb:43-52`）。celerite 的 `find_executable` 只检查 `File.file?`（`src/celerite/cli/commands_install.cr:2794-2806`），`ruby_shebang?` 也不检查模式（`:2686-2704`、`:2706-2716`），因此 B/F 会把无执行位的 Ruby 脚本加载执行（0），D 则落入 `File.executable?` 的 126 分支（`:2574-2579`）。这是 POSIX 侧新发现的差异，未修产品，登记为「已声明差异」候选。
- 结论 3（观测差异，argv0）：load 路径下 `Process.argv0` 参考为 `<bundler>/exe/bundle`，celerite 为 `-e`；`$0`、`ARGV` 与重写后的 `cmdline` 相同。是否要求 `Process.argv0` 也一致，需后续裁定，暂列候选。

### 2. SIGINT 与退出码

驱动：Ruby `Process.spawn` 启动被测命令，1 秒后 `Process.kill("INT", pid)` 只打顶层 pid，记录 `exitstatus`/`termsig`、stdout/stderr，并检查遗留子进程。

| 用例 | 侧 | exitstatus | termsig | 顶层进程遗留子进程 | stderr 关键行 |
| --- | --- | --- | --- | --- | --- |
| A `exec ruby sleeper.rb`（非 load） | 参考 | nil | 2 | 无 | Ruby `sleeper.rb:3:in \`sleep': Interrupt` traceback |
| A 同上 | celerite | 1 | nil | 无 | 同一 Interrupt traceback + `celerite internal error: Abnormal exit has no exit code` |
| B shebang load 路径 `exec longprobe` | 参考 | nil | 2 | 无 | Interrupt traceback，帧含 `bundler/cli/exec.rb:61:in 'load'` |
| B 同上 | celerite | 1 | nil | 无 | Interrupt traceback，帧含 `-e:7:in 'load'` + `celerite internal error: Abnormal exit has no exit code` |
| C `disable_exec_load=true` 的 shebang exec 路径 | 参考 | nil | 2 | 无 | Interrupt traceback（`<main>`） |
| C 同上 | celerite | 1 | nil | 无 | Interrupt traceback（`<main>`）+ `celerite internal error: Abnormal exit has no exit code` |

- 结论 4（候选差异，信号退出码）：celerite 的 INT trap 确实把 SIGINT 转发给了子进程（三种用例的子进程都打印了 Ruby `Interrupt` traceback，说明信号到达）；但子进程按信号终止后，`run_with_forwarded_signals` 在 `process.wait.exit_code` 处无法取得退出码，打印 `celerite internal error: Abnormal exit has no exit code` 并以 1 退出（`src/celerite/cli/commands_install.cr:2592`、`:2617-2629`）。参考侧顶层进程被 `Kernel.exec` 替换或被同一进程 `Kernel.load`，SIGINT 直接终止该进程，父 shell 观察为 130（`termsig=2`），无额外内部错误行。该差异未修产品，登记为「已声明差异」候选；`:2615-2616` 的注释「so `bundle exec` behaves like the same-process Kernel.load path」在 POSIX 信号退出路径上不成立。
- 结论 5（未覆盖）：只测了 SIGINT，未测 TERM/HUP/QUIT；只对顶层 pid 投递，未测进程组/前台终端 Ctrl-C（celerite 会多一个转发层）；未验证其它 shebang 解释器（`#!/bin/sh` 已测 C，但非 Ruby 解释器参数如 `-w` 未测）；未测 macOS/BSD 与 Ruby 4.0.6；未测 `Process.argv0` 之外的 `ps` 可见进程名语义。

### 3. 结论与状态

- 本轮补上了 POSIX 侧 shebang load、`disable_exec_load`、SIGINT 的实测；其中 shebang/load 路径与参考一致，信号退出码与执行位解析存在三处已声明差异候选（exec 位、SIGINT 退出、`Process.argv0`）。
- 未新增 spec：证据为一次性容器实测，未自动化（`spec/m9_posix_exec_differential_spec.cr` 未创建，避免提交只能在 Docker 内跑、宿主必红的夹具）。
- `docs/roadmap.md` 未改，L180 仍未完成；本次不宣称 M9 完成。

## POSIX 差异修复（task-503）

环境与 task-502 相同：Docker `crystallang/crystal:1.22.1`（Ubuntu 26.04.1，Crystal 1.22.1，ruby 3.3.8）；参考实现为 `.upstream-specs/v4.0.24/bundler`，容器内以 `ruby /work/ref/exe/bundle` 运行；celerite 分别由父提交 `2b8bad7`（修前）与含修复的工作树（修后）在容器内 `shards build` 构建；fixture 为 `spec/fixtures/differential/exit-code-app` 加临时 `bin/` 脚本（`shebprobe`/`noxprobe` 带 `#!/usr/bin/env ruby`，`plainprobe` 带 `#!/bin/sh`，`dlprobe` 无 shebang，`longprobe` 带 shebang 且 `sleep 30`）。所有脚本 CRLF 已去除。

修复点：
- exec 位：`find_executable` 的 POSIX 分支改为 `File.file?(candidate) && File.executable?(candidate)`（`src/celerite/cli/commands_install.cr:2813-2817`），Windows 分支保持只查 `File.file?`。
- SIGINT：`run_with_forwarded_signals` 在 `process.wait` 之后用 `status.signal_exit?` 判定，按信号终止时返回 `128 + status.exit_signal.value`（`src/celerite/cli/commands_install.cr:2629-2634`），不再走会抛异常的 `exit_code`；INT trap 转发用 `begin/rescue` 兜住目标已退出。

### 确定性用例（A–F，参考 4.0.24 vs celerite）

| 用例 | 命令要点 | 参考 exit | 修前 celerite | 修后 celerite | 修后 stdout/stderr |
| --- | --- | --- | --- | --- | --- |
| A | shebang + 执行位，`exec shebprobe alpha beta` | 0 | 0 | 0 | 与参考同（`SHEB_RAN`、ARGV、CMD 一致）；仅 `ARGV0` 仍为 `-e`（参考为参考 bundle 路径，独立差异） |
| B | shebang、无执行位，`exec noxprobe` | 127 | 0（`SHEB_RAN`） | 127 | 两行：`bundler: command not found: noxprobe` / ``Install missing gem executables with `bundle install` ``，与参考逐字相同 |
| C | 非 Ruby 脚本、无执行位，`exec plainprobe` | 127 | 126（`bundler: not executable: plainprobe`） | 127 | 同 B 的两行 not found |
| D | 非 Ruby 脚本、有执行位，`exec dlprobe` | 0 | 0 | 0 | `DL_RAN`，与参考一致 |
| E | `BUNDLE_DISABLE_EXEC_LOAD=true`、shebang + 执行位 | 0 | 0 | 0 | 与参考逐字相同（含 `ARGV0=/work/app/bin/shebprobe`） |
| F | `BUNDLE_DISABLE_EXEC_LOAD=true`、shebang、无执行位 | 127 | 0（`SHEB_RAN`） | 127 | 两行 not found，与参考逐字相同 |

结论：A 的 exec 位与非 exec 位判定在修后与参考一致；B/D/F 由 0/126/0 收敛到参考的 127；C 与 E 不回归。剩余差异仅 A 的 `Process.argv0`（`-e` vs 参考 bundle 路径），属既有独立差异，未在本任务处理。

### SIGINT 用例（父进程为 Ruby 驱动，1.2s 后仅向顶层 pid 发 INT）

| 用例 | 参考 | 修前 celerite | 修后 celerite |
| --- | --- | --- | --- |
| S1 `exec ruby sleeper.rb` | `exitstatus=nil termsig=2`，Interrupt traceback | `exitstatus=1`，同 traceback 后有 `celerite internal error: Abnormal exit has no exit code` | `exitstatus=130 termsig=nil`，traceback 后无内部错误行 |
| S2 shebang load 路径 `exec longprobe` | `exitstatus=nil termsig=2`，帧含 `bundler/cli/exec.rb:61:in 'load'` | `exitstatus=1` + 内部错误行，帧为 `-e:7:in 'load'` | `exitstatus=130 termsig=nil`，无内部错误行 |
| S3 `BUNDLE_DISABLE_EXEC_LOAD=true` + shebang exec | `exitstatus=nil termsig=2` | `exitstatus=1` + 内部错误行 | `exitstatus=130 termsig=nil`，无内部错误行 |

结论：celerite 不再打印内部错误并以 130 退出；参考进程则是被 INT 直接杀死（`termsig=2`）。父 shell 的 `$?` 两侧同为 130，但 wait status 编码不同（参考 WIFSIGNALED，celerite WIFEXITED）。此差异如实登记，未强行改为「自杀于信号」。

### 红/绿

容器内（工作树 celerite）：
```
cd /work/src && CELERITE_REFERENCE_BUNDLER_LIB=/work/ref/lib CELERITE_BRIDGE_SERVER=/work/src/assets/bridge/server.rb crystal spec spec/m9_posix_exec_mode_spec.cr
6 examples, 0 failures, 0 errors, 0 pending
task-503 A executable shebang: exit ref=0 cel=0
task-503 B shebang no exec bit: exit ref=127 cel=127 (not found)
task-503 C non-Ruby no exec bit: exit ref=127 cel=127 (not found)
task-503 D executable non-Ruby script: exit ref=0 cel=0
task-503 E disable_exec_load no exec bit: exit ref=127 cel=127
task-503 F SIGINT: reference termsig=2 celerite exit=130
```
同一 spec 对父提交二进制（`CELERITE_RUNTIME_TEST_BINARY=/work/parent/bin/celerite`）：`6 examples, 4 failures`（B、C、E、F 红；A、D 本就正确），红色可复现于修前行为。

Windows 侧：
```
crystal spec spec/m9_differential_exec_resolution_spec.cr spec/m9_posix_exec_mode_spec.cr
5 examples, 0 failures, 0 errors, 1 pending
Pending: M9 POSIX exec-bit resolution and SIGINT exit runs on POSIX hosts only
```
（仓库无 `spec/m9_exec_*.cr`；既有 Windows 差分 spec 全绿，新 spec 在 Windows 落一条 pending。）

### 未验证项与状态

- `Process.argv0` 仍为 `-e`（参考为 bundle 路径），属既有独立差异，未修。
- 仅测 SIGINT；TERM/HUP/QUIT、进程组 Ctrl-C、macOS/BSD、Ruby 4.0.6 未测。
- `docs/roadmap.md` 未改，L180 未勾选；不宣称 M9 完成。

## POSIX 信号扩展（TERM/HUP/QUIT，task-506）

环境与 task-503 相同：Docker `crystallang/crystal:1.22.1`（Ubuntu 26.04.1，Crystal 1.22.1，ruby 3.3.8）；参考实现为 `.upstream-specs/v4.0.24/bundler`，容器内以 `ruby /work/ref/exe/bundle` 运行（CRLF 已去）；celerite 由含 task-503 修复的父提交 `f00b881`（修前）与含本任务修复的工作树（修后）分别 `shards build`；fixture 为 `spec/fixtures/differential/exit-code-app` 加临时 `bin/` 脚本（`sleeper.rb` 直接 `sleep 30`；`longprobe` 带 `#!/usr/bin/env ruby` + 执行位 + `sleep 30`）。驱动复用了 task-503 的 Ruby 脚本：`Process.spawn` 起命令、`sleep 1.2` 后只向顶层 pid 投递信号、读 `Process::Status` 的 `exitstatus`/`termsig`、扫 stdout/stderr，事后用 `ps` 检查 `sleeper.rb`/`longprobe` 是否仍有 `ppid=1` 的残留（`ORPHAN_COUNT`）。shell `$?` 另测一遍：`env --default-signal=<SIG> <cmd> & wait; echo $?`。

### 实测表（修前 celerite vs 参考）

信号只投递给顶层 pid；形态 1 为 `exec ruby sleeper.rb`（非 load 路径），形态 2 为 `exec longprobe`（shebang load 路径）。

| 信号 | 形态 | 参考 exitstatus/termsig | 修前 celerite | 孤儿检查（修前 celerite） | stderr |
| --- | --- | --- | --- | --- | --- |
| TERM | `exec ruby sleeper.rb` | `nil` / 15 | `nil` / 15 | `1021\|ppid=1\|/usr/bin/ruby sleeper.rb`，`ORPHAN_COUNT 1` | 两侧均无 traceback、无内部错误 |
| TERM | `exec longprobe` | `nil` / 15 | `nil` / 15 | `1054\|ppid=1\|/work/app/bin/longprobe`，`ORPHAN_COUNT 1` | 两侧均无 traceback、无内部错误 |
| HUP | `exec ruby sleeper.rb` | `nil` / 1 | `nil` / 1 | `1159\|ppid=1\|/usr/bin/ruby sleeper.rb` | 两侧均无 traceback、无内部错误 |
| HUP | `exec longprobe` | `nil` / 1 | `nil` / 1 | `1192\|ppid=1\|/work/app/bin/longprobe` | 两侧均无 traceback、无内部错误 |
| QUIT | `exec ruby sleeper.rb` | `nil` / 3 | `nil` / 3 | `1297\|ppid=1\|/usr/bin/ruby sleeper.rb` | 两侧均无 traceback、无内部错误 |
| QUIT | `exec longprobe` | `nil` / 3 | `nil` / 3 | `1330\|ppid=1\|/work/app/bin/longprobe` | 两侧均无 traceback、无内部错误 |

修前结论：**等待状态（termsig）本就与参考一致，且无 `celerite internal error`**；缺陷只在「celerite 被信号默认处置杀死后，已 spawn 的子进程无人收割，变成 ppid=1 的孤儿并继续 `sleep 30`」。根因是 `run_with_forwarded_signals` 只 trap INT，TERM/HUP/QUIT 走 Crystal 进程的默认处置，信号不会到达子进程。

### 实测表（修后 celerite）

| 信号 | 形态 | 参考 exitstatus/termsig | 修后 celerite | 孤儿检查（修后） | shell `$?`（参考 / celerite） |
| --- | --- | --- | --- | --- | --- |
| TERM | `exec ruby sleeper.rb` | `nil` / 15 | 143 / `nil` | `LEFTOVER none`，`ORPHAN_COUNT 0` | 143 / 143 |
| TERM | `exec longprobe` | `nil` / 15 | 143 / `nil` | `LEFTOVER none`，`ORPHAN_COUNT 0` | 143 / 143 |
| HUP | `exec ruby sleeper.rb` | `nil` / 1 | 129 / `nil` | `LEFTOVER none`，`ORPHAN_COUNT 0` | 129 / 129 |
| HUP | `exec longprobe` | `nil` / 1 | 129 / `nil` | `LEFTOVER none`，`ORPHAN_COUNT 0` | 129 / 129 |
| QUIT | `exec ruby sleeper.rb` | `nil` / 3 | 131 / `nil` | `LEFTOVER none`，`ORPHAN_COUNT 0` | 131 / 131 |
| QUIT | `exec longprobe` | `nil` / 3 | 131 / `nil` | `LEFTOVER none`，`ORPHAN_COUNT 0` | 131 / 131 |

- shell 侧参考资料在 HUP/QUIT 打印 `bash: line 1: <pid> Hangup …` / `Quit (core dumped) …`，celerite 侧无该行（子进程按信号终止，父进程正常退出）；`$?` 两侧相同，QUIT 的 core dump 语义差异见未验证项。
- 修后任一形态均无残留进程，且 stderr 无 `celerite internal error` / `Abnormal exit`；子进程 TERM/HUP/QUIT 均未产生 Ruby traceback（Ruby 只对 INT 抛 `Interrupt`），与参考一致。

### 修复点

- `run_with_forwarded_signals`（`src/celerite/cli/commands_install.cr:2623-2654`）：POSIX 分支的转发集合由 `[Signal::INT]` 扩为 `[Signal::INT, Signal::TERM, Signal::HUP, Signal::QUIT]`（`:2627-2637`），每个信号 `trap` 内 `process.signal(sig)` 并 `rescue` 兜住已退出的目标；`process.wait` 后仍走 `status.signal_exit? → 128 + exit_signal.value`（`:2640-2643`），ensure 中逐个 `sig.reset`（`:2646-2653`）。
- 语义选择：转发子进程后由 celerite 收割并以 `128+signo` 退出，而不是「按参考语义直接自杀」。理由：celerite 是 spawn 层，直接自杀会把子进程留成孤儿（修前实测）；`128+n` 与 shell `$?` 及 task-503 的 SIGINT 取舍一致。代价是 wait status 编码仍为 WIFEXITED（参考为 WIFSIGNALED），该差异已在 task-503 登记，本次未改。
- Windows 分支未动（`{% unless flag?(:windows) %}` 全包），Windows 语义与 task-470 的结论一致。

### spec 新增（G/H/I）与红/绿

`spec/m9_posix_exec_mode_spec.cr` 在 task-503 的 F 之后新增三条（POSIX 分支，Windows 仍只有一条 pending）：G=TERM、H=HUP、I=QUIT，均用 `exec ruby sleeper.rb`，断言参考进程 `signal_exit?`、celerite `exit_code` 分别 143/129/131，且 celerite stderr 不含 `internal error`/`Abnormal exit`。未把 `exec longprobe`（形态 2）写进 spec：断言同样确定性，但会把该 spec 的运行时长再抬约 1/3，形态 2 的实测数字保留在本表。

容器内（工作树 celerite）：

```
cd /work/src && CELERITE_REFERENCE_BUNDLER_LIB=/work/ref/lib CELERITE_BRIDGE_SERVER=/work/src/assets/bridge/server.rb crystal spec spec/m9_posix_exec_mode_spec.cr
9 examples, 0 failures, 0 errors, 0 pending
task-503 A executable shebang: exit ref=0 cel=0
task-503 B shebang no exec bit: exit ref=127 cel=127 (not found)
task-503 C non-Ruby no exec bit: exit ref=127 cel=127 (not found)
task-503 D executable non-Ruby script: exit ref=0 cel=0
task-503 E disable_exec_load no exec bit: exit ref=127 cel=127
task-503 F SIGINT: reference termsig=2 celerite exit=130
task-506 G TERM: reference termsig=15 celerite exit=143
task-506 H HUP: reference termsig=1 celerite exit=129
task-506 I QUIT: reference termsig=3 celerite exit=131
```

（2 条 `Deprecated Process::Status#exit_signal` 警告来自 spec 断言的取值写法，与产品代码无关。）

Windows 侧：`crystal tool format --check src spec` 退出 0；`shards build` 退出 0；`crystal spec spec/m9_differential_exec_resolution_spec.cr spec/m9_posix_exec_mode_spec.cr` → `5 examples, 0 failures, 0 errors, 1 pending`（pending 文案未变）。

### 未验证项与状态

- 未测进程组 / 前台终端 Ctrl-C（本表只向顶层 pid 投递；celerite 比参考多一个 spawn 转发层，进程组语义仍待测）。
- 未测 macOS/BSD 与 Ruby 4.0.6；未测 `BUNDLE_DISABLE_EXEC_LOAD=true` 下 TERM/HUP/QUIT（task-503 只测了 SIGINT 的该形态）。
- QUIT 的 core dump 未比对：参考资料侧 shell 报 `Quit (core dumped)`，celerite 侧无该行，未检查是否落 core 文件、也未断言 ulimit -c 行为。
- `Process.argv0` 仍为 `-e`（参考为 bundle 路径），属既有独立差异，未修。
- 未测信号重复投递、信号与子进程自然退出竞争、以及转发时子进程已退出（当前 `rescue` 兜住但不记录）。
- `docs/roadmap.md` 未改，L180 未勾选；不宣称 M9 完成。

## task-511 信号竞态与 spec 稳健化

### ① 改前窗口与孤儿风险

`run_with_forwarded_signals` 在 task-506 的实现里先 spawn、后装 trap：`Process.new` 在 `src/celerite/cli/commands_install.cr:2625-2626`（task-511 修改前编号），四个 `Signal#trap` 在其后的 `:2627-2637`。两者之间存在窗口：若 INT/TERM/HUP/QUIT 落在 `Process.new` 返回之后、trap 生效之前，celerite 按默认动作被信号杀死，已经 exec 的子进程被 init 收养（`ppid=1`），成为孤儿。该窗口是静态发现，task-506 的核验未能动态触发（信号能否恰好落在微秒级窗口不可控）；同一实现下已实测到的是另一条孤儿路径：只要 celerite 在信号到达时尚未把信号转发给子进程就退出，子进程即成为孤儿（task-506 修前实测）。

### ② 改后：trap 先于 spawn，pending 转发

- Windows 分支**语义等价，非逐字节不变**（task-515 订正：原写「逐字节不变」失实）。仍由 `{% if flag?(:windows) %}` 包住 `Process.new` / `wait` / `exit_code` 三条语句（`src/celerite/cli/commands_install.cr:2632-2636`），三条语句的调用与顺序不变；但缩进与 `{% if %}` 结构与 task-511 前不同，故只能称语义等价。
- POSIX 分支先建可变持有者 `child : Process? = nil`、`pending : Signal? = nil`（`:2646-2647`），再装四个 trap（`:2648-2660`），之后才 spawn（`:2661-2662`）并赋给 `child`（`:2663`）。
- trap 体内：`child` 已存在则直接 `target.signal(sig)`，否则写入 `pending`（后到者覆盖先到者即可，语义上先投递的那个已足以终止），两路都在 `begin/rescue` 内兜住「目标已退出」（`:2650-2659`）。
- spawn 后立即消费 `pending`：取出、置 nil、向 `spawned.signal(early)` 转发，同样 `rescue` 兜底（`:2664-2670`），再 `status = spawned.wait`（`:2671`）。`wait` 返回后把 `child` 置 nil（`:2674`），避免 ensure 重置 trap 前后到达的信号去 kill 一个已被回收复用的 pid。
- 退出码语义不变：`signal_exit?` → `128 + status.exit_signal.value`（`:2675-2677`），否则 `status.exit_code`；ensure 里四信号 `reset` 未动（`:2680-2688`）。
- 并发说明写在方法注释里（`:2638-2645`）：Crystal 默认调度器单线程协作式，`Signal#trap` 的处理器在独立 signal-safe fiber 执行，因此普通局部变量不会读到撕裂值；`-Dpreview_mt` 构建需要原子持有者，本项目不启用 `preview_mt`（`shard.yml`、CI 均无该 flag），故未引入 `Atomic`。

### ③ spec：就绪轮询 + 孤儿断言

`spec/m9_posix_exec_mode_spec.cr`：

- 常量：`POSIX_EXEC_READY_TIMEOUT=20.0`、`POSIX_EXEC_ORPHAN_TIMEOUT=2.0`、`POSIX_EXEC_POLL_INTERVAL=0.05`、`POSIX_EXEC_READY_MARKER="sleeper.ready"`（`:162-165`）。
- 就绪判定改为「探针自证」：`sleeper.rb` 在 `sleep 30` 之前写 `sleeper.ready`（pid），spec 轮询该文件并核对 pid 仍是 `ruby sleeper.rb` 活进程（`posix_exec_clear_ready_marker` `:175-177`、`posix_exec_probe_running?` `:179-196`、`posix_exec_wait_for_probe` `:198-217`），20s 超时即 fail 并打印 stdout/stderr。F/G/H/I 的八处 `sleep 1.5` 全部替换（每次 spawn 前清 marker：`:363/378/409/424/458/473/507/522`），信号投递后的 `wait` 保留。
  - 与任务书建议的 `pgrep -f sleeper.rb` 不同：实测 argv 在 exec 后立即可见、早于 Ruby 完成 rubygems 启动，按 argv 判就绪会把信号打进启动期（INT 被 Ruby 转成 `Interrupt ... rubygems.rb` 异常），造成假失败；改由探针在进入 `sleep 30` 前自报更严格。
- 孤儿辅助：`posix_exec_orphans(pattern)`（`:222-236`）解析 `ps -eo pid=,ppid=,args=`，取 `ppid == 1` 且 args 含 pattern 的行；`posix_exec_wait_for_no_orphans`（`:240-250`）2s 轮询；`posix_exec_reap_orphans`（`:253-263`）在 ensure 里 KILL 泄漏探针（若 run 失败）。
- G/H/I 在 celerite `wait` 之后、exit code 断言之后新增 `orphans.should be_empty`（`:440/489/538`，失败消息带孤儿行），并在 `puts` 摘要行加 `orphans=<N>`。Windows 分支仍是单条 `pending!`；A–F 语义未变。

实跑（容器 `crystal122-ruby33:verify507` = crystal 1.22.1 + ruby 3.3.8，参考 Bundler 4.0.24；`shards build` 后 `crystal spec spec/m9_posix_exec_mode_spec.cr`）：

```
# 9p 冷挂载（-v C:\Temp\t511\work:/work，df -T . → 9p）
9 examples, 0 failures, 0 errors, 0 pending
task-503 A executable shebang: exit ref=0 cel=0
task-503 B shebang no exec bit: exit ref=127 cel=127 (not found)
task-503 C non-Ruby no exec bit: exit ref=127 cel=127 (not found)
task-503 D executable non-Ruby script: exit ref=0 cel=0
task-503 E disable_exec_load no exec bit: exit ref=127 cel=127
task-503 F SIGINT: reference termsig=2 celerite exit=130
task-506 G TERM: reference termsig=15 celerite exit=143 orphans=0
task-506 H HUP: reference termsig=1 celerite exit=129 orphans=0
task-506 I QUIT: reference termsig=3 celerite exit=131 orphans=0

# 容器本地盘副本（rm -rf /local && cp -a /work /local，df -T . → overlay）
9 examples, 0 failures, 0 errors, 0 pending
（A–I 同一组输出，G/H/I 均 orphans=0）
```

两条实跑均为 9/0；task-506 记录的「9p 冷挂载 4 failures、本地盘 9/0」差异在改为就绪轮询后消失。harness 说明：宿主 `.upstream-specs/v4.0.24/bundler` 是 CRLF 副本，直接挂载会让参考侧多打 `ruby: warning: shebang line ending with \r may cause problems` 并与 B/C 的逐字比较冲突，容器内副本需先转 LF。

### ④ 父/子红灯对照

- **父提交 `2be805b` 源码 + 本任务改后 spec：9 examples, 0 failures, 0 errors, 0 pending。** 任务书假设「孤儿断言在父二进制上必须失败」，实测不成立：`2be805b` 已包含 task-506 的 `7a75bd7`（四信号转发 + 收割），父二进制本就不留孤儿，`orphans=0` 与改后一致。红灯前提因此被推翻，未伪造失败。
- 真正的红灯来自更早的 `f00b881`（task-506 之前，只 trap INT）：同一 spec（诊断版把 G 的孤儿断言提到 exit code 断言之前）→ `9 examples, 0 failures, 3 errors, 0 pending`，G/H/I 三条全红。**task-515 订正**：错误成因不是「launcher 先死、`sleeper.rb` 未达 `sleep 30`」；实测错误为 `RuntimeError: Abnormal exit has no exit code`（`process/status.cr:313`），即被信号终止的 launcher 没有退出码，路径未落到孤儿断言本身。该次未留存完整错误文本（脚本只 `tail -40`，仅留失败用例清单与堆栈尾部）；结论保留，成因按此订正。即：孤儿断言的可达红灯需要「celerite 已转发但未收割」的故障注入，该注入由 task-515 完成（见下节）。
- spawn/trap 窗口本身仍只有代码审查与 pre-506 对照，没有确定性触发——窗口是微秒级竞态，spec 无法定向命中。

### ⑤ 未验证项

- `pending` 的并发语义未做压力测试（单线程协作模型的推理 + 注释，非实测；`preview_mt` 构建未验证）。
- spawn/trap 窗口未动态触发（红灯不成立，见上）；未做故障注入以让孤儿断言变红。
- QUIT 的 core dump 未比对（沿用 task-506 的未验证项）。
- 未测信号在 `spawned.signal(early)` 与 `wait` 之间重复到达、以及子进程先于信号自然退出的竞争（`rescue` 兜住但不记录）。
- 9p 与本地盘的两次实跑都用容器内 LF 参考副本，宿主 CRLF 副本未复跑。

## task-515 孤儿断言可达性修复

### ① 原断言为何假绿：管道 + `Process#wait`

task-511 的 spec 用 `IO::Memory` 接收 celerite 的 stdio；POSIX 上 `Process.new(output: …, error: …)` 会把这些 `IO::Memory` 变成管道。`sleeper.rb` 经 celerite exec 后继承该管道的写端，celerite 被信号杀死后孤儿仍持有写端。Crystal 的 `Process#wait` 在返回前先排空转发 fiber（`C:\msys64\ucrt64\share\crystal\src\process.cr:629-640`）：

```crystal
def wait : Process::Status
  @wait_count.times do
    ex = channel.receive
    raise ex if ex
  end
  @wait_count = 0
  Process::Status.new(system_exit_status: @process_info.wait)
ensure
  close
  @process_info.release
end
```

于是 celerite 的 `wait` 一直阻塞到孤儿（`sleep 30`）退出并关闭管道；spec 的 `wait` 返回时孤儿早已消失，`orphans.should be_empty` 永远看到 0。同一故障注入版上，旧 spec 三例合计 `Finished in 2:10 minutes`（≈ 30s/例），`orphans=0`、`9 examples, 0 failures`——假绿成立。

第二个独立假绿原因：`posix_exec_orphans` 用 `line.strip.split(' ', 3)` 切列，而 `ps` 的 pid/ppid 列间是多个空格，得到 `["1449", "", "     1 /usr/bin/ruby sleeper.rb"]`，`ppid == "1"` 永不成立。即使 `wait` 及时返回，旧解析也永远提取不出孤儿。修复后改用 `split(/\s+/, 3)`。

### ② 改为临时文件后的可观测性

F/G/H/I 每个用例在 `app` 目录建 `ref.out`/`ref.err`/`cel.out`/`cel.err`，以 `File.open(path, "w")` 传给 `Process.new(output:, error:)`；信号投递与 `wait` 逻辑不变。`wait` 返回后关闭句柄、`File.read` 内容用于断言与 `puts`。转发 fiber 不再等管道 EOF，孤儿存活期可被观测。就绪轮询、2s/50ms 孤儿轮询与 ensure 清理保留；解析拆为纯函数 `posix_exec_parse_orphans(ps_output, pattern)`（`spec/m9_posix_exec_mode_spec.cr:245-254`），并在 G 内新增注入测试（`:450-454`）：手写 `ps` 文本含 ppid=1 行与干扰行，断言提取 `["1449 1 /usr/bin/ruby sleeper.rb"]`。捕获辅助函数见 `:205-213`。

### ③ 故障注入前后对照（同一注入版）

注入版：`trap` 体只写 `pending`、不转发；spawn 后若 `pending` 非空则直接返回 `128 + n`，不 `wait`。容器 `crystal122-ruby33:verify507`（Crystal 1.22.1 + Ruby 3.3.8，参考 Bundler 4.0.24），9p 挂载，`shards build` 后跑同一 spec 文件。

before（`f8c0efc` 版 spec：`IO::Memory` + 旧解析）：

```
9 examples, 0 failures, 0 errors, 0 pending
Finished in 2:10 minutes
task-506 G TERM: reference termsig=15 celerite exit=143 orphans=0
task-506 H HUP: reference termsig=1 celerite exit=129 orphans=0
task-506 I QUIT: reference termsig=3 celerite exit=131 orphans=0
```

after（本任务 spec，同一注入版二进制）：

```
9 examples, 3 failures, 0 errors, 0 pending
Finished in 16.12 seconds
task-506 G TERM: reference termsig=15 celerite exit=143 wait_after=0.01s orphans=2
task-506 H HUP: reference termsig=1 celerite exit=129 wait_after=0.01s orphans=1
task-506 I QUIT: reference termsig=3 celerite exit=131 wait_after=0.01s orphans=1

Failures:
  1) M9 POSIX exec-bit resolution and SIGINT exit G: forwards TERM to the child and exits 143 without orphaning it (task-506)
     Failure/Error: {% if flag?(:windows) %}

       orphaned sleeper.rb after SIGTERM: 407 1 /usr/bin/ruby sleeper.rb | 425 1 /usr/bin/ruby sleeper.rb
  2) M9 POSIX exec-bit resolution and SIGINT exit H: forwards HUP to the child and exits 129 without orphaning it (task-506)
     Failure/Error: {% if flag?(:windows) %}

       orphaned sleeper.rb after SIGHUP: 483 1 /usr/bin/ruby sleeper.rb
  3) M9 POSIX exec-bit resolution and SIGINT exit I: forwards QUIT to the child and exits 131 without orphaning it (task-506)
     Failure/Error: {% if flag?(:windows) %}

       orphaned sleeper.rb after SIGQUIT: 541 1 /usr/bin/ruby sleeper.rb
```

失败消息含真实 `ppid=1` 的 `ruby sleeper.rb` 行，`wait_after` 为 0.01s（≪30s），孤儿断言由此可达。

### ④ 干净版仍 9/0

同一 spec 对干净二进制：9p 挂载 `9 examples, 0 failures, 0 errors, 0 pending`（G/H `wait_after=0.01s`、I `1.93s`，均 `orphans=0`）；容器本地盘副本同样 9/0（G/H `0.01s`、I `1.58s`）。Windows 侧仍为单 pending（`1 examples, 1 pending`，spec 的 `{% if flag?(:windows) %}` 结构未改）；A–E 未动，F 仅新增 `wait_after` 打印，语义不变。

## task-508 勾选裁定（hanlin-t508）

- 裁定：**A（可勾）**。L180 六项（`bundler/inline`、嵌套 exec、Ruby shebang、`disable_exec_load`、信号、退出码）逐项结论均为「满足」——每项都有差分证据（裁定全文见 hanlin-t508 的复核；本文件汇总各 task 实测）。
- 六项逐项结论：
  - `bundler/inline`：满足（差分证据见 `spec/m9_differential_inline_spec.cr` 与对应差分夹具，参考 Bundler 4.0.24 同义委托比较，见 D2）。
  - 嵌套 exec：满足（差分证据见 `spec/m9_differential_nested_exec_spec.cr`；RUBYLIB 同源重复条目为既有声明差异，见 D7）。
  - Ruby shebang：满足（Windows 侧经 `.bat` wrapper 的 `Kernel.load` 路径与参考一致，C1–C3 输出相同；POSIX 侧 task-502/503 证实可执行位、load 路径与 `disable_exec_load` 行为与参考一致；Windows 不可独立观测与 POSIX 非 env-ruby 参数语义未测，见 D5/D6）。
  - `disable_exec_load`：满足（POSIX task-502/503 证实 shebang+执行位/无执行位两形态与参考一致；Windows 侧见 task-470 差分，见 D2）。
  - 信号：满足（POSIX INT/TERM/HUP/QUIT 转发与 `128+n` 退出码已实测，task-503/506；参考为 WIFSIGNALED + termsig，shell `$?` 一致，见 D4；Windows 信号不可定向投递、`run_with_forwarded_signals` Windows 编译期不 trap，见 D5）。
  - 退出码：满足（无 wrapper 127、非 Ruby `.bat` 0、带/不带执行位等场景与参考对齐，task-470/503；POSIX 信号退出码为 `128+n`，见 D4）。
- 残余差异 9 条归属：
  1. argv0：POSIX load 路径 `Process.argv0` 为 `-e`（`$0`/ARGV/cmdline 已一致），属已声明差异（D3）。
  2. wait status 编码：POSIX 信号等待状态为 WIFEXITED + exit_code `128+n`（130/143/129/131），参考为 WIFSIGNALED + termsig，属已声明差异（D4）。
  3. Windows shebang 不可独立观测：C1–C3 经 `.bat` wrapper 的 `Kernel.load` 执行，首行 shebang 仅作注释；三者输出相同不代表 shebang 解释器语义已验证（D5/D6）。
  4. Windows 信号不可达：INT/CTRL_BREAK 不可定向投递，`run_with_forwarded_signals` 的 trap 在 Windows 编译期不编译（D5）。
  5. 未测项：POSIX 进程组/前台 Ctrl-C、macOS/BSD、Ruby 4.0.6、QUIT core dump、`BUNDLE_DISABLE_EXEC_LOAD` 下 TERM/HUP/QUIT、信号与自然退出竞争、带扩展名裸命令 126/127 归类、Windows `.com` 同名兄弟、非 env-ruby shebang 参数语义（D6）。
  6. RUBYLIB 重复：嵌套 exec 的 RUBYLIB 同源重复条目为既有声明差异（D7）。
  7. 证据链局限：Windows 差分 spec 硬编码 `bin/celerite.exe`；POSIX 证据仅 Docker `crystallang/crystal:1.22.1` + ruby 3.3.8 + Bundler 4.0.24；inline/嵌套 exec/`disable_exec_load`/退出码/exec-resolution 为同义委托比较（celerite 侧默认委托参考 Bundler），非原生实现证明（D1/D2）。
  8. C-cross-001 claim 漂移：`docs/compat-claims/cross-cutting.md` 的 C-cross-001 仅提 INT 的文案已随本提交更正（D8）。
  9. L180≠M9 完成：L180 勾选不表示 M9 完成、`:183` 未达成、L179/L181 仍未勾（D9）。
- D1–D9 全文索引：
  - D1 Windows 差分 spec 硬编码 `bin/celerite.exe`；POSIX 证据仅 Docker `crystallang/crystal:1.22.1` + ruby 3.3.8 + Bundler 4.0.24。
  - D2 inline/嵌套 exec/`disable_exec_load`/退出码/exec-resolution 为同义委托比较（celerite 侧默认委托参考 Bundler），非原生实现证明。
  - D3 POSIX `Process.argv0` 为 `-e`（`$0`/ARGV/cmdline 已一致）。
  - D4 POSIX 信号等待状态为 WIFEXITED + exit_code `128+n`（130/143/129/131），参考为 WIFSIGNALED + termsig，shell `$?` 一致。
  - D5 Windows 信号（INT/CTRL_BREAK）不可定向投递，`run_with_forwarded_signals` Windows 编译期不 trap。
  - D6 未覆盖：POSIX 进程组/前台 Ctrl-C、macOS/BSD、Ruby 4.0.6、QUIT core dump、`BUNDLE_DISABLE_EXEC_LOAD` 下 TERM/HUP/QUIT、信号与自然退出竞争、带扩展名裸命令 126/127 归类、Windows `.com` 同名兄弟、非 env-ruby shebang 参数语义。
  - D7 嵌套 exec 的 RUBYLIB 同源重复条目为既有声明差异。
  - D8 `docs/compat-claims/cross-cutting.md` C-cross-001 文案漂移随本提交更正。
  - D9 L180 勾选不等于 M9 完成、`:183` 未达成、L179/L181 仍未勾。
- 本勾选不宣称 M9 完成、`:183` 未达成；L179/L181 仍未勾。
