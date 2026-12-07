# M3 exec / runtime setup / ruby -rbundler/setup

<!-- 源：docs/roadmap.md（治理前 218 行，2026-11-22）。以下为该处追加流水的逐字迁出，仅按追加边界重新分行，未修改任何文字。 -->

<!-- 原 roadmap.md 行 81 -->

**2026-11-20（task-48 补记）：`exec` 的 `RUBYOPT`/`RUBYLIB` 注入已与参考对齐（单 `-r`、正斜杠去重），显式缺失 Gemfile 改由子进程 `-rbundler/setup` 抛 `Bundler::GemfileNotFound`（exit 1）；差分 `exec-env-injected`/`exec-no-gemfile` 双 profile 通过，旧二进制两例均失败。**

## task-533 L81/L82 勾选裁定

- 分诊来源：hanlin-t529（HEAD `16777fe`），本任务在 `2cd3517` 复核后执行。
- 判据口径：`docs/roadmap.md:5` 规定 `[x]` 只表示「已有实现或场景证据」，不表示里程碑完整验收；`:84` 的 M3 验收结论保持「未完整通过」。

### L81 括注（docs/roadmap.md:81，去引导语与粗体）

差分 = `bundler/inline`（`spec/m9_differential_inline_spec.cr` 2 例）、嵌套 exec（`spec/m9_differential_nested_exec_spec.cr` 2 例）、exec 解析与 Ruby shebang（`spec/m9_differential_exec_resolution_spec.cr` 4 例：A 无 wrapper→127、B 非 Ruby `.bat`、C shebang C1–C3、C4 无 wrapper shebang→127）、`disable_exec_load`（`spec/m9_differential_disable_exec_load_spec.cr` 2 例）、退出码 8 行矩阵（`spec/m9_differential_exit_code_spec.cr`：0/1/2/7/17、`--raise`→1、`exit!`→3、self-SIGTERM→3，逐行比 stdout/stderr）、POSIX 信号 INT/TERM/HUP/QUIT（`spec/m9_posix_exec_mode_spec.cr` F–I，容器内 9/0/0）；`Kernel.load` 适配的 `m9_differential_*` 覆盖只在 Windows 路径（Windows 上 shebang 不参与执行，两侧都经 `.bat` wrapper 判定后 `Kernel.load` 脚本）；POSIX 侧 `directly_loadable?`（`src/celerite/cli/commands_install.cr:2768-2769`）仅按 shebang 判定，POSIX load 路径已有两侧实测（见 `docs/roadmap-evidence/M9-l180-exec-exit-codes.md` 的 A/E 用例），只是不在 `m9_differential_*` 套件里；Windows 无法捕获 INT（`crystal/system/win32/signal.cr:6` 抛 `NotImplementedError`），参考的 `Quitting...`+exit 1 属已声明差异；POSIX 信号我方是转发子进程后再收割，wait status 为 WIFEXITED + 128+n（130/143/129/131），参考为 WIFSIGNALED + termsig，shell `$?` 两侧一致；独立 runtime 已由 L179 承担（默认 `CELERITE_RUNTIME=auto` 走 adapter、`reference` 为逃生门），L81 不重复断言；未覆盖：POSIX 进程组/前台 Ctrl-C、macOS/BSD、POSIX 上的 Ruby 4.0.6、`BUNDLE_DISABLE_EXEC_LOAD` 下的 TERM/HUP/QUIT、POSIX `Process.argv0` 仍为 `-e`。L81 勾选≠M3 验收通过，`:84` 的验收结论仍为「未完整通过」。

### L82 括注（docs/roadmap.md:82，去引导语与粗体）

计数口径 `crystal spec <file> --dry-run` @ Windows x64-mingw-ucrt / Crystal 1.22.1：磁盘错误（映射类）`spec/m7_filesystem_error_mapping_spec.cr` 本机 10 例（声明 12 例，EPROTO/EOPNOTSUPP 两条在 `{% unless flag?(:win32) %}` 内）+ 只读锁文件 `spec/m7_filesystem_errors_spec.cr` 5 例；校验失败 `spec/m9_local_checksum_spec.cr` 3 例（锁 CHECKSUMS 不符 → `ChecksumMismatchError` 37）+ `spec/downloader_spec.cr` 校验和不符 2 例（`:65`、`:168`）；无网络 `spec/m7_network_down_spec.cr` 1 例；重复安装 `spec/m7_install_extension_idempotency_spec.cr` 4 例 + `spec/m7_install_failure_spec.cr` 5 例；多进程竞争 `spec/process_lock_spec.cr` 8 例（其中 `:211` 三 OS 进程握手）+ `spec/process_race_spec.cr` 1 例（非阻塞锁在另一 OS 进程失败）；校验和复用/流式摘要是计算契约（`spec/m9_install_checksum_reuse_spec.cr` 3 例、`spec/m9_install_stream_checksum_spec.cr` 4 例），不计入「校验失败」。中断清理（Windows 无 INT 捕获、无 oracle）与 ENOSPC/EROFS/只读锁文件/只读安装根（`attrib +R` 对目录不阻止其内建文件，实测 `WRITE_IN_RODIR=OK`，无法注入）无本机夹具，属已声明差异，见 `docs/compat-claims/M7-5-sources-platforms.md` C-M7-5-035（task-533 追补只读安装根一行）。L82 勾选≠M3 验收通过，`:84` 的验收结论仍为「未完整通过」。

### spec 实测数字表

| 文件 | dry-run 例数 | 备注 |
| --- | --- | --- |
| `spec/m9_differential_inline_spec.cr` | 2 | bundler/inline |
| `spec/m9_differential_nested_exec_spec.cr` | 2 | 嵌套 exec |
| `spec/m9_differential_exec_resolution_spec.cr` | 4 | A–C4 |
| `spec/m9_differential_disable_exec_load_spec.cr` | 2 | 关/开 |
| `spec/m9_differential_exit_code_spec.cr` | 2 | 8 行矩阵 + traceback |
| `spec/m9_posix_exec_mode_spec.cr` | Windows 1（pending） | POSIX 宿主 9 例、0 pending（1 pending 仅属 Windows 分支） |
| `spec/m7_filesystem_errors_spec.cr` | 5 | 只读位分支非 Windows pending |
| `spec/m7_filesystem_error_mapping_spec.cr` | 10（源码声明 12） | EPROTO/EOPNOTSUPP 仅非 Windows |
| `spec/m9_local_checksum_spec.cr` | 3 | 锁 CHECKSUMS 不符 → `ChecksumMismatchError` 37 |
| `spec/downloader_spec.cr` | 2 | 校验和不符（`:65`、`:168`） |
| `spec/m7_install_failure_spec.cr` | 5 | |
| `spec/m9_install_checksum_reuse_spec.cr` | 3 | 计算契约 |
| `spec/m9_install_stream_checksum_spec.cr` | 4 | 计算契约 |
| `spec/m7_network_down_spec.cr` | 1 | |
| `spec/m7_install_extension_idempotency_spec.cr` | 4 | |
| `spec/process_lock_spec.cr` | 8 | 多进程握手仅 `:211` |
| `spec/process_race_spec.cr` | 1 | 另一 OS 进程非阻塞锁 |

### 缺口清单

- ENOSPC/EROFS/只读锁文件/只读安装根：无本机夹具，无法在 Windows 上可靠注入（C-M7-5-035）。
- 中断清理：Windows 无 INT 捕获，参考侧无运行 oracle（C-M7-5-035）。
- POSIX 进程组/前台 Ctrl-C、macOS/BSD、POSIX 上的 Ruby 4.0.6、TERM/HUP/QUIT 下的 `disable_exec_load`、argv0=`-e`：未覆盖（L180 证据文档 task-508 段 D1–D9）。

### 门禁输出

- `ruby script/compat-claims-index` → `compat-claims: 304 claims, index written (13 files)`；`--check` → `compat-claims: 304 claims, index up to date`（未新增 claim，计数保持 304）。
- `crystal tool format --check src spec` → exit 0（无输出）。
- `git diff --check` → 空（修正本文件 EOF 空行后）。
- 提交后 `git status --porcelain --untracked-files=no` → 空。

> 修订记录：task-541 依 dalisi-t536 核验修订上述 4 处（不改变 task-533 的勾选结论）。
