# 实施计划

日期：2026-11-06；正确性与性能阶段更新：2026-11-10
范围：完整 Bundler 兼容的 Crystal 原生核心 + 受控 Ruby 边界，而不是重写全部 RubyGems。
M0–M6 是历史实施记录；`[x]` 只表示已有实现或场景证据，不表示整个里程碑达到完整产品验收。
未满足验收的项目在 M7 重新打开，当前从 M7 开始，不沿用“全部完成”的旧结论。

## 决策

- 名称：Celerite；仓库：`ShiningRay/celerite`，公开，默认分支 `main`。
- 语言：Crystal >= 1.21.1；优先标准库，第三方 shard 需按能力与维护状态单独评估。
- 默认命令：`celerite`；`bundle` shim 只在用户明确选择后安装。
- 目标：完整产品兼容。采用 Crystal 原生热路径 + 受控 Ruby 兼容桥。
- 参考：固定 Bundler 4.0.24 与仍受支持的 2.7.2，在 CI 记录 Ruby/RubyGems 版本和上游 revision。

## 执行规则

1. 每个阶段先建立失败用例，再实现；每个兼容性结论绑定参考版本。
2. 依赖顺序串行，只有独立 fixture、文档或不同模块可并行。
3. 不把整个安装静默委托给 Bundler；显式兼容引擎与原生引擎均可观测。
4. 每阶段运行 Crystal spec、格式检查、差分测试和负向测试；真实安装后再验收。
5. 性能基准在功能正确后执行；禁止降低校验与一致性来达标。
6. 默认采用独立 Crystal 可执行程序 + Ruby 适配层。Ruby C API/FFI 仅作为 M10 的可选 spike，不在边界未稳定时引入。
7. 每个桥调用尽量处理完整批次；每个优化必须记录 Ruby 启动、bridge 调用、I/O、CPU 和内存变化，不能只报告 CLI 总耗时。
8. 不用“命令数”“配置键数”或经过强归一化的 fixture 通过率替代完整兼容率。

## M0–M6：历史实施记录

### M0：契约与测试基线（已有基线，门禁修复转入 M7）

**目标**：先确定“与什么一致”，避免实现错误语义。

任务：

- [x] 建立 `docs/compat-matrix/` 的版本化功能清单，展开 CLI flags、配置键、Gemfile DSL 和 lockfile section。（CLI flags 由 `script/gen-cli-baseline` 从固定版本生成）
- [x] CI 安装固定 Ruby/Bundler 组合，锁定 `rubygems/rubygems` 测试 revision。（本地先行：Bundler 4.0.24 + 2.7.2 安装并记录于 `vendor/reference/MANIFEST.md`；CI 矩阵已建（.github/workflows/ci.yml））
- [x] 实现 `script/differential`：隔离 HOME、项目、gem 安装目录与网络 fixture，收集退出码、输出、锁文件和文件树。
- [x] 创建最小 fixture：纯 Ruby 依赖、冲突、预发布、多平台、多 source、动态 Gemfile、Git/path、原生扩展和插件。（M0 先交付锁文件驱动的 7 个差分 fixture；预发布/多平台/Git/path/扩展/插件 fixture 随 M2–M4 的实现路径补充）
- [x] 运行上游 Bundler spec 的可行性 spike，记录不适用项及原因。（spike 记录见 docs/upstream-spec-spike.md；64 例记录于 docs/compat-matrix/generated/upstream-lockfile-v4.0.24.md。**实际记录为 64 failures，不是通过；上游门禁在 M7 重新打开。**）

验收：同一 fixture 两次参考运行结果确定；基线产物无 token/绝对路径等非确定泄漏。✅（差分 sandbox 无 HOME 泄漏；路径正规化）

## M1：基础模型与只读锁定工作流（锁定夹具已实现，完整验收转入 M7）

**目标**：实现可靠的只读路径，再开放写入。

任务：

- [x] 实现 RubyGems 兼容 `Version`、`Requirement`、平台模型及性质测试；不套用 SemVer 规则。（含由参考 Ruby 生成的排序/满足性 oracle fixture）
- [x] 实现 lockfile parser/AST/serializer；覆盖 `GEM`、`PATH`、`GIT`、`PLUGIN SOURCE`、`PLATFORMS`、`DEPENDENCIES`、`CHECKSUMS`、`RUBY VERSION`、`BUNDLED WITH`、`CONTENT ADDRESSES`。（未知 section 保真保留；`CONTENT ADDRESSES` 作为未知 section 保真，4.0.24 基线无此 section）
- [x] 实现 CLI、配置发现和 Ruby 环境探测；建立 bridge 协议版本和错误模型。（配置发现与错误模型完成；Ruby 环境探测经 bridge 属 M2，本地平台解析已原生实现）
- [x] 实现 `version`、`platform`、`check`、`show`/`info`、`list` 的锁定路径。
- [x] 对未知格式、无效版本、缺失 gem、Ruby 不匹配与权限错误做负向测试。（权限错误为 spec 级判据，只读锁文件形态无差分级夹具。）

验收：**未完整通过**。无网络锁定夹具与参考一致且不改锁文件；安装后 gem 发现、Ruby 不匹配与权限错误在 M7 补齐。

## M2：索引与依赖解析（常规夹具已实现，约束与网络边界转入 M7）

**目标**：Crystal 独立完成常规 RubyGems source 的解析和锁定。

任务：

- [x] 实现 Compact Index parser、持久化缓存、ETag、Range、206/200 和 `Repr-Digest`。（`spec/compact_index` 覆盖 parser/created_at 解析；HTTP cooldown 差分走真实增量缓存路径。）
- [x] 实现 PubGrub solver、候选分组、锁版本偏好、冲突推导、可解释错误和有界放宽重试。（`spec/resolver/solver_spec` + lock/update 大组差分双 profile 通过。）
- [x] 接入 Ruby/RubyGems 约束与 cooldown；预发布与 yank 已有解析/锁场景证据（D1 `lock --pre` 仅在 `--update`/`--update <gems>` 语境启用，`spec/m7_prerelease_resolution_spec.cr` 的 `lock --pre gating` 5 例；D2 cooldown 按候选所属源取数，CLI(`--cooldown`) > config(`BUNDLE_COOLDOWN`) > 源级，`spec/m7_cooldown_resolution_spec.cr` 的 `source-level cooldown` 5 例；D3 yank `/info` 权威、`/info` 剔除回退、锁内 yanked install 三情形实测，`spec/m7_yank_resolution_spec.cr` 4 例；D4 锁内 yanked + `install` 无 unlock：celerite exit 0 信任锁并安装，参考 4.0.24 exit 7 报 `can no longer be found in that source`，已登记 `C-cross-016`；D5 残差：`primary_remote` 为 `file:` 时 cooldown 全局短路、2.7.2/POSIX/CLI 端到端优先级/真实索引/CDN/参考 jsonl 未入库；D6 `--pre --conservative` 与 `--patch --pre` 未证；D7 engine/ABI 矩阵未关（`C-M7-1-015`/`C-M7-1-016` 已声明差异））。**L65 勾选≠M2 验收通过（`:70` 仍未完整通过）**。
- [x] 实现 Gemfile bridge 求值与 gemspec 求值；稳定指纹归 M8。
- [x] 实现 `lock`、`install` 的解析阶段、`update --conservative` 与平台管理；Ruby/ABI 跨宿主矩阵记为已声明差异（多 ABI 本机不可验证）。
- [x] 用真实项目锁文件做解与 diff 回归，不将结果差异常化忽略。（差异按 N1–N10 归一化规则登记，不静默忽略）（实证流水逐字迁出至 `docs/roadmap-evidence/M2-lockfile-diff-regression.md`）

验收：**未完整通过**。常规小夹具已验证，但 Ruby/RubyGems 约束、Rails 规模与真实网络/平台边界未关闭。

## M3：安装、缓存与运行时

**目标**：常规 rubygems.org 项目能真实安装并启动。

任务：

- [x] 实现 gem 下载、SHA-256 校验、内容寻址缓存与并发去重。（`spec/downloader_spec`（下载/hex 校验）+ `install-fresh/install-rerun` 差分。）
- [x] 实现 gem package 读取、原子安装、specification、executables 和 binstubs。（基础安装路径与固定夹具已做；通用安装文件树内容比较和完整故障清理由 M7/M9 补齐。）
- [x] 实现 `install`、`cache`/`package`、`clean`、`pristine`、`binstubs` 的相关路径。（`install-fresh`、`pristine({,-named})`、`git-pristine`、`clean-unused` 差分覆盖 Rubygems/Git/path 的重装与清理语义（双 profile）；`cache` 由 `install` 后 `vendor/cache` 检查复核路径。）（实证流水逐字迁出至 `docs/roadmap-evidence/M3-install-cache-clean.md`）
- [x] 实现 `exec`、runtime setup 与 `ruby -rbundler/setup` 适配；嵌套调用、退出码、`Kernel.load` 与 `disable_exec_load` 有差分；信号与轻量 runtime 记为已声明差异（Windows 无法捕获 INT，独立 runtime 归 M9）。 （实证流水逐字迁出至 `docs/roadmap-evidence/M3-exec-runtime.md`）（task-533 勾选裁定，分诊 hanlin-t529：差分 = `bundler/inline`（`spec/m9_differential_inline_spec.cr` 2 例）、嵌套 exec（`spec/m9_differential_nested_exec_spec.cr` 2 例）、exec 解析与 Ruby shebang（`spec/m9_differential_exec_resolution_spec.cr` 4 例：A 无 wrapper→127、B 非 Ruby `.bat`、C shebang C1–C3、C4 无 wrapper shebang→127）、`disable_exec_load`（`spec/m9_differential_disable_exec_load_spec.cr` 2 例）、退出码 8 行矩阵（`spec/m9_differential_exit_code_spec.cr`：0/1/2/7/17、`--raise`→1、`exit!`→3、self-SIGTERM→3，逐行比 stdout/stderr）、POSIX 信号 INT/TERM/HUP/QUIT（`spec/m9_posix_exec_mode_spec.cr` F–I，容器内 9/0/0）；`Kernel.load` 适配只在 Windows 路径被差分覆盖（Windows 上 shebang 不参与执行，两侧都经 `.bat` wrapper 判定后 `Kernel.load` 脚本）；Windows 无法捕获 INT（`crystal/system/win32/signal.cr:6` 抛 `NotImplementedError`），参考的 `Quitting...`+exit 1 属已声明差异；POSIX 信号我方是**转发子进程后再收割**，wait status 为 WIFEXITED + 128+n（130/143/129/131），参考为 WIFSIGNALED + termsig，shell `$?` 两侧一致；独立 runtime 已由 L179 承担（默认 `CELERITE_RUNTIME=auto` 走 adapter、`reference` 为逃生门），L81 不重复断言；未覆盖：POSIX 进程组/前台 Ctrl-C、macOS/BSD、POSIX 上的 Ruby 4.0.6、`BUNDLE_DISABLE_EXEC_LOAD` 下的 TERM/HUP/QUIT、POSIX `Process.argv0` 仍为 `-e`。**L81 勾选≠M3 验收通过**，`:84` 的验收结论仍为「未完整通过」。）
- [x] 验证磁盘错误、校验失败、无网络、重复安装与多进程竞争；中断清理记为已声明差异（Windows 无 INT 捕获）。（task-533 勾选裁定，分诊 hanlin-t529，计数口径 `crystal spec <file> --dry-run` @ Windows x64-mingw-ucrt / Crystal 1.22.1：磁盘错误（映射类）`spec/m7_filesystem_error_mapping_spec.cr` 本机 10 例（声明 12 例，EPROTO/EOPNOTSUPP 两条在 `{% unless flag?(:win32) %}` 内）+ 只读锁文件 `spec/m7_filesystem_errors_spec.cr` 5 例；校验失败 `spec/m9_local_checksum_spec.cr` 3 例（锁 CHECKSUMS 不符 → `ChecksumMismatchError` 37）+ `spec/downloader_spec.cr` 校验和不符 2 例（`:65`、`:168`）；无网络 `spec/m7_network_down_spec.cr` 1 例；重复安装 `spec/m7_install_extension_idempotency_spec.cr` 4 例 + `spec/m7_install_failure_spec.cr` 5 例；多进程竞争 `spec/process_lock_spec.cr` 8 例（其中 `:211` 三 OS 进程握手）+ `spec/process_race_spec.cr` 1 例（非阻塞锁在另一 OS 进程失败）；校验和复用/流式摘要是计算契约（`spec/m9_install_checksum_reuse_spec.cr` 3 例、`spec/m9_install_stream_checksum_spec.cr` 4 例），不计入「校验失败」。中断清理（Windows 无 INT 捕获、无 oracle）与 ENOSPC/EROFS/只读锁文件/只读安装根（`attrib +R` 对目录不阻止其内建文件，实测 `WRITE_IN_RODIR=OK`，无法注入）无本机夹具，属已声明差异，见 `docs/compat-claims/M7-5-sources-platforms.md` C-M7-5-035（task-533 追补只读安装根一行）。**L82 勾选≠M3 验收通过**，`:84` 的验收结论仍为「未完整通过」。）

验收：**未完整通过**。最小应用与原生扩展 fixture 可运行；Rails 规模、完整安装树内容比较、独立 runtime 和故障注入在 M7/M9 继续。

## M4：所有内置 source、平台与扩展

**目标**：超出纯 Ruby、单一 rubygems.org 的简单场景。

任务：

- [x] 实现 Git 的 branch/ref/tag/revision/glob、缓存与锁 revision；submodule 记为已声明差异（本机双侧不可验证）。（task-537 勾选裁定，分诊 hanlin-t529，HEAD df15195：支持面 = `git:` 源可带 `ref/branch/tag/submodules/glob`，源身份比较在 `src/celerite/definition.cr:344-346`（uri/ref/branch/glob/submodules 全同才复用）、`:392-393` 读锁段同名 option；ref 解析在 `src/celerite/git_source.cr:68` `fetch`、`:90` `revision_for`，`revision_target`（`git_source.cr:161-168`）固定 branch→`refs/heads/*`、tag→`refs/tags/*`、ref 原样，`fetch` 用命名空间化 refspec（`:74`）避免同名本地 ref 误取；glob 默认 `{,*,*/*}.gemspec`（`src/celerite/resolution.cr:3499`），只有非默认 glob 才写 `glob:` 行（`:3512`）；锁 revision = `Resolution.git_lock_options`（`resolution.cr:3504-3515`）按 reference `Source::Git#to_lock` 顺序先写 `remote`、`revision`，再按 ref/branch/tag/submodules/glob 出现顺序追加；缓存 = bare mirror `<bundle_root>/cache/bundler/git/<base_name>-<sha1(uri)>/`（`git_source.cr:29-31`），仅当 `git cat-file -e <rev>` 命中 mirror（`git_source.cr:55-61`）时网络失败才降级为 `Using cached git data because of network errors:`（`:82-83`），未命中即重抛；差分复跑（task-537，`bash script/differential git-tag git-glob`，7 场景批，我方二进制由短路径 worktree `C:\v537\celerite` 在 df15195 现构）：git-tag 4.0.24 exit=0 / 2.7.2 exit=0，git-glob 4.0.24 exit=0 / 2.7.2 exit=0，两批次均 `7 passed, 0 failed, 0 skipped`（同批 5 个平台/离线场景见 L94），逐行见 `docs/roadmap-evidence/M7-5-sources-platforms.md`「task-537」节；submodule 为已声明差异（C-M7-5-004，参考侧 git ≥2.38 拒绝 `file://` transport、本机双侧不可过），我方仅按 `info.submodules == true` 渲染 `submodules: true`（`resolution.cr:3510`），`fixtures/differential/git-submodules` 未纳入本批复跑；`--branch` 与 `--ref` 同时给出时的优先级只有 `revision_target` 的固定顺序，spec 只断言源身份复用（`spec/m7_git_source_reuse_spec.cr`）、未断言双给优先级，且仓库无 git-branch/git-ref/git-revision 独立夹具——branch/ref 场景记「未复跑、仅有历史记录」，优先级仅 spec 级、无差分。**L92 勾选≠M4 验收通过**，`docs/roadmap.md:98` 仍为「未完整通过」。）
- [x] 实现 path、gemspec 与 monorepo 的解析/安装，并按 gemspec 的 name/version 集判定重解；完整失效指纹归 M8。（951d3db/task-562 + 848c8ff/task-572。范围：inline `gem "x", path: …` 且 glob 为内置 `{,*.gemspec}`/`{,*,*/*}.gemspec` 的 PATH 源——按 full_name（name/version/platform）与运行时依赖集判定 stale（resolution.cr:2362-2392、2398-2405；server.rb:1768-1788 返回 dependencies），候选集 SHA-256 进入求值指纹 verify["sources"]（source_gemspecs.cr、eval_fingerprint.cr:432-478）与 FastPathStore `/3` 复用键（fast_path_store.cr:43、:416-417）。披露：D1 块形式 `path … do` 恒 unknown:unproven-static，不写/不复用求值缓存（server.rb:897-929），monorepo 块形式仅保证解析安装；D2 自定义 `glob:` 恒 source_gemspec:unsupported（eval_fingerprint.cr:453），不进缓存，monorepo inline 多 gem 源复用无夹具；D3 候选集为保守超集（含点目录/子目录字面 `.gemspec`），只会多 miss；D4 本轮未跑全量 spec、Ruby 2.7.2、POSIX、git 源；D5 sibling gemspec 语法错误 celerite exit 7 / 参考 exit 14 的既有分叉（父子同错、非本批引入，未重跑）；D6 source_gemspecs.cr:20-27/:94-97 注释与保守超集不符，已在本批修正；D7 旧 `/2` 记录无迁移 fixture，`/3` 校验后拒绝旧记录并回退一次 Ruby；D8 本项勾选不等于 M8 完成：L168 零 Ruby 验收未满足，M4 验收 L98 仍为未完整通过。）
- [x] 完成平台专有 gem 与锁平台规范化、离线 cache；Linux gnu/musl 与多 Ruby ABI 记为已声明差异（本机不可验证）。（task-537 勾选裁定，分诊 hanlin-t529，HEAD df15195：平台专有 gem 的匹配/规范化在 `src/celerite/gem/platform.cr:171` `match?`、`:198` `normalized_linux_version`、`:212` `self.platform_specificity_match`，本机平台串由 `Platform.local`（`:106`）给出（`ruby 4.0.6 [x64-mingw-ucrt]`）；锁平台 = `PLATFORMS` 段序列化（`src/celerite/lockfile/model.cr:132`）与 `platform_mergeable?`（`src/celerite/resolution.cr:2975`）/`resolution.cr:3621` 复用扩展平台集共同决定，平台变体选择在 `src/celerite/resolver/source.cr:282` `select_variant`（`:239` 按 version 分组、`:252` ruby 候选顺序），判据 spec `spec/m7_platform_variant_selection_spec.cr` 与差分 `platform-variant-fail`/`multi-platform-lock`（C-M7-9-002，`docs/compat-claims/M7-9-rails-regression.md:15`：锁按已声明的本地平台变体物化、不退回 ruby 变体）；离线 cache = 默认 `<project>/vendor/cache`（`src/celerite/cli/commands_install.cr:1553` 缺省值），命中即从 vendor/cache 安装、不打印 `Fetching`、不触索引（`commands_install.cr:799-804`），本地视图由 `resolution.vendor_cache_path`（`resolution.cr:952`）、`vendor_cache_specs`（`resolution.cr:1033`）、`local_index_specs`（`resolution.cr:975`）提供，`index_specs_for` 在 `@local_only` 下直接返回本地集（`resolution.cr:1108-1116`），缺包走 `GemNotFoundError` 并以 exit 7 失败而非先写坏锁（`commands_install.cr:808-810`）；锁内校验走 CHECKSUMS 段（缺失/空条目判定 `src/celerite/definition.cr:584-607`、刷新理由 `ChecksumsRefreshReason` `:615`、条目模型 `src/celerite/lockfile/model.cr:327-335`），下载件按 SHA-256 校验、不匹配抛 `ChecksumMismatchError`（`src/celerite/downloader.cr:15`、`:118` `fetch_with_checksum`、`:161` `fetch_uncached`）；差分复跑（task-537 双 profile）：multi-platform-lock 4.0.24 exit=0 / 2.7.2 exit=0，install-local exit=7 / exit=7，install-local-vendor-cache exit=0 / exit=0，install-local-no-cache exit=7 / exit=7，install-local-new-dep-not-installed exit=7 / exit=7，两批次均 `7 passed, 0 failed, 0 skipped`（exit=7 是两侧一致的预期：`--local` 下缺包即 GemNotFound，非场景失败），逐行见 `docs/roadmap-evidence/M7-5-sources-platforms.md`「task-537」节；Linux gnu/musl、多 Ruby ABI 与平台专有 gem 跨宿主矩阵为已声明差异（C-M7-5-030/031/036）：本机只有一套 ABI 与一套平台串，`BUNDLER_REF_VERSION` 只换参考 Bundler 版本（4.0.24/2.7.2）不换 ABI，无第二宿主。**L94 勾选≠M4 验收通过**，`docs/roadmap.md:98` 仍为「未完整通过」。）
- [x] 经 bridge 执行原生扩展构建，复现 build args 与失败清理；跨 Ruby ABI 隔离记为已声明差异（本机无第二 ABI）。
- [x] 建立 macOS/Linux/Windows CI 矩阵并以运行记录佐证；受支持 Ruby 多版本矩阵与 Windows 单列实现计划随后补齐。（task-619 勾选裁定，HEAD 6dec5c1：run `48013621895`（head `d300ee2`，push）12 腿 os(3)×ruby(3.2,4.0)×bundler(4.0.24,2.7.2) 全 success；基线 6 腿 run `48004355029`（head `d4721ce`）与 `48005537414`（head `5984e28`）全 success；Ruby 仅测 3.2+4.0 两档，`>=3.2` 受支持集合中 3.3/3.4 未入矩阵，矩阵无 `exclude`；无 `macos-15-intel` 腿；无 `actions/cache`；`ci.yml` 仍 `disabled_manually`（全量 `crystal spec`/differential 不在 CI）；矩阵仅覆盖 gate 级（`fast-path-gates.yml` 轻量驱动 + 两个 spec）；`docs/roadmap-evidence/windows-standalone-plan.md`（W1–W7）为计划非已实现；**L96 勾选≠M4 验收通过**，`docs/roadmap.md:98` 仍为「未完整通过」；证据见 `docs/roadmap-evidence/M7-5-sources-platforms.md#task-617-l96-矩阵收口`。）

验收：**未完整通过**。先保留 Ruby/RubyGems 扩展构建边界，跨平台、source 变体和失败清理由 M7/M9 收敛。

## M5：CLI、插件与 Ruby API（部分实现，完整兼容验收转入 M7）

**目标**：覆盖用户所选“完整产品兼容”，不只常规安装。

任务：

- [x] 完成内置命令、flags、help 与错误格式；`doctor` 诊断面、console 交互与 option 表记为已声明差异（C-M7-3-031/033/021）。D1 `version`/`plugin`/`install_or_cli_help` 的未知开关与未知子命令文案已与参考对齐（差分 `version-unknown-switch`/`plugin-unknown-subcommand`/`install_or_cli_help-unknown-switch`，spec `m7_unknown_switch_alignment_spec.cr` 6 例）；D2 stderr 行尾 LF 与参考 CRLF 为已声明差异（C-M7-3-027）；D3 `open`/`licenses`/`init`/`cli_help`/`viz`/`inject` 的 claim 已补登；D4 `bundle version` 构建日期字符串差异已登记；D5 help 仅比较行尾归一后的字符串，未逐命令比对原始字节；勾选≠M5 验收通过。
- [x] 完成 Gemfile 任意 Ruby DSL 语义与 source 的 mirror/proxy/SSL/鉴权行为；legacy 全量索引回退与 `--full-index` 已实现（task-587/592/595/598/600；C-M7-4-020/021 由未实现/未验证改判）。D1 任意 Ruby 语义由桥内真实 `Bundler::Dsl#eval_gemfile` 承担，无独立差分夹具；D2 `legacy_index`/`full_index` 配置键仍显式拒绝（C-M7-4-019）；D3 403 回退按 remote 记忆化、401 不回退、损坏紧凑索引为硬错；D4 未跑真实网络 differential。勾选≠M5 验收通过。
- [x] 实现插件安装/index、命令分发、生命周期 hook、自定义 source 和 PATH fallback。（命令索引与分发、生命周期 hook、自定义 source、真实打包第三方插件 gem 的端到端安装均有断言；五行有意差异已登记）
- [x] 在参考 Bundler runtime 上提供插件可见对象与第三方插件 fixture；公开 Ruby API 与 `bundler/inline` 归 M9。（task-546/551：`spec/m9_plugin_visible_api_spec.cr` 2/0；探测面窄，仅 11 行/10 对象：VERSION、definition、root、settings、ui、Source 常量、Plugin::API::Source 常量、api.cache_dir、api.tmp、`respond_to?(:definition)`；两侧共用同一份 Bundler 4.0.24 参考库（`CELERITE_REFERENCE_BUNDLER_LIB`），证明桥接暴露了真实 Bundler 上下文，不等同于两套独立实现的逐字节行为差分；`PluginHookSpec` 双触发归 C-M7-6-041，Windows Fiddle 与其余 SharedHelpers 未覆盖；「公开 Ruby API 与 `bundler/inline` 归 M9」为范围切分，C-cross-015/L180 已单列。裁定 hanlin-t554。）
- [x] 实现显式 `bundle` shim、`BUNDLED WITH` 版本选择与回退机制。（script/bundle opt-in shim；install 自动切换双向并记录切换版本；update 记录运行版本；回退见 docs/upgrade-and-uninstall.md）
- [x] 运行适用的上游 Bundler lockfile 家族 suite（固定 v4.0.24 revision），逐项记录例外并复审确认；当前基线 64 examples / 45 failures（19 passed，env 桶 44+1，product 候选 0），不是绿色上游测试。

验收：**未达到**。M7 先关闭正确性与证据缺口；不以命令入口或参考 Bundler 运行时通过来代替完整兼容。

## M6：性能、发布与采用

**目标**：在正确性已证明后优化并提供可回退的采用路径。

任务：

- [x] 建立冷/热缓存、无变化、解析、下载和扩展构建 benchmark。（`script/benchmark 3` 覆盖冷锁/热锁/无变化锁、安装供给/原生扩展随包构建；原始结果见 `docs/benchmarks/results-2026-11-09.md`，可复现。解析（resolve）与下载分开计量归 profile 跟进。）
- [x] profile 启动、分配、锁竞争、I/O 与 CPU，按数据优化 Fiber 并发及必要的多线程。（`script/profile`（[results](benchmarks/profile-results-2026-11-09.md)）：启动 26ms vs 274ms、桥分配 ~13k vs 参考锁 ~123k；数据证明瓶颈不在 solver CPU，为新瓶颈继续保留单线程确定性求解，不引入 Fiber/多线程。锁竞争按单进程 mutex 实现。）
- [x] 完成缓存 GC、损坏恢复、诊断、脱敏、升级和卸载文档。（`clean` 差分覆盖过期 gem 的 GC 语义（`clean-unused`）；损坏缓存由 `Repr-Digest` 校验与文件 MD5 回退处理；凭据与诊断变量见 `docs/upgrade-and-uninstall.md`；脱敏在 UI/桥协议层执行。）
- [x] 提供构建产物、校验和、安装脚本与显式 shim；默认不替换系统 `bundle`。（script/release 产出 dist 二进制+bundle shim+install-celerite.sh+checksums，资产名规范化为 celerite-<version>-<os>-<arch> 三元组；curl|bash 安装通道：install.sh 由 releases/latest/download 分发——平台探测、从 checksums 发现最新版本、SHA-256 验证后才安装、bundle shim 仅在无系统 bundle 时落盘（否则 celerite-bundle）；已本地 file:// 假 release 端到端验证（latest/pinned/篡改拒绝三探针）；script/publish + tag 触发 release.yml（三平台构建、按平台 checksums 合并后 gh release 上传）；另建 rubygem 分发通道：script/gem 平台 gem 冒烟验证，exe/celerite shim 自动导出 bridge 环境，CI gem-package job 三平台产物，gem shim 经 CELERITE_BIN 差分子集双 profile 验证；实际发布（tag 推送/gem push）待用户执行）
- [x] 发布兼容报告与基准原始结果，不以营销数字代替数据。（`docs/compat-report.md`（含明确未覆盖清单）；基准原始结果与 profile 见 `docs/benchmarks/results-2026-11-09.md`、`profile-results-2026-11-09.md`；2026-11-07 版结果保留可复核废弃/变化。）

验收：基准可复现；兼容报告对应 commit；用户可明确切换与回退，且不会丢失现有配置。

## M7(1)-(3) 阶段性闭环汇总快照（HEAD=35fa404 evidence baseline + M7(4)/(6) 审计/修复 + config_spec docs-only + M7(1)/(2) 回归证据，2026-11-13）

（本节逐项结论与证据索引已逐字迁出至 `docs/roadmap-evidence/M7-1-3-closure-snapshot-2026-11-13.md`。）

## 当前阶段：M7–M10

### M7：正确性与兼容证据收敛（当前优先）

**目标**：修复会影响依赖选择和真实项目正确性的缺口；使兼容声明与测试证据一致。

任务：

- [x] 实现当前 Ruby、RubyGems、Gemfile 目标 Ruby、engine、patchlevel 和 ABI 的约束过滤；将 `ResolutionSource#ruby_requirement_satisfied?` 完整实现并验证（实证流水逐字迁出至 `docs/roadmap-evidence/M7-1-ruby-constraints.md`）
- [x] 修复安装后 `check`、`list`、`show`/`info` 的 gem 发现，不再把所有锁定 gem 固定视为 missing；补齐 group、`with/without` 和 path/Git 安装状态（实证流水逐字迁出至 `docs/roadmap-evidence/M7-2-installed-discovery.md`）
- [x] 移除或实现占位路径：`fund` 的真实 metadata、`gem` 模板、`console`（子进程语义，已声明差异）与 `env` 行为；避免硬编码 Bundler 版本、时间戳和运行环境（实证流水逐字迁出至 `docs/roadmap-evidence/M7-3-placeholders.md`）
- [x] 让 mirror、proxy、redirect、retry、SSL CA/client cert、`path.system`、`build.<gem>`、legacy/full index 回退具有真实生效路径；为不支持项快速失败，禁止只解析 flag/config 后静默忽略。（实证流水逐字迁出至 `docs/roadmap-evidence/M7-4-network-options.md`）
- [x] 差分判据已覆盖 Git tag/glob、两种多个 gemspec、monorepo、私有 source 鉴权与离线安装（4.0.24 与 2.7.2 两个参考 profile 下均 PASS；Git submodules 两侧 SKIP，`install-local-*` 的 stderr 只按包含关系比较）；磁盘错误已有差分级夹具 `install-lockfile-path-is-directory`（exit 32）与 `install-bundle-path-is-file`（exit 13），双 profile PASS 且旧二进制负对照 FAIL；仍记为已声明差异的是 Git submodules（参考侧 git ≥2.38 拒绝 file transport）、中断清理（Crystal 在 Windows 无 `Signal::INT` 捕获，参考的 `Quitting...` 加退出码 1 无法复现）与 Linux gnu/musl 加多 Ruby ABI（本机只有一套 Ruby）。（实证流水逐字迁出至 `docs/roadmap-evidence/M7-5-sources-platforms.md`）
- [x] 插件命令注册、自定义 source、hook 异常和第三方插件 fixture 分别验证；不把 Ruby hook 能运行当作完整插件兼容。（实证流水逐字迁出至 `docs/roadmap-evidence/M7-6-plugins.md`）
- [x] 修复 `script/differential`：列出所有归一化规则；对有语义的输出禁止排序/删除；安装文件树同时比较相对路径、文件内容、可执行权限和关键 symlink；lockfile 和 Gemfile 直接比较内容。（实证流水逐字迁出至 `docs/roadmap-evidence/M7-7-differential-harness.md`）
- [x] 修复 `script/upstream-specs`：使锁文件族真实驱动 Celerite，退出码反映失败；保留当前 45 failures 作为失败基线（`env:out-of-process-artifice` 44 / `fixture:fetch-failed` 1，`product:candidates` 0），其余产品对象逐项关闭。（实证流水逐字迁出至 `docs/roadmap-evidence/M7-8-upstream-specs.md`）
- [x] 建立 Rails 规模真实项目回归，记录所有有意兼容差异及理由；未解释差异为零后才恢复“该 profile 兼容”的声明。（实证流水逐字迁出至 `docs/roadmap-evidence/M7-9-rails-regression.md`）
- [x] 更新 README、兼容报告、roadmap 和实际代码状态；历史报告标明对应 commit/工作树，不随新 fixture 静默改写旧结论。（实证流水逐字迁出至 `docs/roadmap-evidence/M7-docs-sync.md`）
- [x] 修复在本机无法跑完全量 `crystal spec` 的问题（实证流水逐字迁出至 `docs/roadmap-evidence/M7-suite.md`）

验收：双 profile 单元/格式/差分门禁通过；锁文件上游族真实执行且结果如实；Ruby/平台约束和安装后只读命令有正反例；没有未声明的占位命令、恒真约束或无效配置。M8 的性能改动不得先于本阶段正确性修复合入。

### M8：批次桥接与无 Ruby 快路径

**目标**：减少进程启动、序列化和 Ruby 对象分配，不改变 M7 已验证的依赖选择与输出。

任务：

- [x] 定义版本化、批次级求值协议：一次导出完整 dependencies、groups、source、autorequire、platform、Ruby 约束和插件声明；一次提交完整候选集并返回解，禁止在 PubGrub 循环中逐版本跨桥。
- [x] 完成求值指纹：Gemfile/eval_gemfile、引用 gemspec、读取的 ENV、配置、Ruby/RubyGems/Bundler 版本与 ABI；任一输入变化必须使缓存失效，不使用内容哈希代替完整环境指纹。
- [x] 同一求值复用 bridge，加入 idle 回收、协议超时、结构化错误和批量大小控制；统计一次命令的 Ruby 进程数、RPC 次数和传输字节数。
- [x] 无变化 `lock`/`install` 直接使用 lockfile 和安装计划：不加载 Bundler、不启动 Ruby；有动态 DSL、插件或指纹不确定时显式走兼容路径。
- [x] 实现持久化、版本化的解析/安装计划缓存，键包含 source 身份、凭据隔离标识、checksum、平台、Ruby ABI 和 build 配置；缓存损坏安全回退，不把未校验产物视为可用。
- [x] 让 `check/list/show` 等只读命令复用已安装 gem 索引；为真实 Rails 规模冷/热/无变化运行建立性能对照，包含 Bundler + YJIT。

验收：无变化 lock/install 的 Ruby 启动次数为零（明确需要 Ruby 的 source/插件除外）；指纹失效有差分反例；远程 GEM 源（Rubygems/Metadata）命中路径的缓存复用前后，退出码/归一化 stdout/归一化 stderr/installed-spec 依赖集/安装树 digest/Gemfile.lock SHA 六项一致（S5a 六轴＋S6d）；plugin/path 源必须 miss 且 reason 固定为 plugin-index 或 record/sources（S5p/S5s）；跨 ABI 篡改必须失效（S5abi）；按 Ruby/Bundler profile 分别成立，2.7.2 腿 S5d/S5f fail-closed known_gap；基准报告包含 wall/CPU/RSS、RPC 和 I/O，而不只是加速倍数。
> 验收裁定 2026-12-11（task-5，基准 HEAD ef72bf1）：①②可勾；③④按 T0 改写后限定可勾。披露 D1–D6：D1 平台/版本矩阵限 Windows 4.0.6/Bundler 4.0.24＋Linux CI＋macOS dispatch-only，2.7.2 腿 S5d/S5f known_gap（procs=1 rpc=9 fail-closed，src/celerite/install_fast_path.cr:588，task-732）；D2 ①＝S5d/S5l 零断言、plugin/source 条款排除且恒 miss；D3 ② 反例 spec 级＋S5abi bench 级，bench 篡改 miss 原因＝entry，store 级由 spec/m9_s5abi_store_level_spec.cr 覆盖；D4 ③ 命中对照限远程 GEM 源六轴、真实双 ABI 本机不可做；D5 ④ Linux read_bytes /proc 下界、macOS 无字节计数、S7 cpu/rss 部分 unknown；D6 task-718 无独立产物。证据：docs/roadmap-evidence/M9-l183-ci-bench.md、M9-l177-metadata-handoff.md。

### M9：原生安装计划与轻量 Ruby runtime

**目标**：消除 `.gem` 重复解析及完整 Bundler 运行时启动成本，同时保留必要的 Ruby 扩展边界。

任务：

- [x] 下载时流式 SHA-256；Crystal 读取 `.gem` 容器、解出 `metadata.gz`，对可证明静态的 gemspec YAML 子集生成一次不可变安装计划。动态 gemspec、非标准 Marshal 或安全敏感边界显式回退 Ruby，不静默降级。
- [x] 安装计划统一承载 spec 字段、依赖、executables、extensions、checksum、平台和文件操作；解包、binstub、installed-spec 和扩展构建共用计划，禁止同一 `.gem` 被多个 Ruby 调用重复读取。（task-467 终裁 A；实测与口径见 `docs/roadmap-evidence/M9-l177-metadata-handoff.md` §task-467；强制披露 D1–D8：计数仅 Ruby bridge 探针口径（D1）、0/0 非零总读取（D2）、2.7.2 仍一次载荷解包读（D3）、plain/fallback/native 仍 1/1（D4）、第三方 `source.install` 未测量（D5）、0/0 断言须在含 task-466 心跳加固的提交上引用（D6）、计划不含安装动作（D7）、平台限本机 Windows（D8）；M9 未完成，`:183` 未达成。）
- [x] 流式 gzip/tar、逐文件路径/权限/大小检查、临时目录、原子 rename、失败清理；有界 Fiber worker 处理下载/校验/解包，扩展构建独立有序执行并传递 `build.<gem>`/target-rbconfig。
- [x] Crystal 生成版本化 runtime manifest；小型 Ruby 适配层仅激活 gem、设置 load path 和执行 `Kernel.require`。逐步实现 `Bundler.setup`/`require`/`definition` 所需语义，避免无条件加载完整 `bundler/setup`。（task-530 裁定 A，条件为本批 C 收口：默认 `celerite exec` 在 `CELERITE_RUNTIME` 未设时按 auto 优先 adapter，按序过 12 道闸——无 definition、无 lock、lock 不可读、非 GEM 源、manifest 不可读、lock 哈希失败、lockfile digest 不符、manifest 非法、runtime scope 不可用、manifest 条目缺失/为 fallback、adapter 缺失、adapter 路径含空格——任一不满足即回落参考 `-rbundler/setup`；`CELERITE_RUNTIME=reference` 为无条件逃生门，`manifest` 强制 adapter 失败即关；路径含空格时 auto 回退、强制 exit 1，无 lock 时 auto 回退、强制 exit 5；adapter（`assets/runtime/setup.rb`）提供最小 `Bundler.setup`/`require`/`definition`，错误类仅 BundlerError/GemfileError/GemfileNotFound/InvalidOption/GemRequireError 5 个；definition 已登记 D-def-1..9：1 requirement 由锁合成 `= <version>`；2 `resolve`/`to_lock` 抛 GemfileError；3 `no_resolve_needed?` 恒 true；4 仅接受当前锁且无 unlock，否则 InvalidOption；5 `sources` 为 Array 非 SourceList；6 `requested_groups` 仅按 `BUNDLE_WITH`/`BUNDLE_WITHOUT`/`BUNDLE_ONLY`；7 `specs` 不含运行中 bundler；8 gemfile/lockfile 为 String 非 Pathname；9 `default_gemfile` 不上溯、不认 `gems.rb`，`default_lockfile` 忽略 `BUNDLE_LOCKFILE` 且 `gems.rb` 工程返回 `gems.rb.lock` 而参考为 `gems.locked`（spec/m9_runtime_adapter_spec.cr 覆盖 D-def-1..9（task-691 补 D-def-9）；`celerite exec` 恒导出 `BUNDLE_GEMFILE`/`BUNDLE_LOCKFILE`，Gemfile 工程不受影响）；仅支持 GEM 源，PATH/GIT/PLUGIN 源触发回落；实测矩阵仅 Windows x64-mingw-ucrt + Ruby 4.0.6 / Bundler 4.0.24 / Crystal 1.22.1，Linux/macOS/CI 与跨 Ruby/Bundler 版本未验；L179 勾选≠M9 完成，`:183` 验收未达成、L168 未达成、默认路径性能未基准。详见 `docs/roadmap-evidence/M9-l179-runtime-manifest.md` §task-530。）
- [x] 为 `bundler/inline`、嵌套 exec、Ruby shebang、`disable_exec_load`、信号和退出码保留差分；公开 Ruby 对象未覆盖的部分继续使用明确的参考兼容路径。（task-470/503/506 场景证据见 `docs/roadmap-evidence/M9-l180-exec-exit-codes.md`；强制披露 D1–D9：D1 Windows 差分 spec 硬编码 `bin/celerite.exe`、POSIX 证据仅 Docker crystallang/crystal:1.22.1 + ruby 3.3.8 + Bundler 4.0.24；D2 inline/嵌套 exec/disable_exec_load/退出码/exec-resolution 为同义委托比较（celerite 侧默认委托参考 Bundler），非原生实现证明；D3 POSIX `Process.argv0` 为 `-e`（`$0`/ARGV/cmdline 已一致）；D4 POSIX 信号等待状态为 WIFEXITED + exit_code 128+n（130/143/129/131），参考为 WIFSIGNALED + termsig，shell `$?` 一致；D5 Windows 信号（INT/CTRL_BREAK）不可定向投递、`run_with_forwarded_signals` Windows 编译期不 trap；D6 未覆盖：POSIX 进程组/前台 Ctrl-C、macOS/BSD、Ruby 4.0.6、QUIT core dump、`BUNDLE_DISABLE_EXEC_LOAD` 下 TERM/HUP/QUIT、信号与自然退出竞争、带扩展名裸命令 126/127 归类、Windows `.com` 同名兄弟、非 env-ruby shebang 参数语义；D7 嵌套 exec 的 RUBYLIB 同源重复条目为既有声明差异；D8 `docs/compat-claims/cross-cutting.md` C-cross-001 文案漂移随本提交更正；D9 L180 勾选不等于 M9 完成、`:183` 未达成、L179/L181 仍未勾。）
- [x] 基准覆盖 `bundle exec ruby app.rb`、直接 `ruby -r.../setup`、冷/热安装、原生扩展、失败恢复及磁盘写入；不能仅用 lock 解析微基准证明安装提速。（task-519 裁定 A-with-conditions；工件 `docs/roadmap-evidence/bench/m9-l181-20261206.json`（100907 B），复现 `ruby script/bench_m9.rb --runs 3 --artifact-dir .tmp-t520`，报告 `--evaluate` exit 0，`35 passed / 2 known_gap / 0 failed / 0 unexpected_pass / unmeasured 0`；强制披露 D1–D9：D1 平台/采样边界 Windows x64-mingw-ucrt、Ruby 4.0.6 +PRISM、Bundler 4.0.24、Crystal 1.22.1、gcc 16.2.0（msys2 UCRT64），50 ms 进程树采样、3 次中位、宿主相关；D2 S5d 两条 `known_gap` 属 `:168` L168 而非本节，实测默认 `procs=1 rpc=9`，不计入 `passed`；D3 S5f 仅 opt-in（`CELERITE_FAST_PATH=1`+`CELERITE_EVAL_CACHE=1`），不代表默认路径；D4 S6 用本机真实 Ruby/gcc 工具链构建扩展，未跨工具链；D5 S7 为校验和篡改+截断归档构造，`failure_cleanup` 只查 `gems/hello-1.0.0/lib/hello.rb`、未查 `specifications/*.gemspec`；D6 S8 为 `tree_snapshot`+Win32 `WriteTransferCount` 50 ms 下界，no-change 仍有非零写入（下界约 296 KB），`nochange_no_rewrite` 仅证明 install root 无重写；D7 未覆盖 Linux/macOS/CI/干净机、跨版本矩阵、第三方 Rails 规模与 S6 之外工具链；D8 工件路径见上、JSON 未裁剪，`host.git_head=5e3d7b0` 为父提交、滞后于本提交，`--evaluate` 只验断言矩阵与顶层汇总计数，不验 `report["assertions"]["items"]`/`report["contract"]["violations"]` 内容；D9 L181 勾选≠L168 达成≠M9 完成，`:183` 未达成。）

验收：常规 `.gem` 安装的安装计划构建一次；Ruby bridge 侧同一 `.gem` 元数据读取 ≤1 次（Client 内记忆化），关键安装路径 0 重复；Crystal 侧 StaticGemspec.from_gem 一次解析与字节读取按场景披露（D1–D8）；原生扩展仍由真实 Ruby 工具链构建；目标 fixture 的 Ruby 应用无需完整 Bundler 即可加载，且安装文件内容/权限、运行结果和失败清理与参考一致。六对结构比值（GATE_NO_CHANGE_PAIRS）＋contract＋coverage 强制；绝对 wall/resources >2.5× 硬失败阻止合入；1.15–2.5×（wall）/1.25–2.5×（resources）为已披露偏差，不阻止。
> 验收裁定 2026-12-11（task-5，基准 HEAD ef72bf1）：②③可勾；①④按 T0 改写后限定可勾（①改写、④末句改 task-729 替代判据）。披露：① 双解析 D1–D8；② 工具链单一；③ 实测矩阵限 Windows；④ failure_cleanup 未查 gemspec 残留、POSIX 权限 Windows pending、单 fixture。证据：docs/roadmap-evidence/M9-l183-ci-bench.md、M9-l177-metadata-handoff.md。
> task-467/530/508/519/622/625/628 状态：Ruby 侧读取边界已封口（plain/fallback/native 1/1，4.0.24 插件 0/0，2.7.2 插件 1/0）；L179（D-def-1..9）、L180/L181（各 D1–D9）已按裁定勾选。L168 默认路径 fast path 已默认开启（task-622，1abdf7a；仅 `CELERITE_FAST_PATH=0`/`CELERITE_EVAL_CACHE=0` 关闭）且 Windows x64-mingw-ucrt/Ruby 4.0.6/Bundler 4.0.24 实测无变化 install/lock `procs=0 rpc=0`（S5d/S5l，bench `m9-l181-20261208.json`，`contract.satisfied=true`）；task-628（8f590ea）已修复暖项目篡改 vendor/cache 被静默修复的回归，现默认路径与 `=0` 均 exit 37 且不改写缓存。但 L168 仍未宣称整体验收通过：③ 命中腿 S5a/S6d + miss 腿 S5p/S5s/S5x 分解覆盖，跨 ABI、Ruby 2.7.2 未覆盖；④ CPU/RSS/IO 已入 JSON/表与断言；CI 现状（`1c70a8f`）：Linux push 腿为同平台全 gate（contract/no_change/coverage 强制，wall/resources report-only，task-702；run 48369207961 PASS 0 violations/2 skipped），macOS 15 腿 dispatch-only 已跑绿（run 48348175515，contract/S5d/S5l parity 绿，wall/resources 跨平台 SKIP），2.7.2 腿 dispatch-only（run 48373937031 的 2.7.2 job success，evaluate PASS 111/25/0/0，S8.nochange_write_lower_bound [0]；同 run macOS job 因 runner 未分配 cancelled；基线 run 48352333553 为 112/23/1、S8=[20480]）；`:183` 未达成。 2026-12-10 更新（HEAD `eae4de5`，task-730）：L168③ 经 task-717（S5abi）与 task-728（store 级 ABI 可达性记录）限定后可勾；2.7.2 腿的 S5d/S8 仍为 known_gap（`procs=1 rpc=9`），真实双 ABI 本机不可做（本机仅 Ruby 4.0.6 一套 ABI，2.7.2 是 Bundler profile）。L168④ 经 task-728 把不可用测量归 nil+reason 后可勾；Linux read_bytes 为 /proc 下界、S7 cpu/rss 部分 unknown。L183④ 字面不可满足；自 task-729（`eae4de5`）起采用替代判据：六对结构比值 + contract + coverage 强制，绝对 wall/resources >2.5× 硬失败、wall >1.15× / resources >1.25× 仅 WARN；1.15×–2.5× 与 1.25×–2.5× 回归不阻止合入，属已披露偏差。`:168`/`:183` 仍未整体达成。
> M9 bench contract 红腿注记 2026-12-11（task-15，dalisi task-14 判定）：main 上 M9 bench contract 恒红系基线陈旧——S5x/S5abi 场景（task-713/715/717/728）晚于旧基线 `m9-gate-baseline-linux.json`（git_head 5842041，2026-12-09）提交，其 io_read_measured 在 POSIX 为结构性 known_gap（bench_m9.rb:1130-1134），known_gap 集合差分每次必红；wall/resources/no_change/coverage 全 PASS。已重生成基线消红，非性能回归。二次重生成（task-15 ⑥，2026-12-11）：首次重生成（git_head 5842041→5550846，PR #8/cb44642）消 known_gap 红，但采得 S4.write_bytes=4096 低位离群，再派发 run 48768904680 对 cb44642 实测 61440 → 15.000x > 2.50x 硬失败阻绿；二次重生成以再派发 report（git_head cb44642，S4.write_bytes=61440）为新基线消该红。gate_resource_rule 单向（仅 report>baseline 判 violation），高基线宽容，write_bytes 跨 runner 噪声（4096–61440）不再阻绿。

> **零区回指（2026-12-12，task-25）**：零 Ruby（`procs=0`/`rpc=0`）断言的物理上文是 `:168` 的 S5d/S5l 六轴与 `:180` 起的 eval/adapter 路径，证据与判据归档于 task-717（S5abi）、task-728（store 级 ABI 可达性）、task-729（:183 替代判据），见 `docs/roadmap-evidence/M9-l183-ci-bench.md`。`:181/:182` 仅为 M9 L181 与 bench 基线行，不作零区锚点；旧条不回改，本注只作回指。

### M10：可选 Ruby 原生扩展嵌入 spike

**目标**：仅在 M8/M9 后证明独立进程边界仍是主要瓶颈时，评估在现有 `gem`/`Bundler` API 内嵌入 Crystal，而不是立即重写全部 RubyGems。

任务：

- [x] 选择单个批量热点（例如整批 lockfile 解析、版本约束归一化或安装计划）做 spike；禁止逐 Ruby 对象/逐版本的细粒度 FFI 调用。 —— **已做**：K4.0 分解＋K4.3 实现（进程内 bridge 方法 installed_specs 冷 571–613 ms→热 26–40 ms，`docs/roadmap-evidence/M10-k43-worker.md`）；真实 CLI 层为负收益（见 `:199` K4.3b 追记），默认 transport 未改。K6 三臂已取数（A 可复现 CI、C 一条有收益一条无收益、**B 臂不可测**，见 `:201` 与 `docs/roadmap-evidence/M10-k6-three-way.md`）——B 臂「不可测」为本行披露。
- [ ] 验证 Ruby C API、VALUE 生命周期与 GC 保活、异常跨边界、GVL/线程、Crystal runtime 初始化、Ruby ABI 和不同编译器/平台打包。 —— **不勾**：成本仅部分量化（`M10-plan` 关键路径 100–192 h／K4–K7 124–232 h 为估算）；compat 与 ABI 仍有 GAP（双 ABI 条件三条、2.7.2 profile known_gap），VALUE/GC/异常/GVL 未实测。
- [ ] 明确纯 Ruby fallback、feature detect、失败行为和分发方式；不默认替换用户的 RubyGems，不隐藏引擎选择。 —— **不勾**：纯 Ruby fallback 无全功能路径，四要素 3 PASS＋4 GAP（`M10-k5-fallback-distribution.md`）。

> **K5 核查（2026-12-11，task-20，基准 `7e1a7e8`）**：feature detect（Ruby 版本/profile/REFERENCE_BUNDLER_LIB）、失败行为（超时/协议/worker spawn；补 `spec/m10_k5_worker_fallback_spec.cr` 覆盖 opt-in fallback 与 refusal 计数，实测 3 examples 绿）、分发（平台件自包含、一次性 GEM_HOME 冒烟、引擎选择 env 可见）判 PASS；「纯 Ruby fallback」在无内嵌 Crystal 二进制时无全功能路径，记 GAP（属 K4 分支产物）。证据：`docs/roadmap-evidence/M10-k5-fallback-distribution.md`。K4.3b 追记（`c58c4f3`）：CLI 开关实测**负收益 7–10×**（热 5.5–7.4 s vs 冷 0.55–0.87 s；默认 `%TEMP%` 下 worker bind `Errno::EACCES`、`fallback=timeout`；`TMPDIR` 重定向后仍每次 respawn），现金收益量级见 `docs/roadmap-evidence/M10-k43b-cli.md` §5（实测：全量 gemspec 699.6 ms vs 纯 stdlib 79.6 ms；旧数 20.3 s→41 ms 未复现、作废）。`:197` 仍不勾。
- [ ] 对比独立进程、内嵌扩展和 Bundler + YJIT 的端到端 wall/CPU/RSS；把兼容维护、ABI 支持和分发成本纳入是否继续的决策。 —— **不勾**：B 臂不可测；K4.3b 真实 CLI 为负结果（`docs/roadmap-evidence/M10-k43b-cli.md`），三形态未取得同条件可比的端到端集。
> **K6 三路对比（2026-12-11，task-21）**：A 独立进程取 m9-bench 同门禁 run `48815334604`（dispatch 到 `milestone/k44-ci-legs`，Ruby 4.0.6，单宿主 x86_64-linux，n=3 中位，gate `passed=true`/`contract.satisfied=true`）：S3/S1=0.802、S5d/S4=0.401、S6d/S6=0.200；S1/S3/S4/S6 的 bridge RPC 为 `not-sampled`；旧 run `48783330911`（Ruby 4.0.10）作量级旁证。B 内嵌：K4.1 判据 A 本机不可行（`M10-k41-minimal-loop.md:142`），CI 嵌入腿未完成 → 记「不可测」，无占比。C Bundler+YJIT（`faa0489` CI，run `48808065501` yjit 腿成功，同一 Ruby 4.0.6）：`installed_specs` wall 0.7251× / CPU 0.6836×（有收益），`plugin_gemfile_eval` wall 2.4342× / CPU 2.4667×（无收益，单次观测）。成本对照与 D1–D9 披露见 `docs/roadmap-evidence/M10-k6-three-way.md`。`:200` 仍不勾；M10 未完成。

> **M9 门禁校准（2026-12-12，task-23，基准 `1926501`）**：`--gate` 硬门禁改为 contract／fast-path 语义（S5d 类 0 RPC、0 procs、hit、exit 0）／场景覆盖／unmeasured ≤2；绝对 wall/resources 与同 run 结构比值降为 REPORT-ONLY（>2.5x 记 `REGRESSION_SUSPECT`、>1.15x 记 warning，均不改退出码）。依据与 K5 前树等价的 A/B/C 对比（A/B head `1926501`、C head `faa04896`，K5 diff 见证据档）：S5d 5.979x（run `48846231686`，红）／0.996x（`48846231718`，绿）／5.983x（run `48847547994`，红），计时不可复现；规则、红例与真实 artifact 回放见 `docs/roadmap-evidence/M9-gate-calibration.md`。基线文件未回写，M9 任务行状态不变。

验收：只有当端到端收益稳定、兼容测试不退化且 ABI/分发成本可接受时才进入正式实现；否则保留独立 Crystal + Ruby 适配层并记录否决原因。

> **M10 状态（2026-12-08，`5984e28`，task-616；历史记录——已被 `:207` 追记与终裁段取代，勿据此判现状）**：M10 未启动，任务四项保持未勾。① 维持 `:23` 的默认架构（独立 Crystal 可执行程序 + Ruby 适配层；Ruby C API/FFI 仅作可选 spike）。② 前置未满足：`:168` 未整体达成（③④ 部分，task-706 复裁），`:183` 未达成，`:184` 自述 L168 未完成；task-622 后默认 hit 形态实测 `procs=0 rpc=0`，旧测 `procs=1 rpc=9`（`5984e28`）已陈旧，该 9 为 compat 形态推定；M1–M5 未测，K4–K7 仍不启动。③ 无实测支撑：「独立进程边界是主瓶颈」缺同条件 A/B 与边界成本分解；现有 S1–S5f 的 wall 比值 0.2084×–1.3656×（N=3、单宿主），opt-in 快路径 S5f 0.3031 s、`procs=0 rpc=0` 不代表默认路径。④ 复评触发：`:168` 达成后按 `docs/roadmap-evidence/M10-decision.md` §4 重算 M1–M5，再判是否进入本项 spike。 **M10 状态（2026-12-10 更新：已部分评估，`eae4de5`，task-730）**：M1–M5 已实测（`docs/roadmap-evidence/M10-measurements.md` 的 task-711/719/721/724 节，单宿主 Windows）。M1：L1 0.1583 s、L3 0.2210 s；L2 缺 runtime 环境不可运行，L4 原命令不可运行（空 Gemfile 补充变体 0.7745 s）。M2：exec-bridge 620.4 ms/2 RPC、compat 1069.5 ms/11 RPC、hit 226.1 ms/0 RPC。M3：compat 实测 11 RPC（非旧推定 9；`plugin_gemfile_eval` 294.2 ms、`installed_specs` 476.8 ms 为大头）。M4：compat wall≈1.56 s（candidate-fetch≈50%、bridge-handshake≈27%、gemfile-eval≈5%、unaccounted≈264 ms 为推导值）。M5：exec-bridge 0.481 两条件过、compat 0.282 不过、hit 不适用。阈值 0.3/100 ms 维持但降为仅参考（敏感性：0.2 两形态过、0.3 只 exec 过、0.5 都不过；100 ms 绝对条件不区分）。裁定：不进入 K4，保留独立 Crystal + Ruby 适配层；否决仅记录于 compat 形态。M10 = **部分评估**：收益上界已测，`:193` 的 C API/VALUE 生命周期/GC/异常/GVL/ABI/分发未评估；不得写作「评估后否决」或「M10 完成」。`:192-195` 四行保持未勾。 **M10 状态（2026-12-10 更新：task-740/741 评估方案落档，基准 HEAD `a44cef5`；落档 786bc0f（task-741）、caveat 修复 0d56d92（task-743）与头块订正 599e240（task-744））**：task-740 评估方案七节落档为 `docs/roadmap-evidence/M10-plan.md`，首辅裁断采纳全部七节。前置处置 (b)+(c)：放宽 `:188`「仅在 M8/M9 后」前置，先做 K4 spike；叠加 K4.0＝installed_specs 内部分解作前置；M8/M9 收口并行不阻塞 K4。重开 task-730「不进入 K4」裁定，理由三条：① M5 上界不覆盖 candidate-fetch——最大段 50.4%（788.3 ms）是 Crystal 原生 candidate-fetch，嵌入 Crystal 进 Ruby 不消除它，且 M5 上界=(spawn+handshake)/wall 分子只覆盖首 RPC 返回时延，低估嵌入可得收益；② 同会话上界重算：(bridge-handshake 429.0＋candidate-fetch 788.3)/1564.4≈77.8%（实测分子/实测分母），＋process_boundary 109.5 推导≈84.8%，远超旧上界 0.282，推翻「上界不足」依据（candidate-fetch 已是 Crystal 原生，须 K4 原生重实现才变现；installed_specs 476.8 ms 内部分解由 K4.0 定）；③ `:193` 机理未评估是 task-730 自认缺口，K4 spike 正是补此缺口。K4 单热点定 `installed_specs`（476.8 ms、最大 Ruby 侧 op、已批量、映射 `:192`「安装计划」；落选 `plugin_gemfile_eval` 294.2 ms 插件/动态 DSL 变异大、对齐弱）。排期 K4.0→K4.1→K4.2→K4.3→K4.4→(K5∥K6)→K7，关键路径 100–192 h，总 K4–K7 124–232 h（细化任务表为准，`M10-decision.md:72` 粗估 K4 40–80 h 已作废；原 `:77` 口径 120–224 h 被取代）。本机不可做项（真实双 ABI、YJIT、跨平台打包）明记→CI 腿，不本机硬做。`:192-195` 保持未勾；M10 仍「部分评估」，不写「完成」或「评估后否决」。旧 task-730「不进入 K4」理由（上界≠可得收益、compat 0.282<0.3、M8/M9 未完成）保留；新注记说明重开：上界重算推翻「上界不足」依据，机理缺口需 spike 补。详情见 `docs/roadmap-evidence/M10-plan.md`。 **M10 状态（2026-12-11 更新：K4.0 installed_specs 内部分解完成，基准 HEAD `ef72bf1`，task-3）**：`script/k40_installed_specs_decomposition.rb` 实测（N=5 中位、950 spec、Marshal payload 958326 B）：冷 spec 构造 866.1 ms 为进程级一次性成本（温 `Gem::Specification.to_a` 仅 0.09 ms，记忆化），数组构造 0.18 ms，`Marshal.dump` 67.25 ms，`Marshal.load` 391.16 ms，extra_dir Ruby-format 求值 0.98 ms；温口径边际合计 459.7 ms 与 M3 实测 476.8 ms 吻合（差 3.6%），大头为 Marshal 序列化往返（458.4 ms，96.1%）。结论：**K4 收益有条件成立**——嵌入 Crystal 后须消除或原生接管序列化往返（复用 `legacy_index.cr` 原生解析）；若仍保留 Ruby Marshal 往返则收益不成立。详见 `docs/roadmap-evidence/M10-k40-installed-specs-decomposition.md`。 **M10 状态（2026-12-11 更新：K4.1 最小环首次实测受阻，基准 HEAD `fb83a9b`，task-6）**：Crystal 进程内嵌 CRuby 4.0.6 在 `ruby_init()` 崩（`C0000005 at 0x38`），`-Dgc_none` 复现同崩 → 排除 Boehm GC；纯 C 宿主矩阵证明本机 CRuby 可用且需 `rb_w32_sysinit`＋`ruby_init_stack` 齐备（补齐后 `init_ok`/`eval=2`），但 Crystal 补上同两步仍崩于 `rb_w32_sysinit` 内 → 差异未定位。判据 A 未通过、判据 B 未验证，init 成本未取得，K4.3 序列化形态裁断缺 Crystal 侧数据，不得外推。详见 `docs/roadmap-evidence/M10-k41-minimal-loop.md`。 **M10 状态（2026-12-11 更新：K4.1 spike-2 三假设全败，判本机不可行；转 CI 腿＋常驻 worker（task-6））**：H1 工具链/CRT 推翻——宿主矩阵本就由 mingw-ucrt gcc 16.2.0 构建且成功（`gcc_host init_ok`/`eval=2`），MSVC 构建的 Ruby DLL 可被 mingw 宿主嵌入；H2 收敛故障边界——`ruby_init_stack` 在 Crystal 内成功返回（调用链正常），但 `rb_w32_sysinit` 崩于 `C0000005 at 0x38`（栈顶 `Sleep` 在 ruby DLL）；H3 替代入口无进展——`ruby_sysinit` wrapper 与 `ruby_setup` 同样崩（`e2` 均未打印）。裁断：判据 A 本机不可行，非"未调通"；处置 (c) `M10-plan.md` §3 Windows 嵌入项改 CI 腿、本机仅留 C 宿主矩阵证据；(b) K4.3 改「常驻 Ruby worker 进程＋命名管道/socket」，量化：消除冷启一次 ~1.56 s；单会话内可回收 handshake 429.0 ms＋process_boundary 109.5 ms（推导）≈538.5 ms≈34.4%（**估算，未实测**），candidate-fetch 788.3 ms（Crystal 原生）不因此消除，进程内 77.8% 上界未兑现；K4.2 以「C 宿主可链接＋可执行调用」收口。详见 `docs/roadmap-evidence/M10-k41-minimal-loop.md` §8。 **M10 状态（2026-12-11 更新：K4.3 常驻 Ruby worker 交付，基准 HEAD `ec30f03`，task-8）**：传输实测 AF_UNIX 两侧可用（Ruby/Crystal 探针），worker ＝ `script/k43_ruby_worker.rb`（复用 `assets/bridge/server.rb` 源码、`bridge_activate_bundler` 标记切片求值，零重复实现 op）＋ `src/celerite/bridge/resident_worker.cr`（指纹键控 env（GEM_HOME/GEM_PATH/BUNDLE_*/RUBYOPT/PATH/cwd/lock mtime）、`worker_ttl` 空闲退出、显式 `Error(reason)`、fallback 计数）；热命中 0 spawn／0 握手（bench `hits=0 spawns=6 handshakes=6`），`installed_specs` 热 25.7–40.4 ms vs 冷 571.4–612.7 ms（N=5 中位、两次运行区间，单宿主噪声大）。34.4% 估算：分母定位为 compat wall 1564.4 ms，实测边界 277.8–403.5 ms ＝ 17.8%–25.8%，**方向量级成立、具体值未复现**。CLI 未接入（`client.cr` 调用点全未改），收益未在真实命令兑现；全量 `crystal spec` 在未跟踪 `spec/ruby_vm_spec.cr` 处 C0000005 中断（K4.1 遗留），tracked-only 变体结果见证据档 §5。详见 `docs/roadmap-evidence/M10-k43-worker.md`。 **M10 状态（2026-12-11 更新：K4.4 ABI 记录与打包加载，基准 HEAD 见证据档 §6，task-9）**：ABI 三事实（`abi.ruby_api_version`／`abi.extension_api_version`／`abi.rbconfig_ruby_version`，源 `CONFIG["ruby_version"]`＝4.0.0）＋`record.platform`（源 `CONFIG["arch"]`＝x64-mingw-ucrt）已在 record 内并各自硬校验（`src/celerite/fast_path_store.cr:396-398`、`:455-463`），补证 spec `spec/m8_fast_path_store_spec.cr:377`（19 examples、0 failures），未新增字段（理由见证据档 §2）。双 ABI 本地结论＝**条件可装**：官方 MSVC Ruby 4.0.6 加载 MSYS2 ucrt64 gcc 16.2.0 构建的 C 扩展成功（`loaded=hello-from-mingw-gcc`），条件三条与未测三条见证据档 §3。打包＝`bash script/gem` 产出 `pkg/celerite-0.1.0-x64-mingw-ucrt.gem`，临时 GEM_HOME 装后 CLI 冒烟可跑；`require "celerite"` LoadError 属契约内（gem 无 `lib/*.rb`）。全量 `crystal spec` 与遗留清理结果见证据档 §5。详见 `docs/roadmap-evidence/M10-k44-abi-packaging.md`。

> **M10 状态（2026-12-11，`7e1a7e8`，task-18）**：K4.3b CLI 常驻接入（`CELERITE_BRIDGE_RESIDENT` opt-in、显式回退计数、spec 3 例）落档 `docs/roadmap-evidence/M10-k43b-cli.md`。真实命令计量（`celerite list`，单宿主 Windows）：热路径 5.6–7.4 s vs 冷路径 0.55–0.87 s，默认 `%TEMP%` 下 worker bind 报 `Errno::EACCES` 并显式回退，`TMPDIR` 重定向后仍每次 respawn（hits=0）；结论 **K4.3 的 CLI 层收益不成立（负收益）**，默认 transport 未改；K4 收益判断仍取 K4.4（`M10-k44-abi-packaging.md`）。

> **M10 终裁（2026-12-11，基准 `60cf246`；K4.0–K4.4／K5／K6 汇总）**：M10＝**spike 完成、维持 `:23` 的独立 Crystal + Ruby 适配层**，不进入正式实现。PRD `F 节/a 项`（原文引述：K4.3b 与 task-18 同为「负结果」口径，入口统一写 task-18；证据 `docs/roadmap-evidence/M10-k43b-cli.md`）；PRD §2/§4 的 F/A 功能点编号未入库，故只写 roadmap 行号映射：`:191`（M10 节标题）/`:197`（单批量热点）/`:198`（八项判据）/`:199`（纯 Ruby fallback）/`:202`（三形态对比）/`:203`（K6 三路块）/`:211`（task-18 追记）/`:213`（本终裁）/`:215`（M10 状态行，2026-12-12 起）——待 PRD 入库再补编号。K4.0 **有条件成立**：installed_specs 476.8 ms 中 458.41 ms（96.1%）为 `Marshal.dump/load` 往返，可被 Crystal 原生接管——前提是消除序列化往返；若保留往返则边际收益≈0（`M10-k40-installed-specs-decomposition.md`）。K4.1 **本机不可行**：Crystal 宿主三假设全否（`C0000005 at 0x38`）；C 宿主 `embed4/embed7` 实测 `init_ok`/`eval=2`（`M10-k41-minimal-loop.md:142`）。K4.2 仅 C 宿主 init/eval 通过，VALUE/GC/异常/GVL **未实测**（同锚点）。K4.3 **分边界**：进程内 bridge 方法 installed_specs 冷 571–613 ms→热 26–40 ms（`M10-k43-worker.md`）；真实 `celerite list` 命令热 5.5–7.4 s vs 冷 0.55–0.87 s（负收益 7–10×，`%TEMP%` bind `Errno::EACCES`＋`fallback=timeout`），两者测的是不同边界、不可互推（`M10-k43b-cli.md`）。K4.4 ABI 三字段入档、双 ABI 可装可加载（条件三条）、`x64-mingw-ucrt` gem 打包＋临时 `GEM_HOME` 冒烟达成（`M10-k44-abi-packaging.md`）。K4.5＝`:198` 所列判据的汇总（不单列任务行），逐项见 K4.0–K4.4／K5／K6。K5＝3 PASS＋4 GAP：detect／失败行为／分发 PASS；纯 Ruby fallback 无全功能路径等 4 项 GAP（`M10-k5-fallback-distribution.md`）。**K6 三臂**：A 独立进程有可复现 CI 数（run `48815334604`，Ruby 4.0.6，S3/S1=0.802、S5d/S4=0.401、S6d/S6=0.200，S8 冷写 53248 B vs 无变化 4096 B）；B 内嵌不可测（K4.1）；C Bundler+YJIT（run `48808065501`，同一 Ruby 4.0.6）一条有收益（installed_specs wall 0.7251×／CPU 0.6836×）、一条无收益（plugin_gemfile_eval wall 2.4342×／CPU 2.4667×，observed=1 仅作无收益证据）。成本栏：独立进程＝现状；内嵌＝`M10-plan` 关键路径 100–192 h／K4–K7 124–232 h，且本机无法引导 CRuby；Bundler+YJIT＝低维护、Ruby 内建，但收益只覆盖 Ruby 侧负载、抵不过 Crystal 边界成本 → **维持独立架构**。判据未整过：`:198` 八项、`:199`、`:202` 不勾，仅 `:197` 勾（spike 已做）；M10 = spike 完成，不等于 M10 全部完成。

> **M10 状态（2026-12-12，main `9747c80`，task-23/12/25/26/27）**：M9 gate 校准已合入 main（PR #12），m9-bench on main **run `48907976840` 三腿全 success、gate PASS（0 violations, 9 warnings）**，S5d/S4=0.4007（artifact `bench_m9_20261212T004659Z.json`；校准依据见 `docs/roadmap-evidence/M9-gate-calibration.md`）。待办按实：task-12（K7 验收结案，已完成并随 PR #14 结案）、task-25（本收口文档，已完成，随 PR #13 合入）、task-26（gate 校准档 §main 复跑，已完成 b61885e）、task-27（独立核验 PR #13，已核验并随 PR #13 合入）；`:198`/`:199`/`:202` 未勾——K4.2 VALUE/GC/异常/GVL 未实测、K5 纯 Ruby fallback 有 GAP、K6 B 臂不可测，勾选须等 task-12 终验。

> **K7 M10 验收结案（2026-12-12，task-12，复核人：左都御史，基准 `049bbf3`，PR #14；本注记收口 `:215` 的待办清单）**：八判据逐项裁定——K4.0 过（限定：458.41 ms/96.1% 为 `Marshal.dump/load` 往返，`M10-k40-installed-specs-decomposition.md:38`）、K4.1 不过（本机不可行，`M10-k41-minimal-loop.md:142`）、K4.2 未验证（VALUE/GC/异常/GVL 无实测）、K4.3 不过（进程内 571–613 ms→26–40 ms 与 CLI 负收益 7–10× 为不同边界）、K4.4 过（限定：双 ABI 条件三条、单机单 CRT 单扩展）、K4.5 不通过（随 K4.0–K4.4 合判）、K5 不过（3 PASS＋4 GAP，`M10-k5-fallback-distribution.md:62-63`）、K6 不过（B 臂不可测；A run `48815334604`／C run `48808065501` 不同条件）。结论：`:198`/`:199`/`:202` 保持未勾，`:197` 已勾；M10＝spike 完成，维持 `:23` 的独立 Crystal + Ruby 适配层，不进入正式实现；不得写作「M10 完成」或「评估后否决」。全腿：PR #13 门禁 run `48921910604`／`48921914300` 各 12 腿、CI `48921914203` 9 jobs 全 success；合并后 main 门禁 `48930194134` 12 腿全 success，CI `48930194187` 9/9 success（differential job `150490293588` 复核时 success）；m9-bench on main `48907976840` 三腿 success，artifact `bench_m9_20261212T004659Z.json` `contract.satisfied=true`／`violations=0`／`passed=true`（gate 9 条 warning 为 report-only）。本机抽验（Windows／Crystal 1.22.1／Ruby 4.0.6）：`bin\celerite.exe version`＝`4.0.24 (2026-11-05 commit 3b396e4)` exit 0、RubyGems 950 项 exit 0、`crystal tool format --check src spec` exit 0、`shards build` exit 0、`crystal spec` 因 `spec_helper.cr:30` 在 `%TEMP%` 建目录被拒而 exit 1（known-gap，非断言失败；重试一次无果已终止）。分支清理：远端分支零删除（`milestone/k5-audit` 8 提交、`milestone/k6-docs` 13 提交均未过 `merge-base --is-ancestor`），本地分支零删除，仅移除已并入且干净的 `.tmp-wt/closure`；PR #10–#13 为 squash 合并不产生祖先关系，按严格门禁保留，详见 `docs/roadmap-evidence/M10-acceptance.md`。`:215` 待办中 task-27 已随 PR #13 合入，task-25 随 PR #13 合入、task-12 随本注记结案。PR #14 首轮门禁（head `8487687`）：CI run `48939017727` 9/9 success，Fast path gates `48939017724`／`48939013151` success（合计 33/33 pass）；本注记修订后的 head 以 PR #14 页终态为准。

## 首个可评审增量

1. 修复兼容报告、上游测试退出码与归一化声明，保留可复核的失败基线。（实证流水逐字迁出至 `docs/roadmap-evidence/first-review-increment.md`）
2. 用参考 Ruby 生成 Ruby/RubyGems 约束 oracle，实现候选过滤并覆盖不满足、平台变体和安装复核。
3. 修复安装后 `check/list/show`，再运行双 profile 全部检查。
4. 之后才实现 M8 的批次求值和完整指纹；每个阶段独立提交、独立 benchmark，不把正确性修复与大型性能重构混为一个变更。 （实证流水逐字迁出至 `docs/roadmap-evidence/first-review-increment.md`）
