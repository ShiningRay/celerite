# Windows 单列实现计划（task-617）

本文档即 `docs/roadmap.md:96` 第二项门槛「Windows 单列实现计划」所指的交付物，可被该行勾选文本直接引用。

- 定位：**计划**，不是完成声明。`docs/roadmap.md:98` 的验收结论不因本文档改变，仍为「未完整通过」。
- 基线：HEAD `5984e28fcec5ddc47a2e9ed3549043e9fe4cbee8`，除下文「未验证」外，所有锚点在本次任务中按该 commit 实读。
- 证据分级：每节标注「实读」（本次读源码/spec/命令输出）或「未验证」。

## 1. 「Windows 单列」的定义

本仓库的 Windows 单列指：下列四类实现与测试在源码上独立成支、在 CI 上有 Windows 专属腿，不与 POSIX 分支共用同一编译单元或同一份断言。

| 类别 | 单列内容 | 锚点（实读） |
| --- | --- | --- |
| ① 进程与信号 | `bundle exec` 的转发层在 Windows 编译期不存在：只 spawn、wait、取 `exit_code`，不 `trap`；POSIX 才装 INT/TERM/HUP/QUIT 的转发器 | `src/celerite/cli/commands_install.cr:2657`（`run_with_forwarded_signals`）、`:2659`（`{% if flag?(:windows) %}`）、`:2662-2663`（Windows 分支只有 `wait`/`exit_code`）、`:2678`（POSIX 的四个信号） |
| ② 文件与路径 | glob 不拼分隔符、锁文件行尾保留、`bin/ruby.exe` 候选、可执行后缀表 | `src/celerite/glob.cr:2-7`、`src/celerite/lockfile/writer.cr:8-19`、`src/celerite/cache_identity.cr:414` 与 `:436`、`src/celerite/cli/commands_install.cr:2887` |
| ③ 原生扩展工具链 | 扩展走 Ruby 工具链；Windows 上由 RubyInstaller 的 `Gem.pre_install` hook 把 `msys_bin` 前置进 PATH，桥只复放已注册 hook，不硬编码 MSYS2 路径表 | `assets/bridge/server.rb:1720-1748`（注释与 `run_extension_pre_install_hooks`）、`:1750-1752`（`op_build_extension`）、`:1804`（调用点） |
| ④ 已声明差异 | Windows 不能定向投递/捕获信号；POSIX load 路径的 `Process.argv0` 为 `-e` | `crystal/system/win32/signal.cr:6`（`NotImplementedError`，本机 `C:\msys64\ucrt64\share\crystal\src\crystal\system\win32\signal.cr`）；`docs/roadmap-evidence/M9-l180-exec-exit-codes.md:118` |

单列的判定标准（用于 W1 验收）：一个行为若在 Windows 上有独立实现或独立断言，必须满足两条——

1. 该实现处于 `{% if flag?(:windows) %}` 编译域，或位于只在 Windows 执行的代码路径（如 `Gem.win_platform?` 早退）；
2. 有 Windows 专属 spec，或该 spec 在非 Windows 上**自跳过**且理由写在文件头（示例：`spec/m8_bridge_extension_msys2_path_spec.cr:15-18` 的 skip 理由）。

反面例子（不算单列）：让 POSIX spec 顺带在 Windows 上跑、失败时靠 `skip`/`rescue` 吞掉。

## 2. 现状锚点

| 现象 | 锚点（实读） | 现有覆盖 | 判定 |
| --- | --- | --- | --- |
| Windows 信号不可定向投递 | `crystal/system/win32/signal.cr:6` 起 `trap`/`trap_handler?`/`reset`/`ignore` 全抛 `NotImplementedError`；celerite 在 `src/celerite/cli/commands_install.cr:2659` 编译期绕开 | `docs/roadmap.md:81` 记为已声明差异；`docs/roadmap.md:180` D5；task-213 证据记录 14 次 Ctrl-C 投递未生效 | 已声明差异，不修 |
| lockfile CRLF 保留 | `src/celerite/lockfile/writer.cr:8-19`（已有 CRLF 才转 CRLF、只抬孤 LF，`(?<!\r)\n`）；`:26-30` 临时文件 + fsync + rename | `spec/m7_lockfile_line_endings_spec.cr:64/89/100/111` 四例；夹具 `fixtures/differential/lock-preserve-crlf` | 已实现，缺 gate 级覆盖 |
| msys2 工具链与 `PATH` 要求 | `assets/bridge/server.rb:1723-1730`（RubyInstaller 把 `ruby_bin;mingw_bin;msys_bin` 前置）、`:1732-1738`（复放 hook 而非硬编码）、`:1742`（`return unless Gem.win_platform?`） | `spec/m8_bridge_extension_msys2_path_spec.cr:68`（"builds racc 1.8.1 with a controlled PATH that has no make"）、`:96`；非 RubyInstaller 布局自跳过（`:15-18`） | 已实现，Windows 腿未单独跑该 spec |
| 本机构建本身要求 MSYS2 在 `PATH` | 实测：`crystal build --no-codegen src/cli.cr` 在未前置 `C:\msys64\usr\bin` 时失败，原文 `Error: error executing command: sh -c 'hash pkg-config 2> /dev/null || printf %s false': 系统找不到指定的文件。`（`src` 引用 `openssl/lib_crypto.cr:24`） | 本任务实跑；CI 各腿经 `shell: bash` 天然满足 | 环境要求，非代码缺陷 |
| `.exe` / 可执行判定 | `src/celerite/cache_identity.cr:414`（`windows ? %w[ruby.exe ruby] : %w[ruby]`）、`:436`、`src/celerite/cli/commands_install.cr:2887`（`["", ".bat", ".cmd", ".exe"]`）、`:2895`/`:2912`（后缀候选） | 夹具 `binstubs-shebang`、`binstubs-shebang-line`、`install-binstub-bat-crlf`；`spec/m7_binstubs_template_spec.cr`、`spec/m7_binstubs_path_source_spec.cr` | 已实现，argv0 语义未单列断言 |
| `Process.argv0` 差异 | `docs/roadmap-evidence/M9-l180-exec-exit-codes.md:118`（load 路径参考为 `exe/bundle`，我方 `-e`）；`:198` 记为未修 | 仅文档记录，无 spec | 已声明差异 |
| 原生扩展构建 | `assets/bridge/server.rb:1752` 起的 `op_build_extension`（`Gem.set_target_rbconfig`、`Gem::Ext::Builder` 直调）、`:1739` 的 `EXTENSION_BUILD_HOOK_INSTALLER` 桩 | 同 msys2 spec；差分夹具 `doctor-diagnose-windows` | 已实现，跨平台 gate 未覆盖 |
| `Dir.glob` 反斜杠 | `src/celerite/glob.cr:2-7`（Windows 的 `Dir.glob` 把 `\` 当转义，`File.join` 拼出的绝对路径永不匹配；改为列目录 + `File.match?` basename），`Glob.paths` 在 `:12-19`，调用点 `src/celerite/installed_index.cr:103`、`src/celerite/install_fast_path.cr:650`、`src/celerite/resolution.cr:1075`、`src/celerite/runtime_facts.cr:228` | 夹具 `path-glob-default-nested`、`add-glob-expand` 等；`Dir.glob` 默认跳过点目录的教训在 `spec/m9_install_worker_spec.cr:134`、`:141`、`:488`、`:415`（`File::MatchOptions::All` 才可见点目录） | 已实现，缺 Windows 专属 spec |
| `File.executable?` 弃用警告 | 实测 `crystal build --no-codegen src/cli.cr`（Crystal 1.22.1）输出 2 条 `Warning: Deprecated File.executable?. Use` `` `File::Info.executable?` `` ` instead`，位置 `src/celerite/cli/commands_install.cr:2504` 与 `:2601` | 无 | 待清理 |
| 路径显示归一 | `script/fast-path-gates:51`（`normalized_path`）把 `C:\...` 归一成 `/` 再比较 | 各差分夹具（`PASS` 行的路径输出） | 已实现 |
| 进程锁与大小写 | `spec/process_lock_spec.cr:112`（"canonicalizes relative roots and Windows path case to the same lock"） | 同 spec 5 例；CI gate 直接跑该 spec（`.github/workflows/fast-path-gates.yml:86`） | 已实现，gate 已覆盖 |
| 文件系统错误映射 | `src/celerite/filesystem_errors.cr:30`（`Errno::EOPNOTSUPP`）；task-614 记录 macOS 需 sed 补丁、Windows 段被编译掉 | `spec/m7_filesystem_error_mapping_spec.cr`；差分 `install-lockfile-path-is-directory`(32)、`install-bundle-path-is-file`(13) | 已实现 |

## 3. 切片

依赖关系：W1 是守卫，其余切片互相独立；W2/W3/W4/W5/W6 可在 W1 之后并行；每个切片必须能在 CI 的 Windows 腿与本地 PowerShell + `bash`（Git Bash）双环境复跑。

### W1 平台编译域守卫

- 目标：把「Windows 单列」从约定变成机器可查的守卫，防止后续改动把 POSIX-only 调用（`Signal::`、`Process.signal`、`File.executable?`）漏进 Windows 分支。
- 动作：新增 `spec/win32_standalone_guard_spec.cr`（跨平台可跑，纯静态扫描）：解析 `src/**/*.cr`，对 `{% if flag?(:windows) %}` … `{% end %}` 之外的 Windows 可见代码断言不出现 `Signal::`（`run_with_forwarded_signals` 的 Windows 分支在 `src/celerite/cli/commands_install.cr:2659-2663` 已满足）；并断言 `src/celerite/glob.cr`、`src/celerite/lockfile/writer.cr` 未被 POSIX 专用 API 引用。
- 命令：`crystal spec spec/win32_standalone_guard_spec.cr`（Windows 腿与 ubuntu 腿都跑）。
- 可执行判据：spec 0 failures；故意在 Windows 分支插入 `Signal::INT` 时该 spec 必须失败（用 `git stash`/临时补丁验证一次，不留仓）。
- 夹具：无。

### W2 信号差异固化

- 目标：把「Windows 无法 trap」从散文差异变成可执行断言。
- 动作：新增 `spec/win32_signal_disposition_spec.cr`，`{% if flag?(:windows) %}` 下断言 `Signal::INT.trap { }` 抛 `NotImplementedError`（消息含 `Crystal::System::Signal.trap`，见 `crystal/system/win32/signal.cr:6`）；非 Windows 下 `pending "POSIX trap implemented"` 并给出理由。同时断言 `run_with_forwarded_signals` 的 Windows 路径能正常回收子进程退出码（复用 `spec/m9_differential_exit_code_spec.cr` 的退出码矩阵 0/1/2/7/17）。
- 命令：`crystal spec spec/win32_signal_disposition_spec.cr spec/m9_differential_exit_code_spec.cr`。
- 可执行判据：Windows 腿绿；该 spec 不得用 `rescue` 吞掉 `NotImplementedError` 之外的异常。
- 夹具：无（子进程用 `ruby -e 'exit N'`）。

### W3 锁文件行尾进 gate

- 目标：CRLF 保留从「有 spec」升级到「gate 级差分 + spec 双覆盖」。
- 动作：在 `.github/workflows/fast-path-gates.yml` 的 gate 步骤后追加一步跑 `crystal spec spec/m7_lockfile_line_endings_spec.cr`；并把夹具 `fixtures/differential/lock-preserve-crlf` 纳入 gate 的差分回归清单（`bash script/differential lock-preserve-crlf`，双 profile `4.0.24` / `2.7.2`）。
- 命令：`bash script/differential lock-preserve-crlf`；`BUNDLER_REF_VERSION=2.7.2 bash script/differential lock-preserve-crlf`；`crystal spec spec/m7_lockfile_line_endings_spec.cr`。
- 可执行判据：两次差分 `PASS`、spec 4 例绿；断言必须逐字节比对（`writer.cr:8-19` 的 `(?<!\r)\n` 语义），不得只比 `\r\n` 是否存在。
- 夹具：`lock-preserve-crlf`。

### W4 原生扩展 + MSYS2 PATH

- 目标：Windows 扩展构建的「无 `make` 也能装」在 CI Windows 腿上有独立绿灯。
- 动作：CI gate 步骤追加 `crystal spec spec/m8_bridge_extension_msys2_path_spec.cr`（Windows 上 2 例真跑；非 RubyInstaller 布局自跳过）；差分回归补 `install-binstub-bat-crlf`、`doctor-diagnose-windows`。
- 命令：`crystal spec spec/m8_bridge_extension_msys2_path_spec.cr`；`bash script/differential install-binstub-bat-crlf doctor-diagnose-windows`。
- 可执行判据：Windows 腿 2 例、0 skipped；非 Windows 腿 2 例 `skipped` 且 skip 原因取自 `:15-18` 的文件头约定；差分双侧 `PASS`。
- 夹具：`install-binstub-bat-crlf`、`doctor-diagnose-windows`。

### W5 `.exe` / argv0 单列断言

- 目标：`bin/ruby.exe` 候选与 `Process.argv0` 差异有 Windows 专属断言，不再只靠文档。
- 动作：新增 `spec/win32_binstub_locator_spec.cr`（Windows 编译域）：断言 `cache_identity.cr:414/436` 的候选序列在 Windows 命中 `bin/ruby.exe`、在 POSIX 命中 `bin/ruby`；新增 `spec/win32_argv0_spec.cr` 断言 load 路径 `Process.argv0` 在 Windows 为 `celerite.exe` 绝对路径、POSIX 为 `-e`（记录既有差异，`docs/roadmap-evidence/M9-l180-exec-exit-codes.md:118`）。
- 命令：`crystal spec spec/win32_binstub_locator_spec.cr spec/win32_argv0_spec.cr spec/m7_binstubs_path_source_spec.cr`。
- 可执行判据：两 spec 在 Windows 腿绿且非 `pending`；断言值来自 `RbConfig::CONFIG["ruby_install_name"]`/`Process.executable_path`，不得硬编码 `C:\Ruby40-x64` 之类本机路径。
- 夹具：`binstubs-shebang`、`binstubs-shebang-line`。

### W6 glob 反斜杠与点目录

- 目标：把 `src/celerite/glob.cr` 的 Windows 语义与「点目录默认不可见」的教训固化为 Windows 专属 spec。
- 动作：新增 `spec/win32_glob_spec.cr`（Windows 编译域）：用 `File.join(Dir.tempdir, "t617", ...)` 构造含点目录的树，断言 `Celerite::Glob.paths` 能列出 `*.gem`/`*.gemspec`；断言「`Dir.glob` 直接吃 `File.join` 结果为空、而 `Glob.paths` 非空」这一差异（`glob.cr:2-7` 的原因）。
- 命令：`crystal spec spec/win32_glob_spec.cr spec/m9_install_worker_spec.cr`；差分 `bash script/differential add-glob-expand path-glob-default-nested`。
- 可执行判据：Windows 腿绿；反假绿：把 `Glob.paths` 换成 `Dir.glob(File.join(dir, pattern))` 后该 spec 必须失败（本地验证一次，不留仓）。
- 夹具：`add-glob-expand`、`path-glob-default-nested`。

### W7 清理 `File.executable?` 弃用

- 目标：消掉实测的 2 条弃用警告，保持 `crystal build --no-codegen` 零 warning。
- 动作：把 `src/celerite/cli/commands_install.cr:2504`、`:2601` 的 `File.executable?` 换成 `File::Info.executable?` 等价物（`File.info(path).permissions.executable?`）；`:2895` 的第三处若仍触发按同法处理。语义保持「能否执行」而非「是否有 x 位」（Windows ACL 语义），替换后必须用 `spec/m9_differential_exec_resolution_spec.cr` 的 126/127 用例验证不改变归类。
- 命令：`crystal build --no-codegen src/cli.cr`（stderr 必须为空）；`crystal spec spec/m9_differential_exec_resolution_spec.cr spec/m7_binstubs_template_spec.cr`。
- 可执行判据：`crystal build --no-codegen src/cli.cr` 退出 0 且无 `Warning:` 行；差分 `exec-resolution-app`、`binstubs` 双侧 `PASS`。
- 夹具：`exec-resolution-app`、`binstubs`。

## 4. 未验证

- **未在 GitHub Windows 腿上逐条跑本计划的命令**：W1–W7 的命令只在本地 Windows 10 + Crystal 1.22.1 + Git Bash 组合下验证过其中一部分（`crystal build --no-codegen`、`crystal spec spec/process_lock_spec.cr` 等既有绿），新增 spec 尚未编写，故「切片可执行」指命令形式可行，不指断言已存在。
- **未实测 Windows 信号定向投递**：`crystal/system/win32/signal.cr:6` 只证明 `trap` 未实现，不证明 Ctrl-C 一定不可被其它机制捕获（如 `SetConsoleCtrlHandler`）；参考的 `Quitting...`+exit 1 原文取自源码锚点或既往记录，未在本轮复现（task-213 记录 14 次投递未生效）。
- **`File::Info.executable?` 在 Windows 上的语义未验证**：只知道编译器建议该替换，未验证它对 `.bat`/`.cmd` 与 ACL 的判定是否与 `File.executable?` 一致；W7 因此以差分归类为判据而非逐一读 ACL。
- **`macos-15-intel` / Windows ARM64 未覆盖**：矩阵只有 `windows-latest`(x64)、`ubuntu-latest`、`macos-latest`(arm64)，无 Intel macOS 腿、无 Windows ARM64 腿。
- **未跑全量 `crystal spec`**：本任务只跑与矩阵/文档相关的检查；按约束未跑 `script/bench_m9.rb`。
- **`spec/m8_bridge_extension_msys2_path_spec.cr` 在本机是否真跳过**：文件头声明非 RubyInstaller 布局自跳过（`:15-18`），本轮未执行该 spec 取证。
