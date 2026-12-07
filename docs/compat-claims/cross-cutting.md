# 贯穿性断言（cross-cutting）

宿主限制、M0–M6 遗留、以及跨多个 M7 子项的边界结论。

## C-cross-001 `bundle exec` 的子进程在 POSIX 上转发 INT/TERM/HUP/QUIT，Windows 上共享控制台不 trap

- 状态：已声明差异
- 参考行为（4.0.24）：trap 整个进程组，子进程随父进程终止（参考侧按信号终止时 wait status 为 WIFSIGNALED）
- 我方行为：POSIX 上 `run_with_forwarded_signals` 转发 INT/TERM/HUP/QUIT（`src/celerite/cli/commands_install.cr:2628-2653`），子进程按信号终止后 celerite 以 `128 + signo` 退出（等待状态为 WIFEXITED + exit_code，shell `$?` 与参考一致）；Windows 上该 trap 在编译期排除，不转发信号，子进程共享控制台（`src/celerite/cli/commands_install.cr:2546` 的 `trap("INT", "DEFAULT")` 仅用于可加载脚本的 Ruby 适配器路径）
- 判据：`crystal spec spec/m7_exec_spec.cr`；POSIX 差分见 `docs/roadmap-evidence/M9-l180-exec-exit-codes.md`（task-503/506）
- 边界：Windows 的信号语义不作兼容声明；POSIX 进程组/前台 Ctrl-C、QUIT core dump、TERM/HUP/QUIT 与 `BUNDLE_DISABLE_EXEC_LOAD` 组合未覆盖
- 生效：M2–M6 期间；task-503/506 扩展 POSIX 信号面
- 取代：无

## C-cross-002 可直接加载的 Ruby 脚本走 `Kernel.load` 运行时适配器，`disable_exec_load` 可绕过

- 状态：已声明差异
- 参考行为（4.0.24）：同样用 `Kernel.load` 装载可执行脚本，`disable_exec_load` 时走普通 exec
- 我方行为：适配器设 `$0`/ARGV/进程标题、把 SIGINT 还原为 `DEFAULT` 后 `Kernel.load`（`src/celerite/cli/commands_install.cr:1768-1769`）；这是 Ruby 进程适配器，不是 Crystal 内原生 load，脚本级进程内状态变更不作兼容声明
- 判据：`bash script/differential exec-loader exec-loader-disabled exec-thor-version`
- 边界：仅覆盖这三个夹具的形态
- 生效：M2–M6 期间
- 取代：无

## C-cross-003 install / update / pristine 在 `<bundle_path>/bundler` 上取独占锁，并发运行串行化

- 状态：已实现
- 参考行为（4.0.24 = 2.7.2）：同样在 bundle 路径上加独占文件锁
- 我方行为：`ProcessLock` 用标准库 `flock_exclusive` 及 Win32 等价物（`src/celerite/cli/commands_install.cr:44`）
- 判据：`crystal spec spec/process_lock_spec.cr spec/process_race_spec.cr`
- 边界：`process_race_spec` 验证的是独立 OS 进程持有锁时竞争者阻塞，不是分布式锁
- 生效：M2–M6 期间
- 取代：无

## C-cross-004 cooldown 按候选所属源生效（CLI > config > 源级），但主远程为 `file:` 时仍全局短路

- 状态：已声明差异
- 参考行为（4.0.24）：cooldown 按候选所属源取数；优先级 CLI `--cooldown` > config `BUNDLE_COOLDOWN` > Gemfile `source ... cooldown:`（bundle-config(1)）；非法值报 `Expected numeric value for '--cooldown'`
- 我方行为：`src/celerite/resolution.cr:891` 的 `cooldown_excluded?(name, version, created_at, remote)` 接收候选 `remote`；`:900` 取 `@cooldown_days || @definition.config.cooldown_days || source_cooldown(remote)`；`:920-933` 的 summary 按条目 `remote` 重算天数；`:1175-1191` 的 `index_specs_from_remote` 把 `remote` 传进 `cooldown_excluded?`，旧「只对 primary 求值」已解除。残差：`:896-898` 仍 `return false if primary_remote.starts_with?("file:")`，按主远程而非候选源短路；`exec` 等非适用命令不做额外加固
- 判据：`crystal spec spec/m7_cooldown_resolution_spec.cr`（`source-level cooldown` 5 例：源级 30 天过滤+summary、config 覆盖、CLI 覆盖、源级 0=off、scoped 源优先于主源）；`bash script/differential outdated-cooldown-http outdated-cooldown-table`（数值/非法值面）
- 边界：CLI 端到端优先级只在 Resolution 层断言，未跑 `outdated`/`install` 全命令面；`.tmp-t589/reference-results.jsonl`、`reference-multisource-results.jsonl` 未入库；2.7.2/POSIX/真实索引/CDN 未测。保持 `已声明差异` 而非 `已实现`：源级语义已实现并有 spec 钉住，但 `file:` 主源短路仍是按主远程的未对齐面，且参考侧 CLI 端到端优先级未入库，不足以声明逐命令等价
- 生效：task-589（83191b8）
- 取代：无

## C-cross-005 `add --group` 在 2.7.2 profile 下 deferred，不是 passed

- 状态：已声明差异
- 参考行为（2.7.2）：为 lockfile 声明的 Bundler 版本会从 rubygems.org 自动安装 4.0.24，离线沙箱无网络
- 我方行为：不适用；4.0.24 profile 下该夹具为绿
- 判据：`bash script/differential add-group`
- 边界：2.7.2 路径只作记录，不作兼容声明
- 生效：M7 期间
- 取代：无

## C-cross-006 纯 Ruby gem 先于原生扩展 gem 安装，顺序由 `cache-all-platforms` 探针钉住

- 状态：已实现
- 参考行为（4.0.24）：同一安装批次内纯 Ruby gem 先装、原生扩展后装
- 我方行为：同序，被 `cache-all-platforms` 的安装顺序探针固定
- 判据：`bash script/differential cache-all-platforms`
- 边界：只对全新 install / update 的顺序作声明
- 生效：M7 期间
- 取代：无

## C-cross-007 安装后的 `.gemspec` 采用 RubyGems stub 格式，与参考模式一致

- 状态：已实现
- 参考行为（4.0.24）：安装树里的 spec 是 Ruby stub 文件，不是 Marshal
- 我方行为：同格式，由 install/exec 差分夹具验证
- 判据：`bash script/differential install-force`
- 边界：验证锚在安装树比较的路径与内容探针上，不是逐字节比较
- 生效：M7 期间
- 取代：无

## C-cross-008 Ruby 运行时默认优先 manifest 适配层、失败回落参考的 `bundler/setup`，不是独立轻量 Ruby 运行时

- 状态：已声明差异
- 参考行为（4.0.24）：`Bundler.setup`
- 我方行为：`celerite exec` 在 `CELERITE_RUNTIME` 未设或为 `auto` 时，先按安装期 manifest 与 Gemfile.lock 依次校验 12 道闸，全过则加载 `assets/runtime/setup.rb` 适配层（最小 `Bundler.setup`/`require`/`definition`，definition 已声明差异 D-def-1..9）；任一闸不满足回落参考 `bundler/setup`。`CELERITE_RUNTIME=reference` 无条件走参考，`manifest` 强制适配层、失败即关（无 lock exit 5，adapter 路径含空格 exit 1）。仅支持 GEM 源，PATH/GIT/PLUGIN 源回落参考。
- 判据：`bash script/differential ruby-api`
- 边界：适配层不是独立轻量 Ruby 运行时，也不完整实现 Bundler 公共 API；`ruby-api` 证明的是选定场景经适配层或参考边界的行为等价，未覆盖 Linux/macOS/CI、跨 Ruby/Bundler 版本、真实 native `.so` 加载与默认路径性能
- 生效：M7 期间
- 取代：无

## C-cross-009 并发下载按 name/version/platform 做进程内 single-flight 去重，不声称分布式互斥

- 状态：已声明差异
- 参考行为（4.0.24）：下载缓存按内容寻址，同一 gem 并发请求只下载一次
- 我方行为：内容寻址缓存的进程内 single-flight 去重（`src/celerite/downloader.cr:13`）；跨进程靠 C-cross-003 的 bundle 路径独占锁串行化，不是分布式锁
- 判据：`crystal spec spec/process_lock_spec.cr`
- 边界：进程内语义，不跨进程
- 生效：M7 期间
- 取代：无

## C-cross-010 `BUNDLE_GEMFILE` 指向缺失路径时，读类命令统一报单行 `<绝对路径> not found` 并 exit 10

- 状态：已实现
- 参考行为（4.0.24；2.7.2 同族）：`lib/bundler/definition.rb:38` 在 `Definition` 构造时 `raise GemfileNotFound, "#{gemfile} not found" unless gemfile.file?`；`shared_helpers.rb:263-265` 的 `find_gemfile` 只做路径解析、不校验存在性；`friendly_errors.rb:35` 以 `wrap: true` 输出该消息并映射 exit 10。命令族：`list`/`check`/`show`/`outdated`/`lock`/`binstubs`/`info`/`platform`/`add`/`remove`/`doctor`/`licenses`/`pristine`/`fund`/`console`。
- 我方行为：`src/celerite/definition.cr:29-35` 的 `validate_gemfile_env!` 在 `Definition` 构造（`src/celerite/definition.cr:51`）校验 `BUNDLE_GEMFILE` 指向的文件，缺失即抛 `GemfileNotFound`；`src/celerite/cli/commands.cr:126` 按命令打开该开关，`:434` 的 `RAW_GEMFILE_READ_COMMANDS` 把写类命令排除在外，`src/celerite/cli.cr:28` 每次 `CLI.run` 复位；`src/celerite/errors.cr:259-266` 给该异常 status 10 与 `wrap? == true`。
- 判据：`bash script/differential gemfile-env-missing`；`crystal spec spec/m7_gemfile_env_missing_spec.cr`
- 边界：差分夹具只跑 `list`/`check`/`platform`（`platform` 由 exit 0 转绿）；写类命令族见 C-cross-011。`spec/m7_gemfile_env_missing_spec.cr:122` 仍钉着 task-168 修复前的 `--gemfile` 两行文案，该例当前为红，属 spec 侧待更正，不影响本条的差分判据（双 profile PASS）。
- 生效：task-165（486c822）
- 取代：无

## C-cross-011 `BUNDLE_GEMFILE` 指向缺失路径时，写类命令保留 exit 1 的裸 `Errno::ENOENT`，未复刻参考的崩溃报告

- 状态：已声明差异
- 参考行为（4.0.24；2.7.2 同族，对应行 `lib/bundler/bundler.rb:524`）：`install`/`update`/`cache`/`package`/`pack`/`env`/`issue` 在 `Bundler.definition` 之前经 `bundler.rb:499-500` 的 `read_file` 读 Gemfile，`shared_helpers.rb:105-106` 的 `filesystem_access` 不转 ENOENT，于是 `friendly_errors.rb:50` 走 `request_issue_report_for`，输出 `bundler.rb:501:in 'File#initialize': No such file or directory @ rb_sysopen - <绝对路径>/Gemfile (Errno::ENOENT)` 加两段 backtrace，exit 1。
- 我方行为：未对齐，保持原状——这些命令被 `src/celerite/cli/commands.cr:434` 的 `RAW_GEMFILE_READ_COMMANDS` 排除在 `validate_gemfile_env!` 之外，仍以 exit 1 输出一行裸 ENOENT 消息，不产生崩溃报告与 backtrace。
- 判据：`bash script/differential gemfile-env-missing`
- 边界：该夹具只覆盖读类命令（C-cross-010），写类族当前无差分夹具，也无 spec 钉住现状；本条的不对齐结论来自逐命令 oracle 对照，见 `../compat-evidence/2026-11-23.md` 的「`BUNDLE_GEMFILE` 指向缺失路径时的错误形态（task-165）」节。`clean`（参考 exit 15）与 `exec`（两侧逐字同形）不在本条范围。
- 生效：task-165（486c822）
- 取代：无

## C-cross-012 `--gemfile` 指向缺失文件时报单行 `<展开路径> not found` 并 exit 10，折行交给统一的 word_wrap

- 状态：已取代
- 参考行为（4.0.24；2.7.2 同族）：`lib/bundler/definition.rb:38` 的消息是单行拼接；`friendly_errors.rb:31-36` 对 BundlerError 以 `wrap: true` 输出；`ui/shell.rb:139`/`:151` 只在 `wrap: true` 时折行，`:167-171` 的 `word_wrap` 按 `Thor::Terminal.terminal_width`（默认 80，`< 10` 回落 80）重折。
- 我方行为：`src/celerite/cli/commands.cr:1107-1110` 的 `--gemfile` 分支只抛单行消息（去掉了旧的字面 `\n`），`src/celerite/errors.cr:264-266` 的 `wrap? == true` 让它走统一折行，按 `THOR_COLUMNS` 决定行宽。
- 判据：`bash script/differential check-gemfile-missing`
- 边界：`spec/m7_gemfile_not_found_message_spec.cr` 当前 4 例 3 失败——它仍按修复前的「不折行/固定两行」写断言，更正由 task-171 承担；短路径、长路径、`THOR_COLUMNS=40` 三形态两侧逐字一致。`install --gemfile <缺失>` 不在此列：参考走 `bundler.rb:501` 的 ENOENT（见 C-cross-011）。
- 生效：task-168（1fc1b9d）
- 取代：C-cross-014

## C-cross-013 连续 `Installing` 行的行序在参考侧由并行安装线程决定，差分归一化把 `Fetching` 与 `Installing` 连续行一并排序

- 状态：已实现
- 参考行为（4.0.24）：`installer.rb:207` 按 `Bundler.settings[:jobs]` 建线程池，`installer/parallel_installer.rb:112-119` 的 `install_with_worker` 把每个 spec 交给 `worker.rb:94-104` 的 worker 队列，`source/rubygems.rb:216` 在各自线程里打印 `Installing <gem>`；两条同时完成的 gem 谁先打印不由解析顺序决定。
- 我方行为：`src/celerite/cli/commands_install.cr:576`/`:639` 逐 spec 串行打印 `Installing <gem>`，`:745-753` 的注释固定「一次一个 spec 的确定 Fetching/Installing 配对」；`script/differential:126` 的 awk 把连续 `^Fetching ` 与 `^Installing ` 行一起进缓冲排序（`:127-146` 的冲刷逻辑不变），覆盖这一不可判定面。
- 判据：`bash script/differential pristine-named binstubs-shebang`
- 边界：只有连续段内排序，被非 `Fetching`/`Installing` 行打断的两段各自独立排序；该差异属参考侧的线程非确定性，不是我方输出与参考语义不一致。
- 生效：task-170（881b68d）、task-173（374811a）
- 取代：C-M7-7-003

## C-cross-014 `GemfileNotFound` 消息按统一的 `word_wrap` 折行：短路径单行、超列宽折行，与参考三形态逐字一致

- 状态：已实现
- 参考行为（4.0.24；2.7.2 同族）：`definition.rb:38` 抛单行 `<路径> not found`，`friendly_errors.rb:35` 以 `wrap: true` 输出，`ui/shell.rb:167-171` 的 `word_wrap` 按 `Thor::Terminal.terminal_width`（默认 80，取值 `< 10` 回落 80）重折，故短路径单行、超列宽折成以 `not found` 结尾的两行。
- 我方行为：`src/celerite/errors.cr:259-267` 的 `GemfileNotFound` 带 status 10 与 `wrap? == true`；`src/celerite/cli.cr:46-55` 的 `friendly_error` 在 `wrap?` 为真时调 `Commands.word_wrap(message, terminal_width)`，`:57-63` 的 `terminal_width` 读 `THOR_COLUMNS`；`src/celerite/cli/commands.cr:1205-1214` 是同一折行算法的移植，`:1107-1110` 的 `--gemfile` 分支只抛单行消息。
- 判据：`bash script/differential check-gemfile-missing`；`crystal spec spec/m7_gemfile_not_found_message_spec.cr`
- 边界：三形态（短路径默认宽度单行、`THOR_COLUMNS=40` 两行、60 字符长路径默认宽度两行）两侧逐字一致，唯一字节差是行尾 CRLF 与 LF。`install --gemfile <缺失>` 不在本条：参考走 `bundler.rb:501` 的 ENOENT（C-cross-011）。
- 生效：task-168（1fc1b9d）、task-171（59c31f0）
- 取代：C-cross-012

## C-cross-015 `bundler/inline` 的 path 源用例在两侧同形（L180）

- 状态：已实现
- 参考行为（4.0.24）：`lib/bundler/inline.rb:36,64-66,91` 的 `gemfile` 只构造 definition，仅当 `definition.missing_specs?` 才 install；path 源 gem 已在本机，故 `require: true` 只触发 setup/require，不发网络请求、不建索引
- 我方行为：inline 面未原生实现，`exec ruby <script>` 走参考 Bundler 运行时（委托边界见 C-cross-008）；两侧差异由 `spec/m9_differential_inline_spec.cr` 钉住 stdout/exit code 同形
- 判据：`crystal spec spec/m9_differential_inline_spec.cr`
- 边界：仅 path 源、无网络、无 gem 安装的成功路径；`roadmap.md` L180 的 D2 声明已写明这是同形委托比较，不是原生 inline 实现
- 生效：task-444 建 spec，task-546 补 claim
- 取代：无

## C-cross-016 锁内 yanked 版本在 `install` 无 unlock 时 celerite 信任锁并安装（exit 0），参考 4.0.24 报 exit 7

- 状态：已声明差异
- 参考行为（4.0.24）：自造锁 `yankme (1.1.0)`、`/info/yankme` 剔除 1.1.0、`install` 不 unlock → stderr `Your bundle is locked to yankme (1.1.0) ... but that version can no longer be found in that source.`，exit 7，锁文件不变
- 我方行为：同输入 exit 0，锁保持 `yankme (1.1.0)`，实际安装 `yankme-1.1.0`；同目录第二次 `install` 只打印 `Bundle complete!`，0 次请求（fast path）。实现未改：锁内版本被信任，不再向源确认可用性
- 判据：`crystal spec spec/m7_yank_resolution_spec.cr`（`keeps a locked yanked version on install without unlocking` 钉住 celerite 侧）；参考侧复现实验与 stdout/stderr 原文见 `../roadmap-evidence/M7-cooldown-prerelease-yank.md`
- 边界：只覆盖锁内 yanked + 无 unlock + 自造紧凑索引；未跑 unlock/`update` 变体、2.7.2、真实 rubygems.org/CDN；参考 jsonl 未入库
- 生效：task-591（348c1e5）
- 取代：无
