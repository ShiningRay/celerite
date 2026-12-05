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
