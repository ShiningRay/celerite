# M9 L178 有界流式 tar 读取证据（task-397）

## 1. 结论

- task-397 为 tar 读取新增追加式 API `Celerite::Tar.each_entry_streaming`，普通文件条目的 data 以有界只读包装器 yield，不再整条目入内存；既有 `each_entry` 保留原语义（整读 + `IO::Memory`），`gem_package.cr` 未改。（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）
- `src/celerite/installer.cr` 的 `extract_payload` 改用 `Tar.each_entry_streaming` + `Tar.each_gzip_entry_streaming`，逐块 `IO.copy` 写目标文件；路径穿越检查原样搬入 `Installer.payload_destination`，消息与判定不变。
- 实跑内存对比（2 MiB 单条目）：旧 API `GC.stats.heap_size` 峰值增量 6,258,688 B、峰值工作集 17,002,496 B；新 API 增量 0、峰值工作集 12,836,864 B。64 MiB 单条目：旧增量 135,274,496 B、峰值工作集 147,365,888 B；新增量 0、峰值工作集 12,845,056 B——新 API 峰值与条目大小脱钩。
- `docs/roadmap.md:176-181` 六行**均未改动、均未勾选**；L178 只落「流式 tar/gzip 解包」第一切片。下载整包缓冲、`metadata.gz` 整读、InstallPlan 未接仍是边界。（已被 task-404 取代，见 `docs/roadmap-evidence/M9-l176-closure-audit.md`）

## 2. 基线与范围

- 基线：`HEAD=origin/main=53a78fafad81415916e380266ef9ac604264347d`（`53a78fa`）；`git fetch` 后 origin/main 未前进，未执行 rebase；施工前 `git status --porcelain --untracked-files=no` 为空（仅有历史 `.tmp-*` 未跟踪文件）。
- 提交：本文件与代码同一提交落地，message 为 `perf(tar): stream entry payloads instead of buffering each one (task-397)`；提交 SHA 见 `git log -1`（本文件写作时尚未提交，故不预填 SHA）。
- 范围（5 文件）：`src/celerite/tar.cr`、`src/celerite/installer.cr`、`spec/tar_streaming_spec.cr`（新增）、`docs/compat-evidence/2026-12-03.md`、本文件。未改 `docs/roadmap.md`、`docs/compat-claims/*`、`.github/*`、`assets/*`、`src/celerite/downloader.cr`、`src/celerite/gem_package.cr`、`src/celerite/static_gemspec.cr`、`src/celerite/install_plan.cr`、`script/*`。
- 工具链：`Crystal 1.22.1 [23828b0a40] (2026-10-23)`，Windows 本机；跑 `crystal` 需 PATH 前置 `C:\msys64\usr\bin`。

## 3. 代码改动（`src/celerite/tar.cr`）

- `:24-62` 新增私有 `BoundedReader < IO`：`getter remaining`；`read(slice)`（`:30-37`）在 `remaining <= 0` 时返回 0，否则按 `Math.min(slice.size, remaining)` 截断后读底层，只在读到正数时递减；`write`（`:39-41`）抛 `IO::Error("read-only stream")`；`drain`（`:45-61`）以 8 KiB 缓冲消费未读字节，底层返回 0 时抛 `Tar::Error("truncated tar entry (expected #{@remaining} unread bytes, got #{@remaining - remaining})")`。
- `:64-70` 私有 `enum EntryKind {Regular, Directory, Skip, LongName, Pax}`；`:72-83` 私有 `struct Header`（`name`/`full_name`/`size`/`typeflag`/`linkname`/`kind`）。
- `:85-92` `each_entry` 改为委托 `each_entry_common(io, materialize: true)`，对普通文件仍 `read_entry_bytes` + `IO::Memory`（`:132-135`），注释明确保持整读语义并指向流式 API。
- `:94-102` 新增 `def self.each_entry_streaming(io : IO, & : Entry, IO? ->) : Nil`，委托 `each_entry_common(materialize: false)`。
- `:104-148` 私有 `each_entry_common`：单一循环负责 header 解析（`:107`）、`L` 长名读入并 `chomp('\0')`（`:111-115`）、`x`/`g` 跳过（`:116-119`）、目录 yield `nil`（`:120-123`）、不支持类型跳过（`:124-128`）、普通文件两条路径（`:129-145`）。流式分支 `:136-144` 先构造 `BoundedReader.new(io, header.size)`，`begin yield ... ensure reader.drain; skip_padding(io, header.size) end`，块内异常也保持外层流对齐。
- `:150-171` `read_header` 从旧循环体抽出，行为不变（`read == 0` 返回 nil、`< 512` 抛 `truncated tar header`、name/size/typeflag/prefix/linkname 字段与空块判定一致）；`:173-192` `classify_entry` 与旧 `each_entry` 的 typeflag/目录/链接分支一一对应（`'L'`、`'x','g'`、`'5'`、`'0'/'\0'`、其余 Skip）；`:194-198` `read_entry_bytes` 用 `read_exact`（`:226-231`，截断抛 `Tar::Error("truncated tar entry (expected ... bytes, got ...)")`）。
- `:200-203` `parse_size` 未改（宽松 `to_i64?(base: 8) || 0_i64`），`:216-224` `read_full` 未改。
- `:233-244` `skip_bytes` 在底层提前 EOF 时由旧「静默 break」改为抛 `Tar::Error("truncated tar entry (expected ... bytes to skip, ... remaining)")`；这是本轮唯一刻意的行为收紧，`spec/gem_package_spec.cr` 8 例回归通过。
- `:251-258` `each_gzip_entry` 未改；`:260-268` 新增 `each_gzip_entry_streaming`，`Compress::Gzip::Reader.open` 内委托 `each_entry_streaming`。

## 4. 代码改动（`src/celerite/installer.cr`）

- `:437-448` 新增 `def self.payload_destination(destination : String, entry_name : String) : String`：`root = File.expand_path(destination)`、`destination_entry = File.expand_path(entry_name, destination)`，`unless destination_entry.starts_with?(root)` 抛 `Error.new("path traversal in gem payload: #{entry_name}")`；返回展开后的目标路径。逻辑与消息逐字符沿用改前 `:444-447` 的内联检查。
- `:450-472` `extract_payload`：`:453` 由 `Tar.each_entry` 改 `Tar.each_entry_streaming`；`:456` 由 `Tar.each_gzip_entry` 改 `Tar.each_gzip_entry_streaming`；`:457` 调 `Installer.payload_destination`；`:463-465` 由 `File.write(destination_entry, file_data.gets_to_end)` 改为 `File.open(destination_entry, "wb") { |target_io| IO.copy(file_data.not_nil!, target_io) }`（`IO.copy` 默认缓冲 32 KiB，`Crystal` `IO::DEFAULT_BUFFER_SIZE = 32768`）。目录 `Dir.mkdir_p`、父目录创建、`return` 后无 `data.tar.gz` 的 `Error` 均未改。
- 失败清理语义未改：`extract_payload` 仍由 `install_file` 的 `ensure rm_rf(work)` / `rescue clean_partial` 覆盖；本轮未动 `:200-320` 的安装流程。

## 5. spec 覆盖（`spec/tar_streaming_spec.cr`，新增，275 行）

- 辅助：`tar_header`（`:4-24`，手写 ustar 头与 checksum）、`tar_padding`/`write_tar_entry`/`write_tar_end`/`build_tar`/`build_simple_tar`（`:26-54`）、`read_all_entries_each`/`read_all_entries_streaming`（`:56-72`）。
- `each_entry_streaming`（`:75-207`，7 例）：2 MiB 单条目与 `each_entry` 字节一致（`:76`）；多条目一致（`:96`）；0 字节条目（`:112`）；块只读前 10 B 后仍正确进入下一 header（`:128`）；条目 size 超实际流长度抛 `Tar::Error`（`:154`）；`each_entry` 同样抛（`:169`）；块内抛异常后仍 drain 并对齐（`:180`）。
- `each_gzip_entry_streaming`（`:209-251`，1 例）：内存构造 `.gem` 风格 tar，`data.tar.gz` 内两个条目的名字与字节与 `each_gzip_entry` 完全一致（`:210`）。
- `Celerite::Installer`（`:253-274`，3 例）：嵌套路径被接受并展开（`:254`）；`../escape.rb` 抛 `Celerite::Error` 且消息精确等于 `path traversal in gem payload: ../escape.rb`（`:260`）；绝对路径 `/etc/passwd` 被拒（`:268`）。
- 合计 11 例，无 pending、无空断言；本机实跑 `11 examples, 0 failures, 0 errors, 0 pending`。

## 6. 内存证据（实跑，2026-12-03）

- 探针：`C:\t\t397_mem_probe.cr`（在仓库外，未入库），编译为 `C:\t\t397_mem_probe.exe`。同一探针按 `old`/`new` 两模式读同一 tar 文件：`old` 用 `Tar.each_entry` + `gets_to_end`；`new` 用 `Tar.each_entry_streaming` + 固定 64 KiB `Bytes` 读循环。探针自报 `GC.stats.heap_size`（`GC.collect` 后基线、块内峰值），并经 `psapi!GetProcessMemoryInfo` 自报 `PeakWorkingSetSize`。
- 2 MiB 单条目（`C:\t\t397-2097152.tar`）：

  | 模式 | heap 基线 | heap 峰值 | 增量 | 峰值工作集 |
  | --- | ---: | ---: | ---: | ---: |
  | old | 1,748,992 B | 8,007,680 B | 6,258,688 B（约 5.97 MiB） | 17,002,496 B（约 16.21 MiB） |
  | new | 1,748,992 B | 1,748,992 B | 0 B | 12,836,864 B（约 12.24 MiB） |

- 64 MiB 单条目（`C:\t\t397-67108864.tar`）：

  | 模式 | heap 基线 | heap 峰值 | 增量 | 峰值工作集 |
  | --- | ---: | ---: | ---: | ---: |
  | old | 1,748,992 B | 137,023,488 B | 135,274,496 B（约 129 MiB） | 147,365,888 B（约 140.5 MiB） |
  | new | 1,748,992 B | 1,748,992 B | 0 B | 12,845,056 B（约 12.25 MiB） |

- 读法：旧 API 的峰值随条目大小线性增长（`gets_to_end` 的 String 扩容使 64 MiB 条目约 2 倍占用）；新 API 峰值在两档均为约 12.2 MiB 工作集、heap 增量 0，与条目大小无关。未做多次重复取统计（各档单次运行），未在 CI/Linux 复测。

## 7. 门禁（实跑，2026-12-03）

- `crystal tool format --check src spec`：先报 `formatting '.\src\celerite\tar.cr' produced changes` 与 `formatting '.\spec\tar_streaming_spec.cr' produced changes`（EXIT 1），执行 `crystal tool format src spec` 后复跑 EXIT 0。
- `shards build`：EXIT 0；仅 2 条既有 deprecation（`src/celerite/cli/commands_install.cr:2159`、`:2222` 的 `File.executable?`）。
- `crystal spec spec/tar_streaming_spec.cr`：`11 examples, 0 failures, 0 errors, 0 pending`，`Finished in 71.22 milliseconds`（末次终态复跑；首次为 73.73 ms），EXIT 0。
- 回归 `crystal spec spec/downloader_spec.cr spec/gem_package_spec.cr spec/static_gemspec_spec.cr`：`40 examples, 0 failures, 0 errors, 0 pending`，`Finished in 715.13 milliseconds`（末次终态复跑；首次为 637.59 ms），EXIT 0。
- `ruby script/compat-claims-index --check`：`compat-claims: 304 claims, index up to date`，EXIT 0。
- `git diff --check`：EXIT 0（无输出）。

## 8. 边界与未验证

- 下载仍整包缓冲：`src/celerite/downloader.cr:215`（`file:` 源 `File.write(path, File.read(source))`）与 `:261`（HTTP `File.write(path, response.body)`），本轮未动。
- `src/celerite/gem_package.cr` 仍整读 `metadata.gz`（`read_metadata` 的 `limit` 默认 10 MiB），本轮未接流式。
- 未接 InstallPlan：`src/celerite/installer.cr:434` 仍走 `@bridge.read_gem_spec`；`docs/roadmap.md:178` 的逐文件权限/大小检查、临时目录、原子 rename、失败清理整体未完成。
- `L` 长名条目仍整读长名数据（`tar.cr:112`），名字长度有界，不属于本轮目标。
- 路径前缀检查沿用 `starts_with?`：`destination=/a/b` 时条目 `../b-evil/x` 展开为 `/a/b-evil/x` 仍以 `/a/b` 开头，可穿过；属改前既有缺陷，按「检查语义不变」未修，风险单列。
- 无 `spec/installer_*` 文件可回归；`Installer` 的端到端安装未在本轮实跑（需 Ruby bridge 与真实 `.gem`，`pkg/` 被 `.gitignore` 忽略），因此「`.gem` 解包结果与整读完全一致」的断言只到 tar/gzip 字节层与 `payload_destination` 守卫，未覆盖真实安装产物（目录树、权限、原子 rename）。
- 未跑全量 `crystal spec`；本轮绿只覆盖新增 11 例与指定 40 例回归。
- `docs/roadmap.md:176-181` 全部保持 `- [ ]`，`git diff --exit-code -- docs/roadmap.md` 为空（见 §7 与提交范围）。（已被 task-404 取代，见 `docs/roadmap-evidence/M9-l176-closure-audit.md`）

## 2026-12-03（task-402：POSIX payload 权限对齐）

- 执行人：工部尚书 gongbu-shangshu-41（首辅分派 task-402）。基线 `2077e88a6c59eb24bb014be5a1f15309bad9fef7`，任务提交见 `git log -1`。
- 修前：`Tar::Entry` 无 mode，`read_header` 不读 offset 100；`extract_payload` 用 `File.open(..., "wb")`，POSIX 产物权限恒为默认 `0o644 & ~umask`，tar 中 0755/0444 丢失。
- 代码：
  - `src/celerite/tar.cr:12-22` `Entry` 增 `getter mode : Int32`；`:76-87` 私有 `Header` 增 `mode`；`:155-177` `read_header` 在空块判定后 `mode = parse_mode(header[100, 8])`（`:172`）；目录/整读/流式三个 yield（`:127`、`:139`、`:144`）均传 `header.mode`。`parse_mode`（`:215-236`）只接受 `0-7` 与 NUL/空格，数字结束后再出现数字或他字节、以及零数字，均抛 `Tar::Error("invalid tar mode field: ...")`；`parse_size`（`:206-209`）保持宽松行为不变，未复用。
  - `src/celerite/installer.cr:470-480` 新增 `payload_permissions`：POSIX 用 `LibC.umask(0)`/`LibC.umask(mask)` 取进程 umask（Crystal 1.22.1 无 `File.umask`），返回 `(tar_mode & 0o7777) & ~mask`；`:519-554` `extract_payload` POSIX 分支 `File.open(..., perm: perm)` 后 `File.chmod(destination_entry, perm)`（`:539-546`）。写后 chmod 是必需的：`perm:` 只在创建时生效，已有目标会保留旧 mode；RubyGems `package.rb:457-465` 也是写后 chmod。Windows 分支（`:531-538`）保持 `File.open("wb")` + `IO.copy`，不 chmod。路径守卫、`IO.copy`、错误消息未改。
- 测试：`spec/tar_streaming_spec.cr` 的 `tar_header`/`write_tar_entry` 增 `mode` 参数（默认 0o644，既有 11 例不动），新增 2 例（两 API 读 0755/0644/0444；`00009abc` 抛 `Tar::Error`），共 13 例；新增 `spec/m9_payload_permissions_spec.cr` 端到端断言 `File.info(path).permissions.value == (mode & 0o7777) & ~umask & 0o777`，Windows 下 `pending!` 并写明只读位映射理由。`spec/gem_package_spec.cr:37`、`spec/static_gemspec_spec.cr:104`、`spec/m9_metadata_yaml_bridge_spec.cr:133` 的 tar 头补 `"0000644"`，既有断言未改。
- 门禁（Windows 本机，PATH 前置 `C:\msys64\usr\bin`）：format EXIT 0；`shards build` EXIT 0（仅 2 条既有 `File.executable?` warning）；`tar_streaming_spec` 13/0/0/0；`m9_payload_permissions_spec` 1 例 1 pending（Windows 理由）；指定回归 67/0/0/0；`compat-claims: 304 claims, index up to date`；`git diff --check` EXIT 0。
- POSIX 实测：Windows 本机额外用 `crystallang/crystal:1.22.1` Linux 容器（Ruby 4.0.7 卷，容器 umask 0022）跑同一 spec，`1 examples, 0 failures, 0 errors, 0 pending`；三文件实际为 0755、0644、0444。仅只读挂载仓库，无仓库写入。命令与完整输出见 `docs/compat-evidence/2026-12-03.md` 的 task-402 节。
- 边界：§8 第 3 条中的「逐文件权限」POSIX 切片本轮完成；大小检查、临时目录、原子 rename、失败清理仍未完成，Windows 权限差异仍按只读位映射（不模拟 POSIX）。未在原生 POSIX 主机/CI 复跑，未测 macOS，未独立断言「目标已存在且 mode 变化」的二次安装，未测 setuid/setgid/sticky 实际落盘。额外在默认环境试跑全量 `crystal spec` 得 `1612 examples, 120 failures, 8 errors, 4 pending`，失败集中于 config/M7/M8 的 Windows 临时目录访问与 bridge 环境，未见 tar/payload 用例失败；未做改前基线对照，不据此宣称与本改动无关。
- 声明：`docs/roadmap.md:176-181` 一行未勾，`git diff --exit-code -- docs/roadmap.md` 为空；未改 `docs/roadmap.md`、`docs/compat-claims/*`、`.github/*`、`assets/*`、`src/celerite/gem_package.cr`、`src/celerite/static_gemspec.cr`、`src/celerite/install_plan.cr`。（已被 task-404 取代，见 `docs/roadmap-evidence/M9-l176-closure-audit.md`）
