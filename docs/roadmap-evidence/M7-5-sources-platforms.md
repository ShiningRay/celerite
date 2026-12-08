# M7(5) Git/path/monorepo/私有 source/离线/平台

<!-- 源：docs/roadmap.md（治理前 218 行，2026-11-22）。以下为该处追加流水的逐字迁出，仅按追加边界重新分行，未修改任何文字。 -->

<!-- 原 roadmap.md 行 158 -->

（2026-11-15：装具 `git-init` 暂存路径缺陷已修——`mktemp -d "$work/gitstage.XXXXXX"` + `cygpath -w` 传给 `git -C`，`add-git`/`add-ref` 双 profile 由 FAIL 转 PASS；`git-installed-discovery`/`git-path-install`/`git-pristine`/`plugin-git-local`/`plugin-git-local2` 仍因本机 celerite 子进程 msys shm `0xC0000022` 失败，属环境，干净环境未验证。

**2026-11-15 补：新增 `git-tag` 装具清单（暂存仓库上打 tag）与夹具 `git-tag`/`git-glob`，取到参考 oracle（`tag:` 与 `glob: gems/*/*.gemspec` 的锁文件形态）；celerite 侧两项均在克隆阶段被同一 `0xC0000022` 环境缺陷挡住，因此两例计入失败桶（4.0.24 全量 `129 passed, 15 failed, 1 skipped`），`tag:`/`glob:` 语义仍**未验证**；`git-submodules` 仍为 documented SKIP（参考侧被 git ≥2.38 submodule file-transport 挡住）。

**2026-11-15（根因定位）：上述 13 例差分与全量 spec 的 4 个 `Celerite::GitSource` error 共同根因是**执行完整性级别**——工作区内的 Crystal 产物以 Low IL（`S-1-16-4096`）运行，其启动的 msys `sh.exe` 无法创建 `\BaseNamedObjects\msys-2.0S5-<hash>`（`0xC0000022`；`sh` 自身初始化失败为 `0xC0000142`），bash 直跑 git 为 Medium（`S-1-16-8192`）故正常；探针矩阵 A–H 与判定见 ``docs/compat-evidence/2026-11-15.md``「2026-11-15 M7(5)/M7(8) 环境失败根因」节。属环境，非产品缺陷，未改产品代码，需在放行环境复跑。**；2026-11-15（M7(5) --local/--prefer-local）：已实现——`--local` 只认已安装 gems + `vendor/cache`（不查任何索引，含 file://），缺失即参考消息 exit 7；`--prefer-local` 本地优先、失败回落；5 例 spec + `install-local` 差分双 profile PASS（详见 `docs/compat-evidence/2026-11-15.md` 同名节）。**；

**2026-11-16 补（`glob:` 锁文件行与 GIT 源选项顺序，属「多个 gemspec、monorepo」）**：`src/celerite/resolution.cr` 新增 `DEFAULT_GLOB = "{,*,*/*}.gemspec"` 与纯函数 `Resolution.git_lock_options`/`Resolution.path_lock_options`（参考 `source/path.rb:14,45-49`、`source/git.rb:53-61`），`generated_lockfile` 的 PATH 段现在写 `  glob: <glob>`（仅非默认值时）、GIT 段选项顺序修正为 `ref, branch, tag, submodules, glob`（原为 `branch, tag, ref` 且无 glob）；证据：`spec/m7_source_lock_options_spec.cr` 5/0/0，差分 `fixtures/differential/path-glob-monorepo` 4.0.24/2.7.2 双 PASS（负对照把 glob 恒抑制 → `file-contains differs … needle=  glob: gems/*/*.gemspec`），全量 413/0/4；**未验证**：GIT `glob:` 无差分夹具（本机 celerite 子进程 msys `sh.exe` 在 Low IL 下 `0xC0000022`，`git-glob` 仍卡在克隆阶段，环境），`glob:` 与非默认相对化/绝对路径组合、`cache`/`package` 对 monorepo glob 源的复制行为；私有 source 鉴权、磁盘错误与中断清理、Linux gnu/musl、多 ABI 仍未验证。

**2026-11-16 补（私有 source 鉴权失败映射）**: 按参考 `fetcher/downloader.rb:70-73` + 本地 oracle 实现——401 无凭据 → `AuthenticationRequiredError`（四行、host 形态、末行 `BUNDLE_127__0__0__1`）、401 带凭据 → `BadAuthenticationError`（两行）、403 无 `WWW-Authenticate` → 同 401 无凭据文案，三者均 exit 17 且不重试（原实现把 401 当空索引 → exit 7）；`spec/m7_authentication_errors_spec.cr` 4 例、端到端 ref/cel 三场景 stdout+stderr+exit 一致，全量 417/0/4；**未验证**：gem 下载 403 的 oracle、`~/.gemrc`/`Gem.configuration` 凭据源、`WWW-Authenticate: Basic` 变体、代理 CONNECT 后 401、`install`/`update`/`cache` 逐命令差分。2026-11-16 锁文件写入保留既有 CRLF：新增 `Lockfile.write`（`src/celerite/lockfile/writer.cr`，既有锁文件含 CRLF 时把孤立 LF 提升为 CRLF），三处写锁点改接；新 spec `m7_lockfile_line_endings_spec.cr` 4 例，全量 421/0/4；差分夹具 `lock-preserve-crlf` 双 profile 均 PASS（4.0.24 两侧 13 个 CR；2.7.2 按参考文本模式归一为 LF，`file-crlf` 按 profile 断言）。**）；2026-11-16 锁文件写入失败映射：只读锁文件 → `PermissionError`（exit 23、参考三行消息），`Lockfile.write` 捕获 `File::AccessDeniedError`，spec `m7_filesystem_errors_spec.cr` 4 例，全量 425/0/4（详见 `docs/compat-evidence/2026-11-16.md` 同名节）。；2026-11-16 `Dir.glob` 反斜杠模式：Crystal 1.22 Windows 下 `Dir.glob` 把 `\` 当转义符，`File.join` 拼出的模式恒空（同内容的 `/` 形式正常），新增 `Glob.paths`（`Dir.children`+`File.match?`）修复 5 处调用；`install --local` 直接从 `vendor/cache` 安装（不打印 `Fetching`，并打印 `Updating files in vendor/cache`），spec 3 例、差分 `install-local-vendor-cache` 双 profile PASS，全量 428/0/4（详见 `docs/compat-evidence/2026-11-16.md` 同名节）。

**2026-11-16 再补（扩展编译失败，属「磁盘错误与中断清理」）**：`Gem::Ext::BuildError` 现映射为 `InstallError`（status 5、80 列折行），消息按参考拼 `"<类>: <消息>\n"` + 真实回溯 + `An error occurred while installing <name> (<version>), and Bundler cannot continue.` + `In Gemfile:` 依赖树；半装目录（`gems/<full>`、`extensions/…/gem_make.out`）按参考**保留**，只删 `specifications/<full>.gemspec` 以保证 `installed?` 仍为假。桥新增 `error_class`/完整 `backtrace`；新增 `spec/m7_install_failure_spec.cr` 3 例（含两级依赖树），两次负对照分别落到 `2 failures`/`1 failure`，全量 431/0/4；回溯段是本实现真实栈（不伪造 Bundler 帧），故该场景不做差分夹具、改由 spec + 等长沙箱 A/B 逐行取证（详见 `docs/compat-evidence/2026-11-16.md` 同名节）。 

**2026-11-16 再补（扩展失败后的 bundle 缓存清理）**：扩展编译失败时参考不在 `<bundle>/cache/` 留 `.gem`，本实现原先保留（成功安装时两侧都保留，故上一轮「参考不复制」的登记已更正）；现于 `rescue ex : InstallError` 分支删除该缓存包，`spec/m7_install_failure_spec.cr` 增「失败无缓存」与「成功仍保留缓存」两断言（4 例），负对照 `if false && …` → `4 examples, 1 failures`（`:95`），A/B 两侧残留树 `exit=5 cache=[] gems=[fail-ext-0.1.0] specs=[]` 一致，全量 443/0/4。；2026-11-16 再补（文件系统错误映射，属「磁盘错误」）：新增 src/celerite/filesystem_errors.cr 的 FilesystemErrors.map（File::Error → 参考的 PermissionError/TemporaryResourceError(26)/NoSpaceOnDeviceError(31)/ReadOnlyFileSystemError(42)/OperationNotPermittedError(43)/OperationNotSupportedError(28)/VirtualProtocolError(27)/GenericSystemCallError(32)，EEXIST/ENOENT 原样抛出，Windows 侧映射 ERROR_DISK_FULL/ERROR_HANDLE_DISK_FULL/ERROR_WRITE_PROTECT/ERROR_ACCESS_DENIED），Lockfile.write 改接；spec/m7_filesystem_error_mapping_spec.cr 10 例、负对照 10 examples, 1 failures，全量 456/0/4；同轮全量差分复测 **160 passed, 16 failed, 2 skipped**（旧二进制 135/19/2），并修掉 cache --cache-path 开关泄漏（install_args_from_cache）与无 Gemfile 工程残留 .bundle（plugin_app_config_root + 空壳清理）两处真实缺陷，双 profile 各 6 夹具 PASS；**仍未修**：bundle add 的 --version/--group/--strict/--optimistic 开关（5 条差分 FAIL，下一轮）、cache --all-platforms 跨平台语义、removed-flag 专属文案与 Did you mean?、环境阻塞的 9 条 Low-IL 夹具；真实 ENOSPC/EROFS/EPERM 未在真机复现，filesystem_access 的其余调用点（下载缓存、bundle 目录创建）尚未接入映射。；2026-11-16 三补（bundle add 开关面 / bundle remove 消息，属 L157 的「不得静默忽略」）：add 先做未知开关校验（ADD_SWITCH_FLAGS/ADD_SWITCH_VALUES 对齐 cli.rb:404-426），--strict 与 --optimistic 并用时 exit 15 并给逐字消息，委托 install 前经 install_args_from_add 剔除 add 专属开关（此前 add --group 与 --version= 一律 exit 15）；索引探针改为静默 resolve 后按参考顺序打印 Fetching source index from <remote>/ 与 Resolving dependencies...；remove 消息改按 Gemfile 行的 requirement 原文拼 name (req) was removed.，Gemfile 已无 gem 行时把 The Gemfile specifies no dependencies 打到 stderr；并撤掉 remove 结束后的剪枝（参考不做，clean 才报 Removing <name> (<version>)；旧行为靠陈旧的 definition.lockfile! 缓存才没被 spec/m7_clean_spec.cr 抓到）。证据：新 spec/m7_add_remove_spec.cr 6 例、5 个新差分夹具、双 profile 各 10/10、4 条 add 命令逐字 A/B 相同、负对照 0 passed 2 failed（开关透传）与 4 examples 3 failures（剪枝回填）；全量 462 examples 0 failures 4 errors。仍未做：--github/--branch/--ref/--glob 组合语义、--cooldown、add --skip-install 的探针行、多 requirement 与 eval_gemfile 场景；4 个依赖 racc 的旧夹具仍受本机 msys Low-IL 阻塞。 

**2026-11-17 二十三补（gem 下载 403）**：`downloader.cr` 新增 `ForbiddenDownloadError`（status 5、`error_class_name` 为 `Bundler::HTTPError`），403 下载按 `Retry` 打三行 `Retrying download gem … (2/4|3/4|4/4)` 后抛错；`installer.cr` 拼 `An error occurred while installing <gem> (<ver>), and Bundler cannot continue.` + `In Gemfile:` 树并包成 `InstallError`(5)；`commands_install.cr` 用 `early_fetch`/`flush_early_fetch` 在首次重试通知时提前释放挂起的 `Fetching <gem>` 行，使 stdout 顺序与参考**逐字相同**。新 spec `m7_forbidden_download_spec.cr` 1/0（本地 `HTTP::Server` 服务真实索引、仅 `/gems/` 与 `/quick/` 回 403，断言 5 个空行尾），负对照 1 failure，全量 614 examples 0 failures 4 errors。仍未做：参考在 `Bundler::HTTPError` 之后打印的 ~20 行 Ruby 回溯不复刻（不做全量输出差分）、`Bundler::Retry` 的 jitter 未建模、`/quick/` 与 `/gems/` 的 403 未分别验证。 

**2026-11-19（task-36 补记）：path 源默认 glob 已对齐 `{,*,*/*}.gemspec`（A/B/E 命中、C/E2 未命中并按 `source at \`vendor/mono\`` 归属）；B/C 差分双 profile 与 10 项回归全绿。L158 仍未清零：git 三族（tag/submodules/glob）受 Low-IL `0xC0000022` 阻塞，私有 source 鉴权与磁盘错误只能 spec/未验证，默认 glob 深度上限未逐层铺夹具。复选框保持 `[ ]`。** 

**2026-11-19（task-39 漂移校正）：“默认 glob 深度上限未逐层铺夹具”已过期——默认已对齐且 C 负例存在；仍缺 E2（d1/d2）与更深的逐层夹具。复选框保持 `[ ]`。** 

**2026-11-20（task-44a 补记）：`check` 重写保留 PATH/GIT/PLUGIN SOURCE 段与既有 CHECKSUMS，Gemfile 无 `source` 行时 GEM 段不带 `remote:`；新 2 夹具 + 2 examples 双 profile 全绿，负对照 0 passed/2 failed。复选框保持 `[ ]`。

**（2026-11-20（task-44b 补记）：PATH 源身份不含 `glob:`（两侧都展开为绝对路径再比），`glob` 变化是否重解改由「锁侧 path+glob 下可见 gemspec 的 name/version 集」判定；frozen `check` 只在可见集真变时报 16（4.0.24）/ 1（2.7.2），glob-only 变化 exit 0；新增桥接 op `load_gemspec_dir_specs`，4 夹具 + spec 重写双 profile 全绿，负对照 0 passed/4 failed；复选框保持 `[ ]`。） 

**2026-11-20（task-46 补记）：PATH 源改为按 gemspec 自身 name 匹配（`source/path.rb:159-179`），桥 `load_gemspec_dir` 增 `name` 参数、未命中即报错，不再用首个 gemspec 伪造同名 spec；PLUGIN 源未命中归属改为参考串 `plugin source for <type> with uri <uri>`（`plugin/api/source.rb:293-296`）；2 新夹具（`path-source-missing-gem`/`plugin-source-missing-gem`，断言不写锁）双 profile PASS，负对照双 profile 均 FAIL；GIT 归属未验证。复选框保持 `[ ]`。** 

**2026-11-21（判据重写，判据见 L155 的同类记录）：已实现且有证据——差分：install-local、install-local-vendor-cache、install-local-index-unreachable、path-glob-monorepo、path-glob-default-root、path-glob-default-nested、path-glob-default-deep-miss、path-source-missing-gem、plugin-source-missing-gem、lock-preserve-crlf、path-gemspec-bump-reresolves、check-frozen-path-gemspec-bump、path-locked-glob-wins；spec：m7_source_lock_options_spec（5）、m7_authentication_errors_spec（4）、m7_installed_discovery_spec（23）、m7_lockfile_line_endings_spec（4）、m7_filesystem_error_mapping_spec（12）、m7_install_failure_spec（4）（复跑：`crystal spec spec/<name>.cr`；差分 `CELERITE_BIN=bin/celerite.exe bash script/differential <夹具名>`，双 profile 追加 `BUNDLER_REF_VERSION=2.7.2`。）。仍缺（真未实现）——私有 source 的 `~/.gemrc`、`WWW-Authenticate: Basic` 与代理 CONNECT 401 未做；`cache`/`package` 对 monorepo glob 源的复制未覆盖；GIT 未命中归属只在 spec 级（`source/git.rb:92-102` `uri_with_specifiers`）。本机不可验证——git tag/submodules/glob 三族（夹具 git-tag、git-glob、git-submodules 在 Crystal 进程树下撞 msys `sh.exe` 的 `NtCreateDirectoryObject … 0xC0000022`）；磁盘 ENOSPC/EROFS/EPERM 真机注入未复现，`filesystem_access` 仍有未接映射的调用点。不勾选依据：git 三族无法在本机取证，鉴权与磁盘注入未实现。** 

**2026-11-21（task-84 补记）：`cache`/`package` 对工程外 `path` 源的整目录复制已实现——参考 `source/path.rb:84-96` 在 `cache_all` 打开（4.x 默认 true，`settings.rb:88`）且源在工程外时 `rm_rf` 后 `cp_r` 到 `<cache>/<gem name>/` 并 `touch .bundlecache`，工程内源跳过；我方 `run_cache` 原先只拷 `#{full_name}.gem`。装具新增 `sibling/`（夹具目录下 `sibling/<rel>` 复制到 `<sandbox>/<rel>`，供工程外 path 源夹具使用）。差分 `cache-all-path` 4.0.24 PASS、2.7.2 `deferred-2.7.2`（2.7.2 的 `cache` 固定写 `cache_all: false`，不复制）；`cache-no-all-path` 双 profile PASS；负对照 `dab70e3` 上 `cache-all-path` 报 `Only in SANDBOX/project/vendor/cache: pgem`。`glob:` 多 gemspec 的 path 源复制本轮未取 oracle，仍挂账。** 

**2026-11-21（task-85 补记）：`~/.gemrc` 的 `:http_proxy` 参考会读——`fetcher.rb:262`/`:313-316` 取 `Gem.configuration[:http_proxy]`，`:no_proxy` 直接关闭代理；实测优先级 gemrc > `http_proxy` env >（`.bundle/config` 的 `proxy`/`http_proxy` 参考根本不用，我方仍读，记为已声明差异）。我方 `Proxy.resolve` 已补 gemrc 解析（键可写 `:http_proxy` 或 `http_proxy`），装具新增 `home/`（夹具 `home/<rel>` 落到两侧 `$HOME`）。差分 `lock-gemrc-proxy`（exit 17，无锁）与 `lock-gemrc-no-proxy`（exit 0）双 profile PASS，负对照 `37ede89` 上前者 FAIL（`celerite=0`、`Gemfile.lock` 被写出）。另注：`~/.gemrc` 的 `:sources` 参考全库仅在 `plugin.rb:8` 里作为文档串出现，**不读**，故不列为缺口。** 

**2026-11-21（task-87 补记）：install/update/add 现按参考 `Runtime#cache` 刷新工程内 `vendor/cache`（`cli/install.rb:52-53`、`cli/update.rb:82`、`cli/add.rb:29`；`--no-cache`、frozen、目录不存在时跳过），逐包打印 `  * <file>.gem`；装具新增 `file-exists` 断言原语。`cache`/`package` 对 monorepo glob 源的复制仍挂账。** 

**2026-11-21（task-88 补记）：首次 `bundle install` 已能把工程外 `path` 源整目录复制进 `vendor/cache`（此前只在已有锁时才复制）；`Bundled gems are installed into` 对绝对 `BUNDLE_PATH` 改为保留配置原样（含反斜杠），相对值仍补 `./`。** 

**2026-11-21（task-97 补记）：`BUNDLE_ONLY`/`settings[:only]` 已按 `groups - without - optional + with` 与 `only` 求交（安装/列表/check 只看交集，锁文件仍记全量）；`update --all` 在 `BUNDLE_WITHOUT` 下补印 `Gems in the group 'x' were not updated.` 且不再安装被排除组。差分 4.0.24 6/0、2.7.2 4/0，负对照 0/4。** **（task-102：check 自愈 PATH 段缺 spec/版本漂移，5 形状手工 oracle 见 `docs/compat-evidence/2026-11-21.md`。）** **（回修：仅路径段真实漂移才宣告解析；新增 C 形态护栏夹具。）**

## 2026-11-23：path 源 gemspec glob 的逐层深度边界（task-145）

### oracle

path 源默认 glob 相对**路径源根目录**展开，四种目录层数各取一形，双 profile 逐字同判：

| 夹具 | 布局（相对 path 源根 `vendor/mono`） | 子目录层数 | exit | 结果 |
|---|---|---|---|---|
| `path-glob-default-root` | `mono_a.gemspec` | 0 | 0 | 命中，PATH 段 `remote: vendor/mono` + `specs: mono_a (0.1.0)` |
| `path-glob-depth-one` | `d1/mono_a.gemspec` | 1 | 0 | 命中，锁全文等于同深度 `gems/` 形态 |
| `path-glob-default-nested` | `gems/mono_a.gemspec` | 1 | 0 | 命中，锁全文逐字断言 |
| `path-glob-depth-two` | `d1/d2/mono_a.gemspec` | 2 | 7 | **未命中**，stderr `Could not find gem 'mono_a' in source at \`vendor/mono\`.` |
| `path-glob-default-deep-miss` | `gems/mono_a/mono_a.gemspec` | 2 | 7 | 未命中，路径源归属文案同上 |
| `path-glob-depth-three` | `d1/d2/d3/mono_a.gemspec` | 3 | 7 | 未命中，路径源归属文案同上 |

边界判据：**命中 ≤ 1 层子目录，≥ 2 层未命中**。与默认 glob 的三支展开一一对应——`{,*,*/*}.gemspec` 展开为 `.gemspec`（字面名）、`*.gemspec`（0 层）、`*/*.gemspec`（1 层），第 2 层起无任何分支可达，故深度是**硬上限**而非贪心/递归搜索。

`d1` 与 `gems` 两种目录名同深度同判，说明命中与否只取决于**层数**，与目录字面名无关（`path-glob-monorepo` 的显式 glob `gems/*/*.gemspec` 命中 2 层则是另一种形态：显式 glob 可越默认上限）。

### 参考锚点

- `bundler-4.0.24/lib/bundler/source/path.rb:14` `DEFAULT_GLOB = "{,*,*/*}.gemspec"`；`:19` `@glob = options["glob"] || DEFAULT_GLOB`。
- `bundler-4.0.24/lib/bundler/source/path.rb:159-164` `load_spec_files`：目录存在则 `SharedHelpers.glob_files_in_dir(@glob, expanded_path).sort_by { |p| -p.split(File::SEPARATOR).size }`，逐文件 `load_gemspec`，不做递归下降。
- `bundler-4.0.24/lib/bundler/shared_helpers.rb:242-246` `glob_files_in_dir(glob, base_path)` → `Dir.glob(glob, base: base_path)`，即 glob 相对路径源根求值。
- `bundler-4.0.24/lib/bundler/source/path.rb:48` 仅当 `@glob != DEFAULT_GLOB` 才把 `glob:` 写进锁；`:52-54` `to_s` = ``source at `<path>` ``（未命中归属文案的来源）。

### 实现位置

- `src/celerite/resolution.cr:2298` `DEFAULT_GLOB = "{,*,*/*}.gemspec"`（注释 `:2295-2297` 锚 `source/path.rb:14`）；`:2296` 默认值不落锁；`:2310-2311`、`:2320-2321` 非默认才追加 `glob` 选项。
- `src/celerite/resolution.cr:613-617` `load_source_gem_spec` → `@bridge.not_nil!.load_gemspec_dir(dir, glob || DEFAULT_GLOB, name)`（显式传参，不走桥 fallback）。
- `src/celerite/resolution.cr:1457`、`:1679` 锁侧/源侧 `section.option("glob").as?(String) || DEFAULT_GLOB`；`:1460` `load_gemspec_dir_specs`；`:2086` 取源 glob。
- `assets/bridge/server.rb:564` `SOURCE_DEFAULT_GLOB`（注释 `:560-563` 要求与 `Resolution::DEFAULT_GLOB` 同步）；`:574-575`、`:601-604` `Dir.glob(File.join(dir, glob))` + 按路径段数降序，与参考同形；`:614` 另一处同法。

### 证据

- 新增夹具双 profile 原始结果行：`PASS path-glob-depth-one (exit=0)`、`PASS path-glob-depth-two (exit=7)`、`PASS path-glob-depth-three (exit=7)`，每个两侧均为 `differential (4.0.24): 1 passed, 0 failed, 0 skipped (documented deferrals)` 与 `differential (2.7.2): 1 passed, 0 failed, 0 skipped (documented deferrals)`，`harness-exit=0`。
- 新夹具断言组合：`file-equals-4.0.24` / `file-equals-2.7.2`（`path-glob-depth-one`，锁全文逐字）、`stderr-contains`（`depth-two`/`depth-three`，路径源归属文案）、`file-absent`=`Gemfile.lock`（`depth-two`/`depth-three`，证未命中时**不写锁**）、stdout 逐字与项目树路径比较（装具默认，两侧同判）。
- 既有三个 path-glob 夹具复跑未受影响：`path-glob-default-root` exit 0、`path-glob-default-nested` exit 0、`path-glob-default-deep-miss` exit 7，4.0.24 与 2.7.2 双 profile 各 `1 passed, 0 failed`。
- `spec/m7_path_glob_default_spec.cr` 已在 spec 级覆盖 0 层命中与 2 层未命中；本轮补的是**差分级逐层夹具**（`docs/compat-evidence/2026-11-19.md:996` 挂账的「未为每个深度单独建夹具」）。
- 本条同时结清本文档 `:25`（task-39 漂移校正）遗留的「仍缺 E2（d1/d2）与更深的逐层夹具」：E2 对应 `path-glob-depth-two`（exit 7），更深对应 `path-glob-depth-three`（exit 7），oracle 表 E 行的 `d1/` 目录名形态对应 `path-glob-depth-one`（exit 0）。上行原文保留为历史记录，不删改。

### 已声明差异

- **本轮未发现新的 cel/参考分歧**：三个深度上双方 exit 与 stderr 判据一致，未改任何产品代码。
- 实测与既有 oracle 一致，无口径修正：`docs/compat-evidence/2026-11-19.md:979` 记 E2（`vendor/mono/d1/d2/mono_a.gemspec`）为 exit 7，本轮 `path-glob-depth-two` 同名同深同判；`:978` 记 E 行（`vendor/mono/d1/mono_a.gemspec`）为 exit 0，本轮 `path-glob-depth-one` 复现。task-36 的 oracle 表未把 E2 记成命中，本轮不涉及对该表的更正。
- 沿用 task-36 已声明差异，未在本轮重测：仅 PATH 归属改 `source at`，GIT/PLUGIN 未命中仍为 rubygems 文案；`file://` 参考索引须含 `specs.4.8.gz`；私有 source 鉴权与磁盘错误未验证；本机 git 族仍受 Low-IL `0xC0000022` 限制。
- 未覆盖：显式 `glob:` 越过默认上限的逐层形态只由 `path-glob-monorepo`（`gems/*/*.gemspec` 命中 2 层）单点代表，未逐层铺；`cache`/`package` 对多 gemspec path 源的复制仍未取 oracle。未重跑全量 `crystal spec` 与全量差分。
## 2026-11-23：M7-5 剩余证据缺口清单（task-160）

本节按 M7-5 任务陈述逐项列「已有证据 / 仍缺什么 / 本机可否验证」。只做清单，不改代码、不改夹具。

### 1. Git tag

- 已有证据：夹具 `fixtures/differential/git-tag`（提交 `4237b06`「test(M7 task-5): add differential fixtures for git tag and glob sources」）；`spec/git_source_spec.cr`。
- 仍缺：该夹具**当前双 profile 的原始 PASS 行**。本任务未在证据文件中找到 task-154（git-init 桩修复）之后 `git-tag` 的复跑记录。
- 本机可否验证：**可**（本地 `file://` git 源；git 装具已修）。需一次定向差分复跑取原始输出，本轮未跑。

### 2. Git submodules

- 已有证据：夹具 `fixtures/differential/git-submodules`；两个 profile 均置 `deferred-2.7.2` / `deferred-4.0.24`（实测计数：2.7.2 共 26 个、4.0.24 共 5 个，`git-submodules` 同时在其中）；提交 `254e493`「test(M7 task-3): add git submodules fixture」。`docs/roadmap-evidence/M7-5-sources-platforms.md` 已记为 documented SKIP。
- 仍缺：**能取到 oracle 的宿主**。参考侧（Bundler 4.0.24）在 git ≥ 2.38 上对 submodule 的 file 传输被 `protocol.file.allow` 策略阻断（本机 git 2.55.0.windows.3），故 oracle 拿不到，不是我方缺陷。
- 本机可否验证：**否**（参考侧阻断）。改动 `protocol.file.allow=always` 属改参考侧环境，取到的 oracle 不具代表性，不建议。

### 3. Git glob

- 已有证据：task-156 修好并**双 profile PASS**；夹具 `fixtures/differential/git-glob`；`spec/m7_git_source_glob_spec.cr`；证据节见 `docs/compat-evidence/2026-11-23.md` 的「GIT 源自定义 glob 的 gemspec 加载（task-156）」。
- 仍缺：无（就本行陈述的 git glob 覆盖面而言已闭合）。
- 本机可否验证：**可**，且已验证。

### 4. 多个 gemspec

- 已有证据：`fixtures/differential/path-glob-monorepo`（显式 glob `gems/*/*.gemspec` 命中 2 层，单点代表）；`fixtures/differential/env-gemspec`；`spec/m7_path_glob_default_spec.cr`；`docs/roadmap-evidence/M7-5-sources-platforms.md` 的 task-145 节。
- 仍缺：该节自述「`cache`/`package` 对多 gemspec path 源的复制仍未取 oracle」；显式 `glob:` 越过默认上限的**逐层形态**只有 `path-glob-monorepo` 单点代表，未逐层铺。
- 本机可否验证：**可**（纯本地 `path` 源，无需网络与 git）。

### 5. monorepo

- 已有证据：`fixtures/differential/path-glob-monorepo`（同一 path 源下多子目录多 gemspec）。
- 仍缺：monorepo 形态下 `lock`/`install`/`cache` 的**完整矩阵**（当前只覆盖锁与命中判定）。
- 本机可否验证：**可**。

### 6. 私有 source 鉴权

- 已有证据：**裸状态码**的 401/403 映射已实现并有 spec —— `spec/m7_authentication_errors_spec.cr`（`describe "private source authentication errors"` 四例：无凭据 401 → `AuthenticationRequiredError`、错凭据后 401 → `BadAuthenticationError`、403 → `AuthenticationForbiddenError`，全部 status 17 / wrap）；实现侧 `src/celerite/downloader.cr:250-253`、`src/celerite/compact_index/cache.cr:189-190`、`src/celerite/errors.cr:271-300`；凭据来源 `src/celerite/config.cr:519` 的 `credentials_for`。另 `spec/m7_source_index_missing_spec.cr`。
- 仍缺（两条，性质不同）：
  1. **差分级 oracle**：`fixtures/differential/` 下无任何以 401/403 为判据的夹具（实测按 `command` 内容检索 `401|403|auth` 零命中；仅有 `lock-gemrc-proxy` / `lock-gemrc-no-proxy`，那是 `~/.gemrc` 代理，不是鉴权）。spec 用的是 spec 内自建 `HTTP::Server`（`spec/m7_authentication_errors_spec.cr:10-23`），只在本进程内证明映射，不与参考侧对照。
  2. **真未实现（账本已声明）**：`docs/compat-claims/README.md:231` 的 `C-M7-5-018` 记为「`~/.gemrc` 凭据源、`WWW-Authenticate: Basic` 与代理 CONNECT 后的 401 尚未实现」，状态 `未实现`。本轮核实：`src/**/*.cr` 检索 `WWW-Authenticate` **零命中**，`src/celerite/proxy.cr` 只解析 `~/.gemrc` 的 `:http_proxy` / `:no_proxy`（`proxy.cr:66-92`），不读凭据条目 —— 与该断言一致。
- 本机可否验证：**第 1 条可**（本地起带 401/403 的 HTTP 服务即可造夹具），**第 2 条否**（属功能缺失，非验证问题）。补充：`script/http_index_server.js` 目前只有 `writeHead(404)` 与 `writeHead(200)` 两处（`script/http_index_server.js:17`、`:21`），**不含自定义状态码参数**，故造 401/403 夹具需另写服务或改该脚本（改脚本越出本任务只读范围，本轮未做）。

### 7. 离线安装

- 已有证据：`install-local-no-cache`、`install-local-vendor-cache`、`install-local-vendored-install`、`vendor/cache` 刷新（task-87）、`install-unreachable-source-with-cache`（task-157）、`lock-missing-spec-row`（task-149）、`cache-*` 系列；`spec/m7_vendor_cache_spec.cr`、`spec/m7_install_app_cache_spec.cr`。
- 仍缺：本任务未发现明确缺口条目；覆盖面已较厚（若要求逐条对齐参考的 `--local` 语义矩阵，需一次专门盘点，本轮未做）。
- 本机可否验证：**可**，且大部分已验证。

### 8. 磁盘错误与中断清理

- 已有证据：`FilesystemErrors.map` 已落地；`spec/m7_filesystem_errors_spec.cr`、`spec/m7_filesystem_error_mapping_spec.cr`。
- 仍缺：**差分级**的磁盘错误夹具（如只读目录 / 空间不足下的退出码与文案对齐）；**中断清理**（install 被 Ctrl-C/终止时对半成品 `bundle/` 与临时文件的清理）无任何 spec 或夹具证据。
- 本机可否验证：磁盘错误**部分可**（只读目录可造；ENOSPC 需配额/虚拟盘，本机未验证）；中断清理**难**（Crystal 在 Windows 上 `Signal` trap 未实现，`docs/compat-report.md` 已声明该边界），且需可控的长时间 install 窗口才能稳定命中，本轮未做。

### 9. Linux gnu/musl 与多 Ruby ABI

- 已有证据：本机为 Windows x64-mingw-ucrt 单 ABI；`docs/compat-report.md` 已声明宿主限制。
- 仍缺：Linux glibc/musl 平台变体选择、多 Ruby（3.x/4.x）ABI 派生与锁定。
- 本机可否验证：**否**。需 Linux 宿主或容器，且需多 Ruby 安装（本机 `C:\Ruby40-x64` 只有 ruby 4.0.6 一套）。

### 汇总（本机可否验证）

| 条目 | 本机可否验证 |
|---|---|
| git tag | 可（需一次定向复跑） |
| git submodules | 否（参考侧 protocol.file.allow 阻断） |
| git glob | 可（已验证，task-156） |
| 多个 gemspec | 可（`cache`/`package` 多 gemspec 复制未取 oracle） |
| monorepo | 可 |
| 私有 source 鉴权 | 裸 401/403 映射可（但无差分夹具）；`WWW-Authenticate`/gemrc 凭据/CONNECT 后 401 属未实现，不可验证 |
| 离线安装 | 可（覆盖面已厚） |
| 磁盘错误 | 部分可（ENOSPC 未验证） |
| 中断清理 | 难（Windows 无 Signal trap），未验证 |
| Linux gnu/musl + 多 Ruby ABI | 否（需 Linux 宿主与多 Ruby） |

## 2026-11-23：M7-5 行的闭合判据审计（task-192）

### 审计口径

- 范围：只读审计 `docs/compat-claims/M7-5-sources-platforms.md`（33 条断言）、本文件既有流水与 `fixtures/differential/`；本轮只追加文档，未改 `src/`、`spec/`、`fixtures/`、`script/`、`docs/compat-claims/`。
- 判据现跑环境：worktree `C:\temp\celerite-t192`（`954f2d5`）；`New-Item -ItemType Directory -Force bin` 后 `crystal build src/cli.cr -o bin/celerite.exe`（EXIT 0，仅 2 条 `File.executable?` 弃用警告）；`PATH` 前置 `C:\msys64\usr\bin;C:\msys64\ucrt64\bin;C:\Ruby40-x64\bin;`，`TMPDIR=/c/temp`，`CELERITE_BIN=C:\temp\celerite-t192\bin\celerite.exe`；差分默认 4.0.24，`git-tag` 另跑 `BUNDLER_REF_VERSION=2.7.2`；spec 的 `TMPDIR`/`TMP`/`TEMP`/`HOME`/`USERPROFILE`/`CRYSTAL_CACHE_DIR` 全指 `C:\temp\celerite-t192\.tmp-crystal`（距盘符 33 字符，≤67）。
- 结论三档：`可勾` = 该分句语义已有可执行判据且本轮或既有记录在 4.0.24（必要时含 2.7.2）通过；`不可勾（缺 N 项）` = 至少一项判据缺 oracle / 缺实现 / 缺判据；`本机不可验证` = 判据存在但本机物理上无法产出 oracle。
- 引用纪律：本节只引断言 ID、证据节标题与夹具名，不引 roadmap 行号或本文件行号。

### 九个分句的判定

| # | 分句 | 结论 | 依据（断言 / 证据节 / 夹具） | 缺口是什么 | 本机可否补 |
|---|---|---|---|---|---|
| ① | Git tag | **可勾** | `C-M7-5-003`（状态「未验证」，**已过期**）；证据节「GIT 源自定义 glob 的 gemspec 加载（task-156）」的同族回归清单；夹具 `git-tag`（本轮 4.0.24 与 2.7.2 均 `PASS (exit=0)`） | 无判据缺口；欠账是断言状态未随 task-156 更新 | 能，且本轮已补跑 |
| ② | Git submodules | **不可勾（缺 1 项）** | `C-M7-5-004`（未验证）；夹具 `git-submodules`（本轮 4.0.24 `SKIP`，deferred） | 缺 oracle：参考侧 git ≥2.38 拒绝 submodule 的 `file` transport（`fatal: transport 'file' not allowed`），我方即便修好也无可比基准 | 不能：参考侧阻断；改 `protocol.file.allow=always` 属改参考环境，取到的 oracle 不具代表性 |
| ③ | Git glob | **可勾** | `C-M7-5-003`（未验证，已过期）；证据节「GIT 源自定义 glob 的 gemspec 加载（task-156）」（已记双 profile PASS）；夹具 `git-glob`（本轮 4.0.24 `PASS (exit=0)`） | 无判据缺口；同上，状态待改 | 能，且本轮已复跑 |
| ④ | 多个 gemspec | **可勾** | `C-M7-5-006`/`007`/`011`/`033`（均已实现）；证据节「多 gemspec path 源的 cache/package 与显式深层 glob（task-187）」；夹具 `path-glob-monorepo`、`path-cache-multi-gemspec`、`path-package-multi-gemspec`（本轮均 `PASS (exit=0)`） | 无行级缺口；余量是 2.7.2 上两条 path 夹具记 deferred（2.7.2 的 `cache` 固定 `cache_all: false`，两侧都不复制） | 能 |
| ⑤ | monorepo | **可勾** | `C-M7-5-002`/`005`/`006`/`009`/`033`（均已实现）；证据节「path 源 gemspec glob 的逐层深度边界（task-145）」与 task-187 节；夹具 `path-glob-monorepo`、`path-glob-explicit-deep`（本轮均 `PASS (exit=0)`） | 无行级缺口；`lock`/`install`/`cache` 全矩阵未逐格铺，属余量 | 能 |
| ⑥ | 私有 source 鉴权 | **不可勾（缺 1 项）** | `C-M7-5-014`/`015`/`016`（已实现）；`C-M7-5-018`（**未实现**）；证据节「私有 source 的 401/403 差分夹具与 http-status 装具能力（task-186）」；夹具 `auth-401-no-credentials`（本轮 `PASS (exit=17)`） | 缺实现：`~/.gemrc` 凭据源、`WWW-Authenticate: Basic` 质询、代理 `CONNECT` 后的 401 三形态均未做，且无 oracle | 能，但需改 `src/` 并新增 401/407 桩服务，属实现工作，越出本轮只读范围 |
| ⑦ | 离线安装 | **可勾** | `C-M7-5-019`/`020`/`021`/`022`/`023`（均已实现）；证据节「不可达源 + vendor/cache 时的 install 退出码（task-157）」；夹具 `install-local-vendor-cache`（`PASS (exit=0)`）、`install-local-no-cache`（`PASS (exit=7)`）、`install-local-new-dep-not-installed`（`PASS (exit=7)`） | 无行级缺口；`--local` + git 源、`--local` + `--frozen`、真实 https 离线、多平台 `vendor/cache` 未验证 | 能 |
| ⑧ | 磁盘错误与中断清理 | **不可勾（缺 2 项）** | 磁盘错误：`C-M7-5-024`/`025`/`027`/`028`/`029`（均已实现，**全部只有 spec 级**）；中断清理：无任何断言、无 spec、无夹具 | 缺判据：磁盘错误无差分级 oracle（只读锁文件是唯一真机形态，ENOSPC/EROFS/EPERM 未真机复现）；中断清理连实现证据都没有——`src/celerite/cli/commands_install.cr` 的 `Signal::INT.trap` 只在 `{% unless flag?(:windows) %}` 分支内（转发给 `bundle exec` 子进程），Windows 安装中断路径无清理契约；`src/celerite/installer.cr` 只做「重跑时清掉上次残留目标」的自愈 | 磁盘错误：部分能（只读目录可造；ENOSPC 需配额盘，不能）；中断清理：不能（Windows 无 `Signal::INT.trap`，且需可控长安装窗口才能稳定命中） |
| ⑨ | Linux gnu/musl 和多 Ruby ABI 验证 | **本机不可验证（缺 2 项）** | `C-M7-5-030`、`C-M7-5-031`（均未验证）；证据节「M7-5 剩余证据缺口清单（task-160）」；夹具 `multi-platform-lock`（本轮 `PASS (exit=0)`，但只跑宿主单 ABI）；`spec/gem/platform_spec.cr` 本轮 `16 examples, 0 failures` | 只能靠别平台验证：无 Linux 宿主/容器，无第二套 Ruby ABI（本机仅 `C:\Ruby40-x64` 的 `ruby 4.0.6 [x64-mingw-ucrt]`）；`BUNDLER_REF_VERSION=2.7.2` 换的是参考 Bundler 版本而非 ABI。**不记入「已声明差异」**——账本该列仍为 0，本轮未新增差异条目 | 不能：需 Linux 宿主（gnu 与 musl 两套）与多 Ruby 安装 |

### 33 条断言的状态表（只列不改）

| 断言 | 状态 | 是否有可执行判据 | 判据现在还能不能跑 |
|---|---|---|---|
| `C-M7-5-001` | 已实现 | 有：差分 `add-git`、`add-ref` | 未复跑；夹具在 |
| `C-M7-5-002` | 已实现 | 有：spec `m7_source_lock_options_spec.cr` + 差分 `path-glob-monorepo` | 夹具本轮 PASS；spec 未复跑 |
| `C-M7-5-003` | 未验证 | 有：差分 `git-tag`、`git-glob` | **本轮可跑且 PASS**（`git-tag` 双 profile、`git-glob` 4.0.24）→ 状态已过期 |
| `C-M7-5-004` | 未验证 | 有：差分 `git-submodules` | 可跑，但两侧 SKIP（本轮 4.0.24 `SKIP`） |
| `C-M7-5-005` | 已实现 | 有：spec `m7_git_source_reuse_spec.cr` | 未复跑 |
| `C-M7-5-006` | 已实现 | 有：差分 `path-glob-monorepo` + spec | 夹具本轮 PASS |
| `C-M7-5-007` | 已实现 | 有：3 个 `path-glob-default-*` + spec | 未复跑；夹具在 |
| `C-M7-5-008` | 已实现 | 有：`path-source-missing-gem`、`plugin-source-missing-gem` + spec | 未复跑 |
| `C-M7-5-009` | 已实现 | 有：4 个夹具（`path-gemspec-bump-reresolves` 等） | 未复跑 |
| `C-M7-5-010` | 已实现 | 有：3 个夹具 + spec | 未复跑 |
| `C-M7-5-011` | 已实现 | 有：4 个夹具 + 2 spec | `path-cache-multi-gemspec` 本轮 PASS |
| `C-M7-5-012` | 已实现 | 有：`install-refreshes-app-cache` + spec | 未复跑 |
| `C-M7-5-013` | 已实现 | 有：`install-path-source-app-cache-first` + spec | 未复跑 |
| `C-M7-5-014` | 已实现 | 有：`auth-401-no-credentials`、`auth-401-bad-credentials` + spec | 前者本轮 PASS（exit=17） |
| `C-M7-5-015` | 已实现 | 有：`auth-403-index` + spec | 未复跑 |
| `C-M7-5-016` | 已实现 | 有：`auth-403-download` + spec | 未复跑 |
| `C-M7-5-017` | 已实现 | 有：`lock-gemrc-proxy`、`lock-gemrc-no-proxy` + spec | 未复跑 |
| `C-M7-5-018` | **未实现** | **无独立判据**（所引 spec 只覆盖已实现三档） | 不可跑（无 oracle） |
| `C-M7-5-019` | 已实现 | 有：3 个 `install-local-*` + spec | `install-local-no-cache` 本轮 PASS（exit=7） |
| `C-M7-5-020` | 已实现 | 有：`install-local-vendor-cache` + spec | 本轮 PASS（exit=0） |
| `C-M7-5-021` | 已实现 | 有：`install-local-new-dep-not-installed` + spec | 本轮 PASS（exit=7） |
| `C-M7-5-022` | 已实现 | 有：仅 spec `m7_prefer_local_spec.cr` | 未复跑 |
| `C-M7-5-023` | 已实现 | 有：`install-local-vendor-cache` + spec | 本轮 PASS（夹具部分） |
| `C-M7-5-024` | 已实现 | 有：仅 spec `m7_filesystem_errors_spec.cr` | 本轮 PASS（与 025 合并 14 examples / 0 failures） |
| `C-M7-5-025` | 已实现 | 有：仅 spec `m7_filesystem_error_mapping_spec.cr` | 本轮 PASS（同上） |
| `C-M7-5-026` | 已实现 | 有：`lock-preserve-crlf` + spec | 未复跑 |
| `C-M7-5-027` | 已实现 | 有：仅 spec `m7_install_failure_spec.cr` | 未复跑 |
| `C-M7-5-028` | 已实现 | 有：仅 spec `m7_install_failure_spec.cr` | 未复跑 |
| `C-M7-5-029` | 已实现 | 有：`install-bundle-layout` + spec | 未复跑 |
| `C-M7-5-030` | 未验证 | 有：仅 spec `spec/gem/platform_spec.cr` | 本轮 PASS（16 examples），但只证明平台字符串归一 |
| `C-M7-5-031` | 未验证 | 有：3 个 `multi-platform-*` + spec | `multi-platform-lock` 本轮 PASS（单 ABI） |
| `C-M7-5-032` | 已实现 | 有：`add-strict` + spec | 未复跑 |
| `C-M7-5-033` | 已实现 | 有：`path-glob-explicit-deep`、`path-glob-explicit-deep-miss` | 前者本轮 PASS（exit=0） |

合计：已实现 28、未验证 4（`003`/`004`/`030`/`031`）、未实现 1（`018`）、已声明差异 0。

### `未实现 1` 与 `未验证 4` 的收口判断

| 断言 | 能否在本机收口 | 理由 |
|---|---|---|
| `C-M7-5-003`（未验证） | **能，且本轮已收口** | `git-tag` 4.0.24 `PASS (exit=0)`、2.7.2 `PASS (exit=0)`；`git-glob` 4.0.24 `PASS (exit=0)`（task-156 节已记 2.7.2 亦 PASS）。建议下一轮把状态改为「已实现」，判据保留两条夹具；本轮只读，未改 claims。 |
| `C-M7-5-004`（未验证） | 不能 | 参考侧 git ≥2.38 对 submodule 的 `file` transport 直接拒绝，oracle 取不到；绕过需改参考环境，证据不具代表性。 |
| `C-M7-5-018`（未实现） | 不能（属实现缺口，不是验证缺口） | 需新增 `~/.gemrc` 凭据读取、`WWW-Authenticate: Basic` 解析与 `CONNECT` 后 401 分派，并各配 401/407 桩；越出本轮只读范围。 |
| `C-M7-5-030`（未验证） | 不能 | 需 Linux 宿主或容器分别跑 gnu 与 musl 平台变体；本机只有 Windows `x64-mingw-ucrt`。 |
| `C-M7-5-031`（未验证） | 不能 | 需第二套 Ruby ABI；本机仅 `C:\Ruby40-x64` 的 `ruby 4.0.6 [x64-mingw-ucrt]`，`BUNDLER_REF_VERSION` 不改变 ABI。 |

### 抽跑记录（12 个差分夹具 + 2 次 spec，覆盖全部九个分句）

| 判据 | profile | 原始结果 | 覆盖分句 |
|---|---|---|---|
| `bash script/differential git-tag` | 4.0.24 | `PASS git-tag (exit=0)`；`1 passed, 0 failed, 0 skipped` | ① |
| `bash script/differential git-tag`（`BUNDLER_REF_VERSION=2.7.2`） | 2.7.2 | `PASS git-tag (exit=0)`；`1 passed, 0 failed, 0 skipped` | ① |
| `bash script/differential git-glob` | 4.0.24 | `PASS git-glob (exit=0)`；`1 passed, 0 failed, 0 skipped` | ③ |
| `bash script/differential git-submodules` | 4.0.24 | `SKIP git-submodules`（deferred：参考侧 `protocol.file.allow` 阻断）；`0 passed, 0 failed, 1 skipped` | ② |
| `bash script/differential path-glob-monorepo` | 4.0.24 | `PASS path-glob-monorepo (exit=0)` | ④⑤ |
| `bash script/differential path-glob-explicit-deep` | 4.0.24 | `PASS path-glob-explicit-deep (exit=0)` | ④⑤ |
| `bash script/differential path-cache-multi-gemspec` | 4.0.24 | `PASS path-cache-multi-gemspec (exit=0)` | ④ |
| `bash script/differential path-package-multi-gemspec` | 4.0.24 | `PASS path-package-multi-gemspec (exit=0)` | ④ |
| `bash script/differential auth-401-no-credentials` | 4.0.24 | `PASS auth-401-no-credentials (exit=17)` | ⑥ |
| `bash script/differential install-local-vendor-cache` | 4.0.24 | `PASS install-local-vendor-cache (exit=0)` | ⑦ |
| `bash script/differential install-local-no-cache` | 4.0.24 | `PASS install-local-no-cache (exit=7)`（stderr contains-only，声明归一化 N10） | ⑦ |
| `bash script/differential install-local-new-dep-not-installed` | 4.0.24 | `PASS install-local-new-dep-not-installed (exit=7)`（stderr contains-only，N10） | ⑦ |
| `bash script/differential multi-platform-lock` | 4.0.24 | `PASS multi-platform-lock (exit=0)` | ⑨ |
| `crystal spec spec/m7_filesystem_errors_spec.cr spec/m7_filesystem_error_mapping_spec.cr` | — | `14 examples, 0 failures, 0 errors, 0 pending` | ⑧ |
| `crystal spec spec/gem/platform_spec.cr` | — | `16 examples, 0 failures, 0 errors, 0 pending` | ⑨ |

- 单夹具重跑次数：均 ≤2（`git-tag` 跑两个 profile 各一次，其余各一次）。
- 全部命令只读、可重复；未改任何产品代码或夹具。
- 关键发现：`git-tag`/`git-glob` 在短路径 worktree（`C:\temp\celerite-t192`）+ 前置两个 msys bin 的环境下不再撞 Low-IL `0xC0000022`，因此 `C-M7-5-003` 的「本机无法取证」边界已不成立，`task-160` 清单里「git tag 仍缺一次定向复跑」也已由本轮补齐。

### 最终判定

**如果维持现状（不新增任何夹具/实现），M7-5 行应保持 `[ ]`：是。**

一句话理由：九个分句里 ①③④⑤⑦ 已可勾，但 ② 缺 oracle、⑥ 有一条断言真未实现、⑧ 的中断清理没有任何判据与实现证据、⑨ 必须靠 Linux 宿主与第二套 Ruby ABI 才能验证——四项都不能靠文档或现有判据收口，故整行不得勾选。

未验证项（本轮明确未做）：其余 20 条已实现断言的判据未逐条复跑（只抽跑 12 个夹具 + 2 次 spec）；2.7.2 全量差分未跑；中断清理未做任何注入实验；ENOSPC/EROFS/EPERM 未真机复现。

## 2026-11-23：私有 source 鉴权的三形态与 C-M7-5-018 收口（task-195）

### oracle

worktree `C:\temp\celerite-t195`（基线 `e45f671`）；`PATH` 前置 `C:\msys64\usr\bin;C:\msys64\ucrt64\bin;C:\Ruby40-x64\bin;`，`TMPDIR=/c/temp`，`CELERITE_BIN=C:\temp\celerite-t195\bin\celerite.exe`；spec 的另一套 `TMPDIR`/`TMP`/`TEMP`/`HOME`/`USERPROFILE`/`CRYSTAL_CACHE_DIR` 指向 `C:\temp\celerite-t195\.tmp-scratch\*`。参考 CLI = `C:\Ruby40-x64\lib\ruby\gems\4.0.0\gems\bundler-4.0.24\exe\bundle`。

手工探针（`script/http_index_server.js` 起在 8931/9443 私桩，请求日志逐行落盘）：

- `~/.gemrc` 写 `http://127.0.0.1:8931/: user:pass` → 参考 `exit=17`，stderr 四行 `Authentication is required for 127.0.0.1.` / `Please supply credentials for this source. You can do this by running:` / `` `bundle config set --global 127.0.0.1 username:password` `` / ``or by storing the credentials in the `BUNDLE_127__0__0__1` environment variable``。
- `bundle config set --global http://127.0.0.1:8931/ user:pass` → `exit=0`，`~/.bundle/config` 逐字 `---` 与 `BUNDLE_HTTP://127__0__0__1:8931/: "user:pass"`。
- `source "http://user:pass@127.0.0.1:8931/"` → `exit=0`，首行 `Fetching gem metadata from http://127.0.0.1:8931/.`（userinfo 被过滤）。
- userinfo 对 + config 错 → `exit=0`，三次请求均带 `Basic dXNlcjpwYXNz`；userinfo 错 + config 对 → `exit=17` + `Bad username or password for 127.0.0.1.`，只有一次 `/versions`、带 `Basic YmFkOndyb25n`。
- 无凭据 + `401 WWW-Authenticate: Basic realm="private"` → `exit=17`，服务器只记录一次 `/versions`、`Authorization` 为空（不重试）。
- CONNECT：自签 CA（SAN `IP:127.0.0.1`）+ `https://127.0.0.1:9443/` 经 8932 的 `CONNECT` 代理；无凭据 1 次 CONNECT 后与直连逐字相同的 `exit=17` 文案，`bundle config` 凭据 3 次 CONNECT、三次请求均带 `Basic`、`exit=0`。

差分与 spec：`bash script/differential auth-config-credentials auth-gemrc-not-a-source auth-userinfo-source auth-userinfo-precedence` → 4.0.24 `4 passed`（exit 0/17/0/0），`BUNDLER_REF_VERSION=2.7.2` 同 4 条 `4 passed`；`crystal spec spec/uri_credentials_filter_spec.cr` → `5 examples, 0 failures`；`crystal spec spec/m7_authentication_errors_spec.cr` → `4 examples, 0 failures`。反假绿：`C:\temp\celerite-pre195\bin\celerite.exe`（同 commit 改动前构建）对 `auth-userinfo-source`、`auth-userinfo-precedence` FAIL，逐字 `1c1` / `< Fetching gem metadata from http://127.0.0.1:8765/.` / `---` / `> Fetching gem metadata from http://user:pass@127.0.0.1:8765/.`；另两条旧二进制亦 PASS（取证型）。回归：`bash script/differential auth-401-no-credentials auth-401-bad-credentials auth-403-index auth-403-download outdated-cooldown-http` → `5 passed`（exit 17/17/17/5/1）。

### 参考锚点

- `lib/bundler/source/rubygems/remote.rb:9-18,62-73`：`fallback_auth = Bundler.settings.credentials_for(uri)`，`apply_auth` 只在 `uri.userinfo.nil?` 时写入 ⇒ 源 URI userinfo 优先。
- `lib/bundler/settings.rb:109-120,185-187,528-536`：`credentials_for(uri) = self[uri.to_s] || self[uri.host]`；层级 temporary > local > env > global；`key_for` 做 `normalize_uri` + `.`→`__`、`-`→`___`、upcase、`BUNDLE_` 前缀。
- `lib/bundler/fetcher/downloader.rb:88-92`：预置式 `basic_auth(CGI.unescape(uri.user), …)`；`:36-79` 的 401 只按 `uri.userinfo` 分派，`:72-73` 的 403 → `AuthenticationForbiddenError`。
- `lib/bundler/fetcher.rb:262`：gemrc 只贡献 `:http_proxy`；全树无 gemrc 凭据读取；`rubygems/**` 无 `WWW-Authenticate` 解析；`fetcher.rb:99-108` 三种鉴权错误不重试。
- `lib/bundler/uri_credentials_filter.rb` 是进度行的过滤器，但 4.0.24 实测输出连 `user@` 也不留，故过滤器整体丢弃 userinfo。

### 实现位置

- 新增 `src/celerite/uri_credentials_filter.cr`（`Celerite::URICredentialsFilter.credential_filtered_uri`，`String` / `URI` 两个重载，解析失败原样返回）；`src/celerite.cr:6-7` require。
- `src/celerite/resolution.cr:683,689,1048,1306,1308`、`src/celerite/cli/commands_install.cr:529,800`：`Fetching … from <source>` 全部改走过滤器。
- 未改的凭据与分派链路（已与参考一致）：`src/celerite/config.cr:519-539`、`src/celerite/compact_index/cache.cr:88-89,182-201`、`src/celerite/downloader.cr:222-254`、`src/celerite/http_transport.cr:159`（CONNECT 隧道后同一响应分派）。
- 装具：`script/http_index_server.js` 新增第 5 参 auth map（`<prefix><TAB><user>:<pass>`，最长前缀胜，缺 `Authorization: Basic` 回 `401` + `WWW-Authenticate`）；`script/differential:441-450,460` 把夹具的 `http-auth` 传入。

### 证据

`../compat-evidence/2026-11-23.md` 的「私有 source 鉴权三形态…」节（逐字 stdout/stderr、请求日志与失败 diff）；夹具 `fixtures/differential/auth-config-credentials/`、`auth-gemrc-not-a-source/`、`auth-userinfo-source/`、`auth-userinfo-precedence/`；spec `spec/uri_credentials_filter_spec.cr`。

### 已声明差异

- 原断言「`~/.gemrc` 是凭据源、`WWW-Authenticate` 质询会重试」被 oracle 证伪：参考两条都不实现，我方按参考保持不实现，登记为 `C-M7-5-034`（已声明差异），不得据旧断言自造功能。
- 质询与 CONNECT 两形态不做差分夹具：装具没有代理/TLS 桩服务器；「质询一次后重试」在单个夹具服务器上无法对 ref/cel 两侧分别计数，首侧触发质询后次侧会被直接放行。两形态只用上面的手工探针与请求日志取证。
- 403（`AuthenticationForbiddenError`）文案里的 userinfo 未过滤、未取 oracle；`user@` 无密码的 userinfo 未逐字比对。

## 2026-11-23：task-187 引入的 app cache 回归与路径源命名分档（task-198）

### 五要素

- **oracle**：`& 'C:\Ruby40-x64\bin\bundle.bat' --version` = `4.0.24`。在 `C:\temp\orc198` 建项目 `proj`（`vendor/cache` 预先存在）与工程外源目录 `pgem-sibling-x`（`pgem.gemspec` 的 `spec.name = "pgem"`），Gemfile 写 `gem "pgem", path: "C:/temp/orc198/pgem-sibling-x"`，首次 `bundle install` 逐字输出 `Resolving dependencies...` / `Updating files in vendor/cache` / `Bundle complete! 1 Gemfile dependency, 1 gem now installed.`；产物只有 `vendor/cache/pgem-sibling-x/{pgem.gemspec,lib/pgem.rb,.bundlecache}`，**没有** `vendor/cache/pgem`。⇒ 项目外 path 源的 `app_cache_dirname` 就是源目录 basename，与 gem 名无关；任务书里「项目外用 gem 名」的假设被 oracle 证伪。
- **参考锚点**：`vendor/reference/v4.0.24/path.rb:72-74` `def name` / `File.basename(expanded_path.to_s)`；`:110-112` `def app_cache_dirname` / `name`；`:84-96` `cache`：`return unless Bundler.settings[:cache_all]`、`return if expand(@original_path).to_s.index(root_path.to_s + "/") == 0`、`FileUtils.rm_rf(app_cache_path)` / `FileUtils.cp_r("#{@original_path}/.", app_cache_path)` / `FileUtils.touch(app_cache_path.join(".bundlecache"))`；`:141-143` `app_cache_path` = `Bundler.app_cache(custom_path).join(app_cache_dirname)`。**分档只有「是否复制」**：工程内源早退不复制，工程外源复制到 `<cache>/<basename>/`；命名没有第二档。
- **实现位置**：`src/celerite/cli/commands_install.cr:1257-1263`（`cache`/`package` 路径）与 `:1441-1445`（install 期刷新）两处 `dir_name = File.basename(source_path)`，task-187 起已与参考一致，**本次不动 src**。回归在 spec：`spec/m7_install_app_cache_spec.cr:128-129` 原断言 `vendor/cache/pgem/{lib/pgem.rb,.bundlecache}`（gem 名），改为 `File.basename(sibling)`（即 `pgem-sibling-<pid>`）。
- **证据**：`crystal spec spec/m7_install_app_cache_spec.cr` → `5 examples, 0 failures`；install/cache/vendor_cache 家族 15 个 spec 文件 → `51 examples, 0 failures`。差分：`bash script/differential path-cache-out-of-project path-cache-multi-gemspec path-package-multi-gemspec path-glob-explicit-deep path-glob-explicit-deep-miss` → 4.0.24 `5 passed, 0 failed`；`BUNDLER_REF_VERSION=2.7.2` → `2 passed, 0 failed, 3 skipped`（新夹具与 task-187 两个 cache 夹具均 `deferred-2.7.2`）。反假绿：`C:\temp\celerite-pre198\bin\celerite.exe`（`4bdc20a`）跑新夹具 **PASS**（该二进制已含 task-187 的 basename 逻辑，证明回归只在 spec 期望，不在 src）；`C:\temp\celerite-b1\bin\celerite.exe`（`46443cd`，task-186 末态）跑同一夹具 **FAIL**，逐字 `project tree differs: Only in SANDBOX/project/vendor/cache: out` / `Only in SANDBOX/project/vendor/cache: pgem`、`file-exists violated (vendor/cache/out/.bundlecache): ref_exists=yes cel_exists=no`。
- **已声明差异**：2.7.2 上新夹具记 `deferred-2.7.2`——2.7.2 的 `cache` 固定写 `BUNDLE_CACHE_ALL=false`，`source/path.rb:86` 早退，两侧都不复制，没有可断言的 cache 树；未单独跑 2.7.2 手工 oracle（原因同上，早退与命名无关）。task-187 的多 gemspec 行为未改，四个夹具仍 PASS。

## 2026-11-23：M7-5 收口与剩余声明的定性（task-211）

### 五要素

- **oracle**：参考侧 `C:\Ruby40-x64` 的 Bundler 4.0.24（`bundle --version` → `4.0.24`）；第二 profile 用 `$env:BUNDLER_REF_VERSION="2.7.2"` 换的是参考 Bundler 版本，不是第二个 Ruby。我方二进制由 worktree `C:\temp\celerite-t211`（`1f73fbf`）内的 `crystal build src/cli.cr -o bin/celerite.exe` 产出（exit 0，12786522 字节）。差分装具 `bash script/differential <夹具>`，环境 `PATH` 前置 `C:\msys64\usr\bin;C:\msys64\ucrt64\bin;C:\Ruby40-x64\bin`，`TMPDIR`/`TMP`/`TEMP` = `/c/temp`，`CELERITE_BIN=C:\temp\celerite-t211\bin\celerite.exe`，`HOME`/`CRYSTAL_CACHE_DIR`/临时根均为 worktree 内的绝对目录（临时根长度 ≤67）。
- **参考锚点**：`vendor/reference/v4.0.24/` 是裁剪过的锚点树，不含 `bundler/cli/install.rb`、`bundler/friendly_errors.rb`、`bundler/cli.rb`，因此中断与清理三处按安装态参考读取：`C:\Ruby40-x64\lib\ruby\gems\4.0.0\gems\bundler-4.0.24\lib\bundler`。
  - 中断与清理：`cli/install.rb:10-67` 从 `Installer.install` 到 `Bundler.load.cache` 之间没有 rescue/ensure 的残留清扫，也没有 `at_exit`；`worker.rb:115-117` 是 `trap("INT") { abort_threads }`（无平台守卫）；`worker.rb:88-92` `abort_threads` 先 `@threads.each(&:exit)` 再 `exit 1`；`friendly_errors.rb:39-41` 打印 `Quitting...`；`friendly_errors.rb:54-60` 把 `Interrupt` 落到 else 分支（退出码 1）；`source/git/git_proxy.rb:179-183` `installed_to?` 把「只有 `.git`」的目录判为未安装，半装目录靠重解而不是靠清扫。
  - 磁盘错误：`shared_helpers.rb:105-127 filesystem_access` 把 `Errno::*` 映射成 Bundler 错误类，落点是锁写出 `definition.rb:428-438` 与缓存/目录创建。
  - 平台：RubyGems `lib/rubygems/platform.rb:218`（linux 的 `normalized_linux_version` 比较与 `musl*` 候选集）、`:226-230 normalized_linux_version`；多 ABI 变体选择 `resolver.rb:255-303 all_versions_for` → `match_platform.rb:12-15` → `rubygems_ext.rb:115-124 sort_and_filter_best_platform_match`。
  - Git 锁段：`source/git.rb:53-61` 在 `revision:` 之后写 `tag:`/`glob:`/`submodules:`。
- **实现位置**：Git 锁段 `src/celerite/resolution.cr:2271 git_lock_options`；磁盘错误 `src/celerite/filesystem_errors.cr:13 FilesystemErrors.map`，只接到 `src/celerite/lockfile/writer.cr:19-24`；安装期残留清理 `src/celerite/installer.cr:293-309,381 clean_partial`（只清「失败后可重跑」的残留）；中断 `src/celerite/cli/commands_install.cr:1923` 的 `Signal::INT.trap` 位于 `:1922-1924` 的 `{% unless flag?(:windows) %}` 内、只服务 `bundle exec` 子进程转发（`:1916-1930` 的 `run_with_forwarded_signals`，`:1927-1929` 复位），安装路径没有 trap；平台归一 `src/celerite/gem/platform.cr:171-185`，变体分组 `src/celerite/resolver/source.cr:246,257,284`。
- **证据**：
  - 构建：`crystal build src/cli.cr -o bin/celerite.exe`（worktree 内，exit 0，12786522 字节，仅两条 `File.executable?` 弃用警告，分别落在 `src/celerite/cli/commands_install.cr:1827` 与 `:1890`）。
  - profile 4.0.24（`BUNDLER_REF_VERSION` 未设），`bash script/differential git-tag git-glob git-submodules path-glob-monorepo path-cache-multi-gemspec path-package-multi-gemspec install-local-vendor-cache install-local-no-cache install-local-new-dep-not-installed auth-userinfo-source auth-401-no-credentials`，进程 exit 0：

    ```
    PASS git-tag (exit=0)
    PASS git-glob (exit=0)
    SKIP git-submodules (deferred for 4.0.24: Relative submodule URL "url = ../subdep" resolves into bundle/ruby/*/cache/bundler/git/subdep for both sides. Reference is additionally blocked by git's submodule file-transport policy (fatal: transport 'file' not allowed; bundler does not pass -c protocol.file.allow=always), while celerite passes that flag but no repo exists at the resolved path. Local-file submodule fixtures cannot pass on the reference side under git >= 2.38 defaults; needs a network submodule URL or a harness-level protocol.file.allow=always setting. See docs/compat-matrix/generated/differential-4.0.24-2026-11-11.md.)
    PASS path-glob-monorepo (exit=0)
    PASS path-cache-multi-gemspec (exit=0)
    PASS path-package-multi-gemspec (exit=0)
    PASS install-local-vendor-cache (exit=0)
        stderr compared by contains only (declared normalization N10)
    PASS install-local-no-cache (exit=7)
        stderr compared by contains only (declared normalization N10)
    PASS install-local-new-dep-not-installed (exit=7)
    PASS auth-userinfo-source (exit=0)
    PASS auth-401-no-credentials (exit=17)

    differential (4.0.24): 10 passed, 0 failed, 1 skipped (documented deferrals)
    ```

  - profile 2.7.2（`$env:BUNDLER_REF_VERSION="2.7.2"`，跑完即 `Remove-Item Env:\BUNDLER_REF_VERSION`，复核 `Test-Path Env:\BUNDLER_REF_VERSION` = `False`），同一夹具串，进程 exit 0：

    ```
    PASS git-tag (exit=0)
    PASS git-glob (exit=0)
    SKIP git-submodules (deferred for 2.7.2: Same blocker as deferred-4.0.24: reference resolves ../subdep to bundle/ruby/*/cache/bundler/git/subdep and git refuses local file transport for submodule clones ("fatal: transport 'file' not allowed"); celerite resolves to the same cache path and passes protocol.file.allow=always but finds no repository there. Local-file submodule fixtures need a network URL or harness-level protocol.file.allow=always. See docs/compat-matrix/generated/differential-4.0.24-2026-11-11.md.)
    PASS path-glob-monorepo (exit=0)
    SKIP path-cache-multi-gemspec (deferred for 2.7.2: 2.7.2 pins BUNDLE_CACHE_ALL to "false" for `bundle cache` and never copies path sources (cli/cache.rb remembers the options; source/path.rb:86 returns early), so there is no multi-gemspec cache tree to assert on that profile.)
    SKIP path-package-multi-gemspec (deferred for 2.7.2: 2.7.2 aliases `bundle package` to the same cache command, pins BUNDLE_CACHE_ALL to "false" and never copies path sources (source/path.rb:86 returns early), so there is no multi-gemspec cache tree to assert on that profile.)
    PASS install-local-vendor-cache (exit=0)
        stderr compared by contains only (declared normalization N10)
    PASS install-local-no-cache (exit=7)
        stderr compared by contains only (declared normalization N10)
    PASS install-local-new-dep-not-installed (exit=7)
    PASS auth-userinfo-source (exit=0)
    PASS auth-401-no-credentials (exit=17)

    differential (2.7.2): 8 passed, 0 failed, 3 skipped (documented deferrals)
    ```

  - 同一 profile 的前一次批跑记 `differential (2.7.2): 7 passed, 0 failed, 4 skipped`，其中 `auth-userinfo-source` 被装具以 `SKIP auth-userinfo-source (http-index port 127.0.0.1:8765 already in use; refusing to reuse a foreign server)` 拒跑——原因是上一轮 4.0.24 批跑留下的 `127.0.0.1:8765` TIME_WAIT 连接（`netstat -ano` 六条 `TIME_WAIT 0`，无监听进程），不是夹具或产品失败。等 TIME_WAIT 清空后单跑 `bash script/differential auth-userinfo-source` 得 `PASS auth-userinfo-source (exit=0)` / `differential (2.7.2): 1 passed, 0 failed, 0 skipped (documented deferrals)`，随后整批复跑得上面的 `8 passed / 3 skipped`。两条都留在记录里，不删失败面。
  - spec（⑧ 的 spec 级判据，`.tmp-spec` 作临时根）：`crystal spec spec/m7_filesystem_errors_spec.cr spec/m7_filesystem_error_mapping_spec.cr spec/m7_install_failure_spec.cr` → `19 examples, 0 failures, 0 errors, 0 pending`（13.44 s，exit 0）。
  - 断言索引：`& 'C:\Ruby40-x64\bin\ruby.exe' script/compat-claims-index` → `compat-claims: 255 claims, index written (12 files)`（exit 0）；`--check` → `compat-claims: 255 claims, index up to date`（exit 0）。
- **已声明差异**：
  - ② Git submodules：参考侧 git ≥2.38 拒绝 `file` transport（`fatal: transport 'file' not allowed`），本机双侧都过不了，参考侧不产出可执行 oracle ⇒ 本机不可验证的已声明差异（`C-M7-5-004`），不是「我方缺实现」：`src/celerite/resolution.cr:2271` 已按参考渲染 `submodules: true`。
  - ⑧ 磁盘错误：只有 spec 级判据（`C-M7-5-024`/`025`/`027`/`028`），没有差分级 oracle——ENOSPC 要有小配额卷、EROFS 要有只读文件系统，本机都造不出。可构造形态两个：① 只读锁文件（`chmod 444 Gemfile.lock` / `attrib +R`，在夹具 `command` 里于两侧命令前各做一次），预期两侧都 exit 23 且 stderr 为参考 `PermissionError`；② 目标路径写成目录（`mkdir Gemfile.lock`），Windows 落 `EACCES`、POSIX 落 `EISDIR`，参考对 `EISDIR` 走 `GenericSystemCallError` 而非 `PermissionError`，跨平台不可逐字比对 ⇒ ① 可做差分、② 不可。本任务不改夹具，只记做法。
  - ⑧ 中断清理：两侧都**不清扫**中断残留（参考无 ensure/at_exit，我方 `clean_partial` 只处理失败路径），这一条双侧一致；不一致的是 INT 处理——参考在并行安装期 `trap("INT")` 后 `exit 1` 并打印 `Quitting...`，我方 Windows 上不 trap、Ctrl-C 由宿主直接终止，无该输出也无固定退出码 ⇒ 记为已声明差异（`C-M7-5-035`），不写成「双侧一致」。
  - ⑨ Linux gnu/musl 与多 Ruby ABI：本机 `RUBY_DESCRIPTION` = `ruby 4.0.6 (2026-07-14 revision 03b6d3f889) +PRISM [x64-mingw-ucrt]`、`RUBY_PLATFORM` = `x64-mingw-ucrt`，只有 `C:\Ruby40-x64` 一套 Ruby；`BUNDLER_REF_VERSION=2.7.2` 换的是参考 Bundler 版本而非 ABI ⇒ 本机不可验证的已声明差异（`C-M7-5-036`）。

### 未验证

- 未构造 ① 只读锁文件形态的差分夹具：本任务只许改文档，`chmod`/`attrib` 注入没有落地，`C-M7-5-035` 里写的是「可构造形态 + 预期做法」，没有 oracle 实数。
- 未在 Windows 上真按 Ctrl-C 取中断样本：两侧残留不清扫是读码结论（`cli/install.rb:10-67`、`installer.cr:293-309,381`），不是实测；参考的 `Quitting...` 与 `exit 1` 同样来自 `worker.rb:88-92,115-117`、`friendly_errors.rb:39-41,54-60` 的代码阅读。
- 未跑 Linux 宿主或容器，`gnu`/`musl` 与第二个 Ruby ABI 的矩阵没有任何运行证据；`script/differential multi-platform-*` 本轮未复跑（`C-M7-5-036` 的判据里注明「task-192 记 PASS，本轮未复跑」）。
- `auth-userinfo-source` 在 2.7.2 上的首次批跑被 8765 端口 TIME_WAIT 拦下，只用「等清空后单跑 + 整批复跑」取证一次，没有做端口占用下的确定性回归。
- `install-local-*` 三个夹具的 stderr 按包含关系比较（声明归一化 N10），不是逐字节相等。
- 未复跑全量 `crystal spec`，只跑 ⑧ 相关的三个 spec 文件（19 examples）。

## 2026-11-23：M7-5 的磁盘错误 oracle 与 Windows 中断行为（task-213）

- 结论：① 磁盘错误取到差分级 oracle——两种装具可构造形态**两侧都稳定分歧**（每形态两侧各重跑 2 次，逐字一致），按任务令不做夹具，只登记真分歧并给出「是否要修」；② 中断侧证明 Crystal 在 Windows 上不支持 INT 捕获，`Signal::INT.trap` 式对齐不可实现，不硬做，差异保持「已声明」。
- 参考行为（4.0.24 = 2.7.2，读码；锚点取自已安装 gem `C:\Ruby40-x64\lib\ruby\gems\4.0.0\gems\bundler-4.0.24\lib\bundler\`，`vendor/reference` 的扁平子集里没有这些文件）：
  - 中断：`worker.rb:115-117 add_interrupt_handler` → `trap("INT") { abort_threads }`（无平台守卫）、`:88-92 abort_threads` 先 `@threads.each(&:exit)` 再 `exit 1`、`:106` 仅在 `@threads` 非空时装；顶层 `friendly_errors.rb:39-41` 打 `\nQuitting...`，Interrupt 在 `:54-60 exit_status` 落 else → 1，`:125 exit FriendlyErrors.exit_status(e)`；`cli/install.rb:10-70` 在 `Installer.install`（`:50`）与 `Bundler.load.cache`（`:53`）之间没有任何 rescue/ensure 清理。2.7.2 同语义（`worker.rb:108` trap、`friendly_errors.rb:40 Quitting...`）。
  - 磁盘错误：bundle 目录创建走 `bundler.rb:105-112 create_bundle_path`——`mkdir_p(bundle_path) unless bundle_path.exist?` + `rescue Errno::EEXIST` → `raise PathError, "Could not install to path ..."`（PathError status 13）；锁写出走 `shared_helpers.rb:105-127 filesystem_access` → `errors.rb:94-127`。
- 我方行为：
  - 中断：`src/celerite/cli/commands_install.cr:1922-1929` 的 `Signal::INT.trap`（`:1923`）在 `{% unless flag?(:windows) %}` 内，且只服务 `bundle exec` 子进程转发（`:1918-1930`）；install 路径无 trap、无固定退出码，Ctrl-C 由宿主直接终止。`src/celerite/installer.cr:293-309,381 clean_partial` 只清失败路径残留，不清中断残留。
  - 磁盘错误：`src/celerite/filesystem_errors.cr:13 FilesystemErrors.map` 只接到锁文件写出（`src/celerite/lockfile/writer.cr:19-24`，PermissionError 文案在 `src/celerite/errors.cr:341`），bundle 目录创建未接线。
- 判据（本轮实测，命令与逐字输出）：
  - 磁盘错误 oracle：`C:\temp\probe-t213\probe2.sh`——每侧独立 `project/home/gems/bundle/tmp` 沙箱 + 同一隔离 env（HOME/USERPROFILE/GEM_HOME/GEM_PATH/BUNDLE_PATH/RUBYOPT/TMP/TEMP/TMPDIR）+ cel 侧 `CELERITE_REFERENCE_BUNDLER_LIB`；Gemfile 为 `source "file:///C:/temp/celerite-t213/fixtures/gem-index"` + `gem "racc"`，命令 `install --jobs 1`。

| 形态 | 侧 | exit | stdout | stderr 逐字 |
| --- | --- | --- | --- | --- |
| ① `mkdir Gemfile.lock`（锁路径是目录） | ref | 32 | 空 | `There was an error accessing `<path>`. The underlying system error is Errno::EISDIR: Is a directory @ rb_sysopen - <path>` |
| ① 同上 | cel | 23 | 整轮安装 + `Bundle complete! 1 Gemfile dependency, 1 gem now installed.` / `Use `bundle info [gemname]` to see where a bundled gem is installed.` | `There was an error while trying to write to `<path>`. It is likely that you need to grant write permissions for that path.` |
| ② `BUNDLE_PATH=vendor/bundle` 且 `vendor/bundle` 是普通文件 | ref | 13 | 空 | `Could not install to path `<...>/vendor/bundle/ruby/4.0.0` because a file already exists at that path. Either remove or rename the file so the directory can be created.` |
| ② 同上 | cel | 1 | 空 | `celerite internal error: Unable to create directory: '<...>\vendor\bundle': 当文件已存在时，无法创建该文件。` |

  - 作废候选（同 probe 早轮，实例无效）：首轮 Gemfile 用了 gem-index 里不存在的 `plain-gem`，`attrib +R Gemfile.lock`、`chmod 444 Gemfile.lock`、`vendor/cache` 写成普通文件三种形态在**两侧都于解析阶段 exit 7**（`Could not find gem 'plain-gem' in ... or installed locally.`），磁盘错误未触发，不能当 oracle；换 `racc` 后 ①② 才成立。
  - 只读形态的装具级障碍：git 不记录只读位，差分夹具 `command` 只跑引擎、不经 shell，无法在两侧各注入 `attrib +R` / `chmod 444`。
  - 中断探针（`C:\temp\probe-t213\sig.cr`）：`Signal::INT.trap { STDOUT.puts "TRAPPED_INT"; exit 3 }` → `crystal build` exit 0；运行即抛 `Unhandled exception: Not Implemented: Crystal::System::Signal.trap (NotImplementedError)`，栈 `C:\msys64\ucrt64\share\crystal\src\crystal\system\win32\signal.cr:6:5 in 'trap'`、`src\signal.cr:117:5`。
  - 默认中断行为（`sleeper.exe`，Crystal `sleep 30`，1.5 s 后注入 Ctrl-C）：`exit=-1073741510`（`0xC000013A`），stdout `READY`，stderr `^C`，**没有** `Quitting...`。
  - 真实 install 注入（`C:\temp\probe-t213\int2.sh` + `inj.ps1`：`Start-Process cmd` → `AttachConsole(pid)` → `SetConsoleCtrlHandler(NULL,true)` → `GenerateConsoleCtrlEvent(0,0)`，每次 3 投递）：参考 racc 原生扩展安装约 6.3 s、celerite 约 2.4 s，注入点 2500 ms / 900 ms，两轮共 14 次投递**全部未中断**（两侧都跑完 `Bundle complete!`，exit 0）。同一机制对 Crystal 进程有效（上面的 `0xC000013A` 即由它产生），对 ruby/celerite 的长 install 不生效，属装具限制；故参考侧 `Quitting...` 的**运行**证据未取到。
  - 门禁：`crystal tool format --check src spec` → EXIT 0（仅 2 条 `File.executable?` deprecation 警告，`src/celerite/cli/commands_install.cr:1827`、`:1890`）；`git diff --check` → EXIT 0。
  - spec：`crystal spec spec/m7_filesystem_errors_spec.cr spec/m7_filesystem_error_mapping_spec.cr` → `14 examples, 0 failures, 0 errors, 0 pending`（1.7 s，exit 0）。
  - 回归（`bash script/differential <fixture>`，`CELERITE_BIN` 指本 worktree 的 `bin/celerite.exe`）：4.0.24 profile 六条 `install-check` / `install-local-vendor-cache` / `install-local-no-cache` / `install-local-new-dep-not-installed` / `lock-missing-spec-row` / `install-keeps-lock-with-bundler-edge` 全 `PASS`（exit 0 / 0 / 7 / 7 / 0 / 0），每条汇总行 `differential (4.0.24): 1 passed, 0 failed, 0 skipped`；`BUNDLER_REF_VERSION=2.7.2` 同样六条全 `PASS`（exit 同前），汇总行 `differential (2.7.2): 1 passed, 0 failed, 0 skipped`。
  - 断言索引：`& 'C:\Ruby40-x64\bin\ruby.exe' script/compat-claims-index` → `compat-claims: 255 claims, index written (12 files)`（exit 0）；`--check` → `compat-claims: 255 claims, index up to date`（exit 0）。
- 已声明差异（`C-M7-5-035` 已按本轮结论追加更新，旧正文保留）：
  - ① 锁路径是目录：文案不同（参考 `Errno::EISDIR: Is a directory @ rb_sysopen` / exit 32，我方 PermissionError 文案 / exit 23），并且**顺序**不同（参考 stdout 为空、先写锁后装；我方装完才写锁，`Bundle complete!` 已经打出）。是否要修：牵动锁写出时机，改动面大于本条，暂不修。
  - ② bundle 路径被同名文件占位：参考 PathError 13，我方 `internal error` 1（`Unable to create directory` + Windows 中文系统消息）。建议修：把 `filesystem_errors.cr:13` 的映射接到 bundle 目录创建，按 `bundler.rb:105-112` 抛 PathError / exit 13。
  - ③ INT：参考在并行安装期 trap INT 后打 `Quitting...` 并 exit 1；我方 Windows 上 Crystal 无法 trap（`Signal::INT.trap` 未实现），Ctrl-C 终止码 `0xC000013A`、无该输出、无固定退出码。不修（平台能力缺失），保持已声明差异。
- 未验证：
  - 参考侧 Ctrl-C 的运行时证据（`Quitting...` 逐字 + exit 1）**未取到**：14 次投递未生效，只用源码锚点（`worker.rb:115-117`、`friendly_errors.rb:39-41,54-60`），不得当作实测。
  - 只读锁文件（`attrib +R` / `chmod 444`）、只读 gem 目录、`MAX_PATH` 超限四类形态**未**做 oracle：前两类装具无法表达只读位，后两类未尝试（在 ①② 取得稳定分歧后按任务令停止扩张）。
  - ENOSPC / EROFS 未构造（本机无小配额卷、无只读文件系统）。
  - 未做夹具 ⇒ 反假绿（用 `C:\temp\celerite-pre213` 旧二进制跑同一夹具须 FAIL）**不适用**；pre213 旧二进制本轮未构建。
  - 未改 `src/`，故未复跑 `spec/m7_install*.cr`，也未复跑全量 `crystal spec`。

## 2026-11-23：磁盘错误两形态的错误映射与退出码对齐（task-214）

### 五要素

- **oracle**：worktree `C:\temp\celerite-t214`（基线 `2654f55`），我方二进制 = 该树内 `shards build` 产出的 `bin/celerite.exe`；反假绿树 `C:\temp\celerite-pre214`（同 commit，改动前构建）。环境：`PATH` 前置 `C:\msys64\usr\bin;C:\msys64\ucrt64\bin;C:\Ruby40-x64\bin`；`TMPDIR`/`TMP`/`TEMP`/`HOME`/`USERPROFILE`/`CRYSTAL_CACHE_DIR` 全部指向各自 worktree 内 `.tmp-scratch\{spectmp,home,cache}`（绝对路径 ≤67 字符）；差分侧 `$env:CELERITE_BIN="C:\temp\celerite-t214\bin\celerite.exe"`；参考 CLI = `C:\Ruby40-x64\lib\ruby\gems\4.0.0\gems\bundler-4.0.24\exe\bundle`（2.7.2 profile 用 `$env:BUNDLER_REF_VERSION="2.7.2"` 换参考版本，不是第二个 Ruby）。oracle 由装具本身取得（两侧沙箱同构、同隔离 env），逐字产物留在 `.tmp-scratch\oracle-214\harness\<夹具>\{ref,cel}.{out,err,code}`。与 task-213 转述的差异：**① 的机制被更正**——参考不是「先写锁后安装」，而是在构造 `Definition` 时**读**锁文件就失败，因此 stdout 为空、解析与安装根本没开始；task-213 记的「顺序差异」是误判。② 的 exit/文案与转述一致。
- **参考锚点**（已安装 gem `C:\Ruby40-x64\lib\ruby\gems\4.0.0\gems\bundler-4.0.24\lib\bundler\`）：
  - `definition.rb:103-105`：`if lockfile_exists?` → `@lockfile_contents = Bundler.read_file(lockfile)` → `LockfileParser.new`；`definition.rb:665-666` `lockfile_exists?` 用 `File.exist?(lockfile)`（目录也算存在）。
  - `shared_helpers.rb:105-127 filesystem_access`：`rescue Errno::EISDIR` 不在白名单，落 `:126` 的 `else` → `GenericSystemCallError.new(e, "There was an error #{[:create, :write].include?(action) ? "creating" : "accessing"} \`#{path}\`.")`；`:read` 因此打印 `There was an error accessing`。
  - `errors.rb:210-219 GenericSystemCallError`：`message` = 原句 + `"\nThe underlying system error is #{@underlying_error.class}: #{@underlying_error}"`；`status_code(32)`。
  - `bundler.rb:105-112 create_bundle_path`：`mkdir_p(bundle_path) unless bundle_path.exist?` + `rescue Errno::EEXIST` → `raise PathError, "Could not install to path \`#{bundle_path}\` because a file already exists at that path. Either remove or rename the file so the directory can be created."`；`errors.rb:32 class PathError < BundlerError; status_code(13)`。bundle 路径带 `ruby/<abi>` 一级由 `installer.rb:63` 在 `run` 首步调用 `create_bundle_path` 时的 `@bundle_path`（`<path>/ruby/<abi>`）决定。
  - 进程顺序：`installer.rb:62-96 #run` 是 `create_bundle_path`（`:63`）→ `ProcessLock.lock` → `install(options)`（`:83`）→ `lock`（`:93`），即两条错误都发生在安装动作之前。
- **实现位置**：
  - `src/celerite/errors.cr:477-503`：`GenericSystemCallError#initialize(message : String, @underlying_error : Exception, @underlying_label : String? = nil)`，`message` 第二行用 `@underlying_label || underlying_error.class.to_s`；新增 `self.for_eisdir(path)`，把底层错误渲染成 `Errno::EISDIR: Is a directory @ rb_sysopen - <path>`（Crystal 的 `Errno` 是枚举，无法用类名表达），路径 `gsub('\\', "/")`。
  - `src/celerite/definition.cr:146-175`：`lockfile_text` 首行先判「存在但不是文件」→ `GenericSystemCallError.for_eisdir(@lockfile_path)`；新增 `ensure_lockfile_readable!`（同一判据）。
  - `src/celerite/cli/commands_install.cr:224`：`definition = Definition.build` 之后、frozen 检查/插件/解析之前调 `definition.ensure_lockfile_readable!`，使失败发生在任何安装动作之前。
  - `src/celerite/cli/commands_install.cr:48-67`：`ProcessLock.lock(bundle_path : String, display_path : String = bundle_path)` 捕获 `Dir.mkdir_p` 的 `File::Error`，**仅当** `File.exists?(bundle_path) && !File.directory?(bundle_path)` 时抛 `PathError`（显示路径 `.../ruby/<abi>`、正斜杠），其它目录创建失败原样重抛（仍走 `filesystem_errors` 的映射，不会误报 13）。
  - `src/celerite/cli/commands_install.cr:299` 与 `src/celerite/cli/commands_surface.cr:220`：把 `install_root = InstallPaths.gem_root(...)` 提前算出来并作为 `display_path` 传入；`Dir.mkdir_p(install_root)` 位置不变。
- **证据**：
  - 夹具：`fixtures/differential/install-lockfile-path-is-directory/`（`command` 只有 `install`；`extra/Gemfile.lock/pin` 让 git 能提交一个名为 `Gemfile.lock` 的目录；Gemfile 用夹具 index 的 `racc`）与 `fixtures/differential/install-bundle-path-is-file/`（`env` 写 `BUNDLE_PATH=vendor/bundle`，`extra/vendor/bundle` 是普通文件）。不把 `mkdir` 写进 `command`：装具的 `command` 逐行不经 shell 直接喂给引擎，`mkdir` 无法表达；改用 `extra/` 预置目录/文件，理由已在夹具与本节写明。
  - 双 profile：`bash script/differential install-lockfile-path-is-directory install-bundle-path-is-file` → `PASS install-lockfile-path-is-directory (exit=32)`、`PASS install-bundle-path-is-file (exit=13)`、`differential (4.0.24): 2 passed, 0 failed, 0 skipped`；`BUNDLER_REF_VERSION=2.7.2` 同样 `2 passed, 0 failed, 0 skipped`（两夹具在 2.7.2 与 4.0.24 输出一致，不需要 `deferred-2.7.2`）。
  - 反假绿：`CELERITE_BIN=C:\temp\celerite-pre214\bin\celerite.exe`（`2654f55` 改动前构建）跑同一批 → `0 passed, 2 failed`；① `exit code: reference=32 celerite=23` + stdout 多出整轮安装 + stderr 三行 PermissionError；② `exit code: reference=13 celerite=1` + `celerite internal error: Unable to create directory: ...`。逐字 diff 见 `../compat-evidence/2026-11-23.md` 的 task-214 节。
  - 回归：`bash script/differential install-check install-local-vendor-cache install-local-no-cache lock-missing-spec-row install-keeps-lock-with-bundler-edge install-bundle-path-is-file install-lockfile-path-is-directory` → 7 条全 `PASS`（exit 0/0/7/0/0/13/32），`differential (4.0.24): 7 passed, 0 failed, 0 skipped (documented deferrals)`。
  - spec：`crystal spec spec/m7_filesystem_errors_spec.cr spec/m7_filesystem_error_mapping_spec.cr spec/m7_install_failure_spec.cr` → `19 examples, 0 failures, 0 errors, 0 pending`（exit 0）；因动了安装主流程，另跑全部 `spec/m7_install*.cr` + `spec/m7_lock*.cr`（22 个文件）→ `112 examples, 0 failures, 0 errors, 0 pending`（exit 0）。
  - 门禁：`crystal tool format --check src spec` exit 0；`git diff --check` exit 0。
  - 断言索引：`& 'C:\Ruby40-x64\bin\ruby.exe' script/compat-claims-index` → `compat-claims: 258 claims, index written (12 files)`（exit 0）；`--check` → `compat-claims: 258 claims, index up to date`（exit 0）。
- **已声明差异**：
  - ENOSPC / EROFS 仍无 oracle：本机无小配额卷、无只读文件系统（与 task-211/213 同）。
  - 只读锁文件（`attrib +R` / `chmod 444`）仍无夹具：装具 `command` 不经 shell，且 git 不记录只读位。
  - `Errno::EISDIR` 在 POSIX 宿主上的参考文案未取证：本机只有 Windows，参考在这里落 `EISDIR` 只是因为目标路径是目录；POSIX 上同一形态也应落 `EISDIR`，但未实测。

### 未验证

- `update` 侧也改了 `ProcessLock.lock` 的显示路径（`commands_surface.cr:220`），但只有编译 + spec 覆盖，**没有** `bundle update` 的差分级 oracle（本条的两个夹具都只跑 `install`）。
- 反假绿只对 `2654f55` 一个旧二进制取证；更早的二进制未跑（无所谓，该 commit 就是本条基线）。
- 首次手工 oracle 曾用 `env -i` 复刻（`C:\temp\celerite-t214\.tmp-scratch\oracle-214\run-oracle.sh`），cel 侧出现 Ruby rubygems 常量警告与 `bin stub generation failed for racc-1.8.1` 的另一失败，**不当作证据**；本条全部结论取装具路径，手稿与产物仅留档。
- 未跑全量 `crystal spec`（只跑与改动相关的一个 spec 家族），也未跑全量差分（只跑 7 条回归 + 2 条新夹具）。

## 2026-11-23：M7-5 行勾选裁定（首辅，task-214 之后）

### 裁定

勾选 `[x]`。该行闭合判据逐分句如下：

- **Git tag/glob**：`git-tag`、`git-glob` 两个夹具在 4.0.24 与 2.7.2 下均 PASS（task-192 抽跑、task-193 全量复核）；断言 `C-M7-5-003` 已由 task-211 从「未验证」改判「已实现」。
- **两种多个 gemspec / monorepo**：`path-cache-multi-gemspec`、`path-package-multi-gemspec`、`path-glob-monorepo`、`path-glob-explicit-deep` 双 profile PASS，对应 `C-M7-5-007`/`008`/`033`。
- **私有 source 鉴权**：oracle 复核后确认参考不把 `~/.gemrc` 当凭据源、也不响应 `WWW-Authenticate` 质询（`C-M7-5-034`），我方按参考保持不实现；真实缺口（源 URI userinfo 泄漏进进度行）已由 task-195 修掉（`src/celerite/uri_credentials_filter.cr`，`C-M7-5-018`）。
- **离线安装**：`install-local-vendor-cache`（exit 0）、`install-local-no-cache`（exit 7）、`install-local-new-dep-not-installed`（exit 7）双 profile PASS，对应 `C-M7-5-019`…`021`。
- **磁盘错误**：task-213 取到差分级 oracle 后，task-214 把两形态对齐 —— `install-lockfile-path-is-directory`（参考 exit 32 且安装前失败）与 `install-bundle-path-is-file`（参考 exit 13）双 profile PASS；反假绿用 `celerite-pre214` 旧二进制（12,787,034 B）得 `0 passed, 2 failed`，逐字差异是 `exit code: reference=32 celerite=23` 与「我方装完后才写锁」的顺序差。回归 6 条安装/锁夹具与 `m7_filesystem_*`/`m7_install*`/`m7_lock*` 三个 spec 家族（19 + 59 + 53 examples）全 0 failures。
- **中断清理**：转为已声明差异（`C-M7-5-035` 的 task-214 更新段）。Crystal 在 Windows 不提供 `Signal::INT` 捕获（最小探针运行期抛 `NotImplementedError`，栈顶 `crystal/system/win32/signal.cr:6:5`），参考的 `Quitting...` 加退出码 1 在本机无法复现；两侧都不清扫残留目录，靠下次运行自愈。这是平台能力边界，不是本行未实现的实现项。
- **Linux gnu/musl 与多 Ruby ABI**：已声明差异（`C-M7-5-030`/`031`/`036`），本机只有 `ruby 4.0.6 [x64-mingw-ucrt]` 一套 ABI，`BUNDLER_REF_VERSION` 换的是参考版本而不是 ABI。

### 未验证

- 中断路径的参考行为只有源码锚点（`worker.rb:115-117`、`friendly_errors.rb:39-41`/`:54-60`），没有对真实 `install` 注入 Ctrl-C 的实测。
- task-208 的 2.7.2 全量与 task-207 被中断的 4.0.24 全量都不是在含 task-214 的 HEAD 上跑的；本行勾选依赖的是夹具级双 profile PASS，不是全量差分的新基线。
- 安装顺序仍是字典序，与参考的拓扑序不同；这条归 `C-M7-5-029` 记录已声明差异，不在本行闭合判据内。

## 2026-12-07：task-537 L92/L94 勾选裁定（分诊 hanlin-t529）

### 分诊来源

- 分诊：hanlin-t529 在 HEAD `16777fe` 的复诊（`L81/L82/L92/L94 可勾`）指出 L92、L94 均可按字面勾选并附披露；本任务在 HEAD `df15195` 复核 claim 原文、复跑差分后落勾。
- claim 原文状态（`docs/compat-claims/M7-5-sources-platforms.md`）：L92 侧 `C-M7-5-002`/`003`/`005` 为**已实现**、`C-M7-5-004`（submodule）为**已声明差异**；L94 侧 `C-M7-5-019`/`020`/`021`（`--local`/vendor cache）为**已实现**、`C-M7-5-030`/`031`/`036`（Linux gnu/musl、多 ABI、平台专有 gem 跨宿主）为**已声明差异**；`C-M7-9-002`（`docs/compat-claims/M7-9-rails-regression.md:15`）为**已实现**。
- 复跑只覆盖 git 与平台/离线四类场景，**不跑全量差分**，也**不改 `src/**`**。

### 复跑矩阵

oracle 构成：short-path worktree `C:\v537\celerite`（`git worktree add --detach C:\v537\celerite df15195`，16 字符前缀以避开主仓路径的 MAX_PATH），我方二进制 `C:\v537\celerite\bin\celerite.exe` = 在 df15195 上 `crystal build src/cli.cr -o bin/celerite.exe`（BUILD_EXIT=0，16,984,528 B，仅 2 条 `File.executable?` 弃用警告）；参考 CLI 由装具按 `BUNDLER_REF_VERSION` 选择（未设置 = 4.0.24，`2.7.2` = 2.7.2），两侧共用 `C:\Ruby40-x64` 的 Ruby 4.0.6。命令均在 `C:\v537\celerite` 下执行（`CELERITE_BIN` 指向该树二进制，`PATH` 前置 `C:\msys64\ucrt64\bin;C:\msys64\usr\bin`），日志留档 `C:\v537\diff-4024.log`（912 B）；2.7.2 日志在本地 `C:\v537\diff-272.log` 保留（910 B，mtime 2026-12-07 09:25:48），未入库（两份日志均未入库）。

`bash script/differential git-tag git-glob multi-platform-lock install-local install-local-vendor-cache install-local-no-cache install-local-new-dep-not-installed`

| 场景 | 归属 | 4.0.24 exit | 2.7.2 exit | 关键输出 |
| --- | --- | --- | --- | --- |
| `git-tag` | L92 | 0 | 0 | `PASS git-tag (exit=0)`，两侧 stdout/锁文件一致 |
| `git-glob` | L92 | 0 | 0 | `PASS git-glob (exit=0)` |
| `multi-platform-lock` | L94 | 0 | 0 | `PASS multi-platform-lock (exit=0)`，PLATFORMS 规范化后一致 |
| `install-local` | L94 | 7 | 7 | `PASS install-local (exit=7)`（`--local`、`file://` 索引不可达且未安装 → 两侧同 exit 7） |
| `install-local-vendor-cache` | L94 | 0 | 0 | `PASS install-local-vendor-cache (exit=0)`，stderr 只断言含 N10 行，无 `Fetching` |
| `install-local-no-cache` | L94 | 7 | 7 | `PASS install-local-no-cache (exit=7)`（仅 N10 stderr 断言） |
| `install-local-new-dep-not-installed` | L94 | 7 | 7 | `PASS install-local-new-dep-not-installed (exit=7)`，锁未被改写 |

批次汇总（日志原文）：4.0.24 → `differential (4.0.24): 7 passed, 0 failed, 0 skipped (documented deferrals)`，`DIFF_EXIT=0`；2.7.2 → `differential (2.7.2): 7 passed, 0 failed, 0 skipped (documented deferrals)`，`DIFF_EXIT=0`。两轮均无 `FAIL`，**没有新失败**，故 L92/L94 可勾。注：`docs/roadmap.md:92`/`:94` 括注及其下节转引把汇总行写作 `7 passed, 0 failed, 0 skipped`，属引用截断；日志原文带 `(documented deferrals)` 后缀。

### 括注全文（与 `docs/roadmap.md:92`、`:94` 逐字一致）

- L92：
  ```text
  （task-537 勾选裁定，分诊 hanlin-t529，HEAD df15195：支持面 = `git:` 源可带 `ref/branch/tag/submodules/glob`，源身份比较在 `src/celerite/definition.cr:344-346`（uri/ref/branch/glob/submodules 全同才复用）、`:392-393` 读锁段同名 option；ref 解析在 `src/celerite/git_source.cr:68` `fetch`、`:90` `revision_for`，`revision_target`（`git_source.cr:161-168`）固定 branch→`refs/heads/*`、tag→`refs/tags/*`、ref 原样，`fetch` 用命名空间化 refspec（`:74`）避免同名本地 ref 误取；glob 默认 `{,*,*/*}.gemspec`（`src/celerite/resolution.cr:3499`），只有非默认 glob 才写 `glob:` 行（`:3512`）；锁 revision = `Resolution.git_lock_options`（`resolution.cr:3504-3515`）按 reference `Source::Git#to_lock` 顺序先写 `remote`、`revision`，再按 ref/branch/tag/submodules/glob 出现顺序追加；缓存 = bare mirror `<bundle_root>/cache/bundler/git/<base_name>-<sha1(uri)>/`（`git_source.cr:29-31`），仅当 `git cat-file -e <rev>` 命中 mirror（`git_source.cr:55-61`）时网络失败才降级为 `Using cached git data because of network errors:`（`:82-83`），未命中即重抛；差分复跑（task-537，`bash script/differential git-tag git-glob`，7 场景批，我方二进制由短路径 worktree `C:\v537\celerite` 在 df15195 现构）：git-tag 4.0.24 exit=0 / 2.7.2 exit=0，git-glob 4.0.24 exit=0 / 2.7.2 exit=0，两批次均 `7 passed, 0 failed, 0 skipped`（同批 5 个平台/离线场景见 L94），逐行见 `docs/roadmap-evidence/M7-5-sources-platforms.md`「task-537」节；submodule 为已声明差异（C-M7-5-004，参考侧 git ≥2.38 拒绝 `file://` transport、本机双侧不可过），我方仅按 `info.submodules == true` 渲染 `submodules: true`（`resolution.cr:3510`），`fixtures/differential/git-submodules` 未纳入本批复跑；`--branch` 与 `--ref` 同时给出时的优先级只有 `revision_target` 的固定顺序，spec 只断言源身份复用（`spec/m7_git_source_reuse_spec.cr`）、未断言双给优先级，且仓库无 git-branch/git-ref/git-revision 独立夹具——branch/ref 场景记「未复跑、仅有历史记录」，优先级仅 spec 级、无差分。**L92 勾选≠M4 验收通过**，`docs/roadmap.md:98` 仍为「未完整通过」。）
  ```
- L94：
  ```text
  （task-537 勾选裁定，分诊 hanlin-t529，HEAD df15195：平台专有 gem 的匹配/规范化在 `src/celerite/gem/platform.cr:171` `match?`、`:198` `normalized_linux_version`、`:212` `self.platform_specificity_match`，本机平台串由 `Platform.local`（`:106`）给出（`ruby 4.0.6 [x64-mingw-ucrt]`）；锁平台 = `PLATFORMS` 段序列化（`src/celerite/lockfile/model.cr:132`）与 `platform_mergeable?`（`src/celerite/resolution.cr:2975`）/`resolution.cr:3621` 复用扩展平台集共同决定，平台变体选择在 `src/celerite/resolver/source.cr:282` `select_variant`（`:239` 按 version 分组、`:252` ruby 候选顺序），判据 spec `spec/m7_platform_variant_selection_spec.cr` 与差分 `platform-variant-fail`/`multi-platform-lock`（C-M7-9-002，`docs/compat-claims/M7-9-rails-regression.md:15`：锁按已声明的本地平台变体物化、不退回 ruby 变体）；离线 cache = 默认 `<project>/vendor/cache`（`src/celerite/cli/commands_install.cr:1553` 缺省值），命中即从 vendor/cache 安装、不打印 `Fetching`、不触索引（`commands_install.cr:799-804`），本地视图由 `resolution.vendor_cache_path`（`resolution.cr:952`）、`vendor_cache_specs`（`resolution.cr:1033`）、`local_index_specs`（`resolution.cr:975`）提供，`index_specs_for` 在 `@local_only` 下直接返回本地集（`resolution.cr:1108-1116`），缺包走 `GemNotFoundError` 并以 exit 7 失败而非先写坏锁（`commands_install.cr:808-810`）；锁内校验走 CHECKSUMS 段（缺失/空条目判定 `src/celerite/definition.cr:584-607`、刷新理由 `ChecksumsRefreshReason` `:615`、条目模型 `src/celerite/lockfile/model.cr:327-335`），下载件按 SHA-256 校验、不匹配抛 `ChecksumMismatchError`（`src/celerite/downloader.cr:15`、`:118` `fetch_with_checksum`、`:161` `fetch_uncached`）；差分复跑（task-537 双 profile）：multi-platform-lock 4.0.24 exit=0 / 2.7.2 exit=0，install-local exit=7 / exit=7，install-local-vendor-cache exit=0 / exit=0，install-local-no-cache exit=7 / exit=7，install-local-new-dep-not-installed exit=7 / exit=7，两批次均 `7 passed, 0 failed, 0 skipped`（exit=7 是两侧一致的预期：`--local` 下缺包即 GemNotFound，非场景失败），逐行见 `docs/roadmap-evidence/M7-5-sources-platforms.md`「task-537」节；Linux gnu/musl、多 Ruby ABI 与平台专有 gem 跨宿主矩阵为已声明差异（C-M7-5-030/031/036）：本机只有一套 ABI 与一套平台串，`BUNDLER_REF_VERSION` 只换参考 Bundler 版本（4.0.24/2.7.2）不换 ABI，无第二宿主。**L94 勾选≠M4 验收通过**，`docs/roadmap.md:98` 仍为「未完整通过」。）
  ```

### 缺口与已声明差异

- **submodule 端到端（C-M7-5-004，已声明差异）**：参考侧 git ≥2.38 拒绝 `file://` transport（`fatal: transport 'file' not allowed`），本机双侧不可过；我方仅渲染 `submodules: true`（`resolution.cr:3510`）。夹具 `fixtures/differential/git-submodules` 存在但本批**未复跑**，故记「未复跑、仅历史记录」。
- **branch/ref 优先级**：`revision_target` 固定 branch→tag→ref；`--branch` 与 `--ref` 同时给出的优先级无差分夹具，spec 只断言源身份复用（`spec/m7_git_source_reuse_spec.cr`）未断言双给优先级；仓库无 `git-branch`/`git-ref`/`git-revision` 独立夹具 → 记「未复跑、仅有历史记录」。
- **Linux gnu/musl 与多 Ruby ABI（C-M7-5-030/031/036）**：本机唯一宿主 `ruby 4.0.6 [x64-mingw-ucrt]`，`BUNDLER_REF_VERSION` 只换参考 Bundler 版本、不产生第二 ABI，无第二宿主可跑。
- **Windows 差分基线**：本批 7 场景全部在 Windows x64-mingw-ucrt 上跑，POSIX 侧无新增记录（本轮不主张）。
- 未跑全量 `crystal spec`、未跑全量差分、未重建反假绿旧二进制（本任务只做证据复跑 + 文档收口）。

### 门禁

- `ruby script/compat-claims-index --check` → `compat-claims: 304 claims, index up to date`（exit 0，勾选与证据追加未新增/改动 claim）。
- `crystal tool format --check src spec` → exit 0（无输出；本任务未改 `src/`、`spec/`）。
- `git diff --check` → 空（exit 0）。
- 提交后 `git status --porcelain --untracked-files=no` → 空。

### 未验证

- 复跑矩阵的逐行 stdout 未入库，仅留本地批次日志（`C:\v537\diff-4024.log` 912 B、`C:\v537\diff-272.log` 910 B，均未入库）；本节的 exit 与 PASS/FAIL 计数是入库证据的唯一来源，如需逐字 diffs 需重跑同一批次。
- `git-submodules`、branch/ref 双给优先级、Linux gnu/musl、多 Ruby ABI 四类**未实测**，仅按已声明差异或历史记录披露。
- 短路径 worktree 的二进制与主仓 `bin/celerite.exe` 是否同源未做字节比对（同 commit、同 Crystal 1.22.1、同构建命令，但未验证产物哈希一致）。

## 2026-12-08：task-611 三平台 CI 矩阵接入 macOS 腿（首跑 macOS 两腿红）

### 变更（workflow，提交 addac95）

- `.github/workflows/fast-path-gates.yml` 的 `gates` job 矩阵由 `os: [windows-latest, ubuntu-latest]` 扩为三平台，Bundler 双版本 `["4.0.24", "2.7.2"]` 不变，仍六腿、同一步骤序列：

  ```diff
  -        os: [windows-latest, ubuntu-latest]
  +        # macOS intentionally reuses the same crystal-lang/install-crystal
  +        # action as the other legs: this repository already installs Crystal
  +        # that way on macos-latest and macos-15-intel in ci.yml and
  +        # release.yml, so no brew/tarball divergence is introduced here. The
  +        # action resolves the official darwin tarball for the runner arch
  +        # (macos-latest is arm64), which keeps the leg reproducible.
  +        os: [windows-latest, ubuntu-latest, macos-latest]
  ```

- 未改 `needs`、权限、windows/ubuntu 的任何步骤；macOS 腿复用 `crystal-lang/install-crystal@v1`（该 action 已在 `ci.yml:76-105` 的 `macos-latest` / `macos-15-intel` 与 `release.yml:11-50` 上使用），未引入 `brew install crystal` 或独立 tarball 分支，避免与既有 macOS 装具分叉。
- 触发：workflow 同时有 `push` 与 `workflow_dispatch`，本次由 push `addac95` 触发，未额外 `gh workflow run`（避免同一 sha 重复 run）。

### 复跑矩阵（run `47975193928`）

- URL：https://github.com/ShiningRay/celerite/actions/runs/47975193928
- `event=push`、`headSha=addac95225863bba1cf78d68f20fd51f371fba49`、`createdAt=2026-12-08T02:59:20Z`、`status=completed`、`conclusion=failure`。

| 腿（OS / Bundler） | job id | 结论 |
| --- | --- | --- |
| ubuntu-latest / 4.0.24 | 147170771313 | success |
| ubuntu-latest / 2.7.2 | 147170770818 | success |
| windows-latest / 4.0.24 | 147170771316 | success |
| windows-latest / 2.7.2 | 147170771208 | success |
| macos-latest / 4.0.24 | 147170771302 | failure（失败步 `Run fast-path CI gates`） |
| macos-latest / 2.7.2 | 147170771345 | failure（失败步 `Run fast-path CI gates`） |

### macOS 腿日志原文（两腿逐字一致）

```text
ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM [arm64-darwin24]
bin_stubs_test: 1 checks, 0 failures
fast_path_gates_test: 15 checks, 0 failures
68 examples, 0 failures, 0 errors, 0 pending
fast-path-gates: FAIL: FastPathGates::GateFailure: lock fast hot: expected [0, 0, 0, 0], got [1, 1, 80, 1986]
fast-path debug rerun: stats=[1, 1, 80, 1986]
fast-path: lock miss (record)
bridge: procs=1 rpc=1 req_bytes=80 resp_bytes=1986
##[error]Process completed with exit code 1.
```

- 红前一步的 `bin_stubs_test` / `fast_path_gates_test` / `68 examples` 均绿，Crystal/Ruby/双 Bundler 安装均成功 → 不是缺依赖或安装方式问题。
- 红在 gate 的 `lock fast hot`：warm lock 已成功，hot 应为 `[0, 0, 0, 0]`（`script/fast-path-gates:146`），实际回退到参考实现并带 `fast-path: lock miss (record)` 标记。
- 失败 job 的 `summary.json`（artifact `fast-path-macos-latest-bundler-4.0.24`）：`"platform":"darwin24"`、`"status":"failed"`、`"reference_lib":"/Users/runner/hostedtoolcache/Ruby/4.0.10/arm64/lib/ruby/gems/4.0.0/gems/bundler-4.0.24/lib"`。
- `lock-fast-hot-tree.json` 只含 Gemfile / Gemfile.lock / bundle（`.celerite` 被 tree 快照忽略），不能据此判断记录是否落盘。

### 诊断（只读勘察，根因未定位）

- `record` 标记来自 `src/celerite/lock_fast_path.cr:179` `return {nil, "record"} if record.nil?`；`load_record` 读 `FastPathStore.load(FastPathStore.default_path(...))`（同文件 `:335-339`），路径为 `<CELERITE_CACHE_DIR>/fast-path/v2/<namespace>/<sha256(project)>.json`（`src/celerite/fast_path_store.cr` 的 `LAYOUT`/`ROOT_ENV`/`project_digest`）。
- 写侧 `remember_after_lock`（`src/celerite/lock_fast_path.cr:255-291`）在以下任一条件不满足时**静默 return**（整段 rescue 吞异常）：`enabled?`、锁摘要/字节、锁身份、`RuntimeFacts.detect`（`src/celerite/runtime_facts.cr` 要求 `<ruby_root>/lib/ruby/*/<arch>/rbconfig.rb`）、`RubyIdentity.detect(...).known?`、eval-cache entry、runtime/abi、`FastPathStore.record_from`。
- 即 Darwin 上「运行时记录」没有落盘或落盘路径与读侧不一致；日志无法指出具体早退分支，`src/**` 本轮禁改，故本轮不修。
- 两个 Bundler 版本失败点逐字一致 → 与参考 Bundler 版本无关，属 macOS/Darwin 环境或实现侧。

### 缺口与 L96 还缺什么

- **macOS 腿绿：缺**（本次两腿红，矩阵非全绿）。
- **macOS 根因与修复：缺**；后续切片 = 在 `src/celerite/lock_fast_path.cr`、`src/celerite/runtime_facts.cr`、`src/celerite/fast_path_store.cr` 定位 Darwin 上记录未落盘的早退分支（本任务禁改 `src/**`）。
- **受支持 Ruby 多版本矩阵：缺**（三平台都只跑 Ruby 4.0.x 单版本，roadmap 原文要求「随后补齐」）。
- **macOS Intel（`macos-15-intel`）腿、缓存命中策略、并发：未覆盖**（matrix 未加 `actions/cache`，也未做并发）。
- 结论：`docs/roadmap.md:96` 不勾选，勾选由后续审计裁定。

### 门禁

- `ruby -ryaml -e '...'` → `matrix={"os" => ["windows-latest", "ubuntu-latest", "macos-latest"], "bundler_ref" => ["4.0.24", "2.7.2"]}`，exit 0。
- `git diff --check`（workflow 提交前）→ 空，exit 0。
- `gh run list --workflow=fast-path-gates.yml --limit 3 --json ...` → `47975193928 failure (push addac95)`、`47973790046 success (push f875af5)`。

### 未验证

- macOS 根因：未定位，只有 `record` 标记；`remember_after_lock` 的静默早退无诊断输出，本轮未加日志（`src/**` 禁改）。
- 本地复现：不可能——本机为 Windows（Crystal 1.22.1、`ruby 4.0.6 [x64-mingw-ucrt]`），无 Darwin 宿主。
- 未跑全量 `crystal spec`、未跑差分；本节只覆盖矩阵首跑证据。

> 局限：逐场景原始 stdout 未入库；2.7.2 侧未由独立核验复跑（仅 t540 抽样复跑 4.0.24 的 git-tag 一次）。

## task-612

### 结论（第 1 段：可观测 reason 已落地，根因已收窄）
- 提交 `7401257`（`chore(m8): make fast-path lock record misses observable (task-612)`），CI run `47987953093`（https://github.com/ShiningRay/celerite/actions/runs/47987953093）。
- 六腿：`ubuntu-latest/2.7.2` 绿、`ubuntu-latest/4.0.24` 绿、`windows-latest/4.0.24` 绿、`windows-latest/2.7.2` 绿；`macos-latest/2.7.2`、`macos-latest/4.0.24` 红，失败步仍是 `Run fast-path CI gates`。
- macOS 根因证据（两腿逐字一致，取自 `gh run view 47987953093 --log-failed`）：
  - `fast-path: lock load miss (no-record /var/folders/.../lock-fast/.celerite/fast-path/v2/e3b0c44298fc1c14/271214328ee49eb1ac9eb965d6f4afde537425ba9b22fa5f.json)`
  - `fast-path: lock record miss (record)`
  - `fast-path-gates: FAIL: FastPathGates::GateFailure: lock fast hot: expected [0, 0, 0, 0], got [1, 1, 80, 1986]`
- 读侧确认无记录；写侧走到 `FastPathStore.record_from` 返回 nil（token `record`），record 从未落盘。之前的 `lock-digest`/`lock-bytes`/`lock-identity`/`runtime-facts`/`ruby-identity`/`eval-entry`/`runtime`/`runtime-abi`/`certificate` 全部未命中，故可排除：快速路径被禁用、锁摘要/字节/身份解析失败、`RuntimeFacts.detect` 失败、`RubyIdentity` unknown、eval-cache 取不到 entry、ABI 视图缺失、certificate 构造失败。
- 根因收窄到 `record_from` 内部某个 nil 分支（identity 已 known、eval_digest、nonce、project_root、real ABI 三视图、facts ABI 视图一致性、FIELDS 逐项比对）。Darwin 上最可能是 facts ABI 与 bridge 上报 real ABI 不一致，或 `engine`/`engine_version` 在 hostedtoolcache 路径下的取值差异 —— **未验证**，需第二段在 `record_from` 各 nil 返回点补 token 后重跑 CI。

### 观测实现
- `src/celerite/lock_fast_path.cr`：`remember_after_lock` 每个 early return 打 `fast-path: lock record miss (<token>)`；`rescue` 改为先打 `fast-path: lock record error (<class>: <message>)` 再返回；读侧 `load_record` 为 nil 时打 `fast-path: lock load miss (no-record <path|unset>)`。
- 全部仅在 `CELERITE_FAST_PATH_DEBUG=1` 时输出；成功路径不新增输出行，保持既有 spec「debug 恰好一行 fast-path 日志」的契约。
- 取舍：`enabled?` 为假的早退不打印 `disabled`（显式配置关闭不是 miss，且会破坏 `spec/m8_lock_fast_path_spec.cr` 的 stderr 干净断言）。

### 本地门禁
- `shards build` → exit 0。
- `crystal tool format --check src spec` → exit 0；`git diff --check` → 空。
- `crystal spec spec/m8_fast_path_mint_spec.cr spec/m8_lock_fast_path_spec.cr` → `46 examples, 0 failures, 0 errors, 0 pending`。
- `crystal spec spec/m8_install_fast_path_spec.cr` → `62 examples, 3 failures`；用 HEAD `fa40157` 编出的 `bin/celerite-head.exe` 复跑同 3 例仍失败（`changed.should be_empty` ×2、`status.should eq(0)`，差异文件 `bundle/ruby/4.0.0/.celerite-runtime-manifest.json`），属本机 Windows + 工作区内 TEMP 的既有环境问题，与本次改动无关。
- 本机限制（不影响 CI）：DSH 沙箱下 `bin\celerite.exe` 与 `crystal build` 产物无法在工作区外建目录（`File::AccessDeniedError: Unable to create directory: '<%TEMP%>\...'`），故本地 spec 以 `TEMP/TMP/TMPDIR=<repo>/.tmp-t612-tmp` 运行；`crystal run` 启动的子进程不受此限。

### 未验证 / 后续切片
- macOS 根因具体分支未定位：下一刀在 `src/celerite/fast_path_store.cr` 的 `record_from` 每个 nil 返回点加 debug token（`identity`/`eval-digest`/`nonce`/`project`/`abi-real`/`facts-abi`/`field:<name>`），重跑 CI 取 macOS 原文。
- 未跑全量 `crystal spec`；按约束未跑 bench。
- 未修 `script/fast-path-gates` 断言、未放宽任何校验；`docs/roadmap.md:96` 未勾选。

## task-613

### 结论
- macOS 根因已定位并修复：**facts 的 `platform` 视图与 bridge 上报的 `Gem::Platform.local.to_s` 拼写不同**。`RuntimeFacts` 直接上报 `RbConfig::CONFIG["arch"]` 原文（`arm64-darwin24`），RubyGems 的 `Gem::Platform` 在 Darwin 上把平台版本拆成独立的 `-` 段（`arm64-darwin-24`）。`FastPathStore.record_from` 的 FIELDS 逐项比对因此在最后一项 `platform` 上恒失败，record 从不落盘，macOS 每次 `hot` 调用都回退 Ruby。
- 提交：`0cf2ca3`（`chore(m8): pinpoint fast-path store record nil branches (task-613)`，只在 `record_from` 各 nil 返回点加 debug token）、`3497b1a`（`fix(m8): reconstruct the RubyGems platform spelling on Darwin (task-613)`，两文件 +45/−16）。
- 修复后 run `47997625777`（head `3497b1a`）：macOS 两腿的 `Run fast-path CI gates` 由红转绿（`summary.json status: passed`，`lock`/`install` 的 `hot_stats` 均为 `[0, 0, 0, 0]`，`bridge: procs=0 rpc=0 req_bytes=0 resp_bytes=0`），ubuntu/windows 四腿仍绿。
- 六腿仍未同时全绿，但剩余红点与本缺陷无关：workflow 第 13 步「Build old binary in detached worktree」只给 Linux 打 `Errno::ENOTSUP → EOPNOTSUPP` 兼容补丁，macOS 上旧基线 `d9009b1` 编不过（`undefined constant Errno::ENOTSUP`）。该步在 macOS 从未通过过（task-611/task-612 的 run 里两腿都倒在第 9 步之前，未走到第 13 步），属独立缺口；`.github/**` 本任务禁改，故未改，见下「缺口」。

### 命中 token（第 1 段，run `47995484622` / head `0cf2ca3`）
macOS 两腿日志逐字一致（`gh run view 47995484622 --log-failed`），原文四条：

```
fast-path-gates: FAIL: FastPathGates::GateFailure: lock fast hot: expected [0, 0, 0, 0], got [1, 1, 80, 1986]
fast-path: lock miss (record)
fast-path: store record miss (field:platform facts=arm64-darwin24 recorded="arm64-darwin-24")
fast-path: lock record miss (record)
```

- 只有 `field:platform` 命中，说明 identity/eval-digest/nonce/source-digest/project/real-ABI 三视图/facts-ABI 一致性全部通过；`platform` 是 `FIELDS` 的最后一项，前六项（`ruby_version`/`patchlevel`/`engine`/`engine_version`/`rubygems_version`/`bundler_version`）都相等。
- 诊断插桩（`0cf2ca3`）不改任何判定：每个 nil 返回点改为 `return record_miss(<token>)`，`record_miss` 在 `CELERITE_FAST_PATH_DEBUG != "1"` 时直接返回，成功路径不新增输出。

### 根因与佐证
- `src/celerite/runtime_facts.cr` 的 `platform_field` 原先把 `CONFIG["arch"]` 原样上报（只给 `mswin32`/`mswin64` 追加 `_60`）；bridge（`assets/bridge/server.rb`）上报的是 `Gem::Platform.local.to_s`，即 `Gem::Platform.new(RbConfig::CONFIG["arch"]).to_s`。
- 本机实测（ruby 4.0.6 / RubyGems 4.0.16，`Gem::Platform.new(x).to_s`）：`arm64-darwin24 → arm64-darwin-24`、`arm64-darwin23 → arm64-darwin-23`、`x86_64-darwin23 → x86_64-darwin-23`；`x86_64-linux → x86_64-linux`、`x86_64-linux-gnu → x86_64-linux-gnu`、`x64-mingw-ucrt → x64-mingw-ucrt`、`x64-mingw32 → x64-mingw32` 原样。CI 实测值 `facts=arm64-darwin24 recorded="arm64-darwin-24"` 与该规则一致（macOS 腿装的是 Ruby 4.0.10 / arm64，`summary.json` 的 `reference_lib` 与 `platform: darwin24` 佐证）。
- 被推翻的假设：
  - 「`project_root` 的 `/var` → `/private/var` 符号链接差异」：用 `sha256("/private/var/.../lock-fast")` 复算得 `da6f51627a5a6f9413e695173e9a28a60cd24f666153dba301a070c529c076c1`，与 `lock load miss` 里的记录文件名完全一致，warm/hot 同 digest，故路径不是根因。
  - 「record 落盘后被 `load` 删除」：写侧同样返回 nil，属确定性的值比较失败，与 parse/删除无关。

### 修法 diff 摘要（`3497b1a`）
- `src/celerite/runtime_facts.cr`
  - `platform_field` 末尾改为 `Field.new(rubygems_platform(value), Source::Rbconfig)`，注释写明 `Gem::Platform.local` 等价于 `Gem::Platform.new(RbConfig::CONFIG["arch"]).to_s`。
  - 新增 `private def self.rubygems_platform(arch : String) : String`：`match = /\A(.+)-darwin(\d+)\z/.match(arch)`，命中则返回 `"#{match[1]}-darwin-#{match[2]}"`，否则原样返回（`_60` 的 Windows 语义不变）。
  - 未放宽任何校验：仍逐项 `==`；未加 `if darwin?` 分支绕过，而是把 **facts 侧重建成 RubyGems 的拼写**，与 bridge 侧同源同值。
- `spec/m8_runtime_facts_spec.cr`
  - `with_fake_ruby` 增 `arch : String = "fake-arch"` 参数，假 `rbconfig.rb` 的 `CONFIG["arch"]` 与 arch 目录名可注入，不依赖宿主平台。
  - 新增 2 例：`reports the RubyGems spelling of the Darwin platform`（`arm64-darwin24 → arm64-darwin-24`、`x86_64-darwin23 → x86_64-darwin-23`）、`keeps arch strings that RubyGems round-trips unchanged`（`x86_64-linux`/`x86_64-linux-gnu`/`x64-mingw-ucrt`/`arm64-darwin` 原样；`mswin64 → mswin64_60`）。

### 修复前后 macOS 对照
| 项 | 修复前（`47995484622` / `0cf2ca3`） | 修复后（`47997625777` / `3497b1a`） |
| --- | --- | --- |
| `Run fast-path CI gates` | failure | success（`fast-path-gates: PASS profile=4.0.24` / `2.7.2`） |
| `lock` hot stats | `[1, 1, 80, 1986]` | `[0, 0, 0, 0]` |
| `install` hot stats | `[1, 1, 80, 1986]` | `[0, 0, 0, 0]` |
| hot stderr | `bridge: procs=1 rpc=1 req_bytes=80 resp_bytes=1986` + `store record miss (field:platform …)` | `bridge: procs=0 rpc=0 req_bytes=0 resp_bytes=0` |
| `summary.json` | `status: failed`（`GateFailure: lock fast hot`） | `status: passed`，`negatives` 四条仍回退、`stats_off.parser_rejected: true` |
| 第一处红步 | 第 9 步 | 第 13 步（旧基线构建，与快路径无关） |

断言产物：artifact `fast-path-macos-latest-bundler-4.0.24`（id `16139459802`），`lock-fast-hot.stdout` = `Writing lockfile to /private/var/folders/.../lock-fast/Gemfile.lock`，`lock_sha256 bf62634d…`，`parity: ["exit","stdout","stderr_without_stats","lock_bytes","tree","manifest"]`。

### 六腿矩阵（本轮全部 run）
| run | head | macOS 2腿 | ubuntu 2腿 | windows 2腿 |
| --- | --- | --- | --- | --- |
| [47989696790](https://github.com/ShiningRay/celerite/actions/runs/47989696790) | `bca9f40` | 红（第 9 步 `store record nil`） | 绿 | 绿 |
| [47995484622](https://github.com/ShiningRay/celerite/actions/runs/47995484622) | `0cf2ca3` | 红（第 9 步，命中 `field:platform`） | 绿 | 绿 |
| [47997625777](https://github.com/ShiningRay/celerite/actions/runs/47997625777) | `3497b1a` | 第 9 步绿、**第 13 步红**（旧基线 `Errno::ENOTSUP`） | 绿 | 绿 |

job id：`47997625777` → macOS 4.0.24 `147244746492`、macOS 2.7.2 `147244746486`、windows 4.0.24 `147244746127`、ubuntu 4.0.24 `147244746467`、windows 2.7.2 `147244746471`、ubuntu 2.7.2 `147244746557`。

### 本地门禁
- `shards build` → exit 0（仅既有 `File.executable?` 弃用警告）。
- `crystal tool format --check src spec` → exit 0；`git diff --check` → 空。
- `crystal spec spec/m8_runtime_facts_spec.cr` → `15 examples, 0 failures`（原 13 + 新 2）。
- `crystal spec spec/m8_fast_path_mint_spec.cr spec/m8_lock_fast_path_spec.cr` → `46 examples, 0 failures, 0 errors, 0 pending`。
- 本机限制（不影响 CI）：DSH 沙箱下 Crystal 产物无法在 `%TEMP%` 建目录（`File::AccessDeniedError: Unable to create directory: ...: 拒绝访问。`，`git stash` 后 pristine HEAD 同样失败），故本地 spec 以 `TMPDIR/TMP/TEMP=<repo>/.tmp-t613-tmp` 运行；另需把 `C:\msys64\usr\bin` 前置 PATH，否则 stdlib openssl 宏的 `sh -c` 失败。

### 缺口与 L96
- **尚未连续一次六腿全绿**，卡点唯一：`.github/workflows/fast-path-gates.yml` 第 13 步的兼容补丁形如
  `if [[ "$RUNNER_OS" == "Linux" ]]; then … sed -i 's/os == Errno::ENOTSUP/os == Errno::EOPNOTSUPP/' src/celerite/filesystem_errors.cr; fi`。
  旧基线 `d9009b1:src/celerite/filesystem_errors.cr:30` 是 `… if os == Errno::ENOTSUP`，当前 HEAD 已在 `1a81392`（`src/celerite/filesystem_errors.cr:30`）改成 `Errno::EOPNOTSUPP`；macOS 的 Crystal 没有 `Errno::ENOTSUP`，故旧基线在 Darwin 编不过。建议把条件改为 `[[ "$RUNNER_OS" != "Windows" ]]`（或 `Linux|macOS`）。可行性依据：同一次 run 里 macOS 用 `EOPNOTSUPP` 编当前二进制成功；`EOPNOTSUPP` 在 Linux/macOS 都有，Windows Crystal 需要保留原字面量，故不能无差别替换。`.github/**` 本任务禁改，未改。
- `docs/roadmap.md:96` 未勾选（macOS 两腿尚未在「六腿全绿」意义上收口，且第 13 步缺口未修）。

### 未验证
- `macos-15-intel`（x86_64）腿：矩阵里只有 `macos-latest`（arm64，`darwin24`）。`Gem::Platform.new("x86_64-darwin23").to_s == "x86_64-darwin-23"` 已在本机 RubyGems 上验证，但未在 Intel macOS runner 上实跑。
- 其它 Darwin 版本号（`darwin22`/`darwin25` 等）：规则 `\A(.+)-darwin(\d+)\z` 与实测 `arm64-darwin24`/`arm64-darwin23`/`x86_64-darwin23` 一致，但未逐一实跑。
- 旧基线在 macOS 上的第 13 步能否在补丁后通过：未实测（需改 `.github/**`）。
- 未跑全量 `crystal spec`；按约束未跑 bench。

## task-614

### 结论
- **矩阵首绿**：run [48004355029](https://github.com/ShiningRay/celerite/actions/runs/48004355029)（head `d4721ce`，push 触发）六腿全绿，且六腿的第 13、14 步均为 `success`。
- 矩阵首绿，但受支持 Ruby 多版本矩阵与 `macos-15-intel` 腿仍未覆盖。
- 改动两笔，均只动 `.github/workflows/fast-path-gates.yml`：
  - `13eb714`（`ci: apply the ENOTSUP compatibility patch on macOS too (task-614)`）：第 13 步条件 `[[ "$RUNNER_OS" == "Linux" ]]` → `[[ "$RUNNER_OS" != "Windows" ]]`，并加注释（Darwin stdlib 无 `Errno::ENOTSUP`，`EOPNOTSUPP` 两侧都有，Windows 保留原字面量）；同笔把 `sed -i 's/…/'` 改为 `sed -i.bak 's/…/'` + `rm -f "$source_file.bak"`，因为 BSD sed 的 `-i` 必须带参数，否则会把脚本当备份后缀。
  - `d4721ce`（`ci: match the macOS shape of the old-binary capability gate (task-614)`）：第 14 步在 macOS 上接受旧基线「更早一处断言」的失败形态，理由见下「第 14 步」。
- 只改第 13 步不够：run `48002911280`（head `13eb714`）macOS 两腿第 13 步绿、第 14 步红，故补第二刀。

### 六腿（run `48004355029` / head `d4721ce`）
| 腿 | job id | 结论 | 第 13 步 | 第 14 步 |
| --- | --- | --- | --- | --- |
| macos-latest / Bundler 2.7.2 | `147266876895` | success | success | success |
| macos-latest / Bundler 4.0.24 | `147266877087` | success | success | success |
| ubuntu-latest / Bundler 2.7.2 | `147266877088` | success | success | success |
| ubuntu-latest / Bundler 4.0.24 | `147266876578` | success | success | success |
| windows-latest / Bundler 2.7.2 | `147266876914` | success | success | success |
| windows-latest / Bundler 4.0.24 | `147266876903` | success | success | success |

原文摘录（macOS 4.0.24 腿，`gh run view --job 147266877087 --log`，去时间戳与 ANSI 色标）：

```
fast-path-gates: PASS profile=4.0.24 artifacts=/Users/runner/work/celerite/celerite/fast-path-gates-artifacts
1 examples, 0 failures, 0 errors, 0 pending
    sed -i.bak 's/os == Errno::ENOTSUP/os == Errno::EOPNOTSUPP/' "$source_file"
old binary failed the capability gate as required (exit=1)
```

### 第 13 步改法
- 原形（`efa8c7d:.github/workflows/fast-path-gates.yml`）：`if [[ "$RUNNER_OS" == "Linux" ]]; then` 只包住 `src/celerite/filesystem_errors.cr` 的 `sed`，随后的 `shards build` 用打过补丁的源码。
- 旧基线 `d9009b1:src/celerite/filesystem_errors.cr:30` = `return OperationNotSupportedError.new(path, action) if os == Errno::ENOTSUP`，该行位于 `{% unless flag?(:win32) %}`（第 28 行）内，Windows 上整段被编译掉，故 Windows 腿无需补丁；当前 HEAD 已在 `src/celerite/filesystem_errors.cr:30` 用 `Errno::EOPNOTSUPP`。Darwin 的 Crystal stdlib 没有 `Errno::ENOTSUP`，必须替换；`EOPNOTSUPP` 在 Linux/macOS 都有。
- BSD sed 兼容：macOS 上 `sed -i 's/…/'` 会吞掉脚本参数、报 invalid command，故 `-i.bak` + 删备份；GNU sed 4.9 本机模拟同样通过（1 处命中、替换生效、备份被删）。

### 第 14 步（超出任务书「最小改动」的附加改动，请审计注意）
- run `48002911280`（head `13eb714`）macOS 两腿原文一致：第 13 步 success，第 14 步 failure：

```
1) install takes the no-Ruby fast path on an unchanged project CI capability: expected_miss_after_lock_tamper
   Failure/Error: stats.should eq({0, 0, 0, 0})
   # spec/m8_install_fast_path_spec.cr:1765
1 examples, 1 failures, 0 errors, 0 pending
Failed examples:
crystal spec spec/m8_install_fast_path_spec.cr:1759 # install takes the no-Ruby fast path on an unchanged project CI capability: expected_miss_after_lock_tamper
```

- 机理：task-613 的 Darwin 平台拼写修复是 `3497b1a`，不在旧基线 `d9009b1` 里，旧基线在 macOS 上根本没走 lock 快路径。同一例（`spec/m8_install_fast_path_spec.cr:1759`）先在 warm 前置断言（第 1763–1765 行 `stats.should eq({0, 0, 0, 0})`）就红，走不到第 1772 行的 `fail "expected_miss_after_lock_tamper: stats=…"`。Linux/Windows 旧基线能走到第 1772 行，原 grep 不变。
- 现改法：第 14 步按 `RUNNER_OS` 分支——macOS 上要求「同一例失败」且失败点为 `Failure/Error: stats.should eq({0, 0, 0, 0})`；其余平台仍要求 `expected_miss_after_lock_tamper: stats=`。
- 未放宽的边界：旧二进制仍必须**非零退出**（`if [[ $status -eq 0 ]]` 分支未动）；macOS 分支两条 `grep -F` 任一不命中即因 `set -e` 失败；未改 spec、未改 `script/fast-path-gates` 判据。

### 本地门禁
- `ruby -ryaml -e 'YAML.load_file(".github/workflows/fast-path-gates.yml")'` → OK（`matrix.os=[windows-latest, ubuntu-latest, macos-latest]`、`matrix.bundler_ref=[4.0.24, 2.7.2]`）。
- `git diff --check` → 空（exit 0）；`crystal tool format --check src spec` → exit 0。
- workflow 文件保持 LF（`.gitattributes` 的 `* -text`），两笔提交只碰 `.github/workflows/fast-path-gates.yml`。

### 缺口
- 矩阵首绿，但受支持 Ruby 多版本矩阵与 `macos-15-intel` 腿仍未覆盖：workflow 矩阵是 `os × bundler_ref`（4.0.24 / 2.7.2），没有 Ruby 版本维度；macOS 只有 `macos-latest`（arm64、`darwin24`），无 x86_64 Intel 腿。
- macOS 第 14 步语义弱于 Linux/Windows：它证明「旧基线在 Darwin 没有快路径」，未证明「旧基线在 Darwin 走进快路径后被 tamper 断言拦住」——后者在 `d9009b1` 上不可能出现。
- `docs/roadmap.md:96` 未勾选，勾选留给审计裁定。

### 未验证
- 无 Darwin 主机，macOS 分支未本地实跑；macOS 结论全部取自 CI 日志。
- 未跑全量 `crystal spec`；按约束未跑 bench。

## task-617 L96 矩阵收口

### 定义
- 本节补 `docs/roadmap.md:96` 第二项门槛的「受支持 Ruby 多版本矩阵」：矩阵在 task-614 的 `os × bundler_ref` 上再乘一维 `ruby`，由 run 实证 12 腿全绿。
- 受支持 Ruby 的两档取 `3.2` 与 `4.0`。依据：`celerite.gemspec:26` `required_ruby_version = ">= 3.2"`；`docs/compatibility.md:8` 写 4.0 / 2.7 系列的 Ruby 下限是 3.2.0；上游 Bundler 4.0.24 的 `.upstream-specs/v4.0.24/bundler/bundler.gemspec:32` 是 `s.required_ruby_version     = ">= 3.2.0"`（`:35` 为 `required_rubygems_version = ">= 3.4.1"`）——**上游 Bundler 4 未排除 3.2**，故不需要把低档抬到 3.3，也没有任何组合因上游不兼容而红，矩阵**不使用 `exclude:`**。
- workflow 矩阵定义（`.github/workflows/fast-path-gates.yml`）：`:27` `os: [windows-latest, ubuntu-latest, macos-latest]`、`:34` `ruby: ["3.2", "4.0"]`、`:35` `bundler_ref: ["4.0.24", "2.7.2"]`、`:19` `fail-fast: false`；`:50` `ruby-version: ${{ matrix.ruby }}`；`:57` 新增步骤 `Record Ruby and Bundler versions` 打印 `ruby -v` / `gem -v` / `gem list -e bundler` / `bundle _4.0.24_ -v` / `bundle _2.7.2_ -v`；`:193` artifact 名改为 `fast-path-${{ matrix.os }}-ruby-${{ matrix.ruby }}-bundler-${{ matrix.bundler_ref }}`（`upload-artifact@v4` 同 run 内 artifact 重名会失败，故必须带 ruby 维）。

### 运行记录
- run [48013621895](https://github.com/ShiningRay/celerite/actions/runs/48013621895)：event `push`，head `d300ee208dde40ba50da6dd7190d575b95a15392`（`d300ee2`，`ci(m7): run gate matrix across supported Ruby versions and record plan (task-617)`），status `completed`，conclusion `success`，12 jobs 全 `success`。
- 同 commit 另用 `gh workflow run fast-path-gates.yml --ref main` 触发了一次副本 run `48013794659`，已 `gh run cancel` 取消，避免同一 head 双跑；采信的是 push 触发的 `48013621895`。
- 12 腿（`gh run view 48013621895 --json jobs`）：

| os | ruby | bundler_ref | job id | conclusion |
| --- | --- | --- | --- | --- |
| windows-latest | 3.2 | 4.0.24 | `147297243872` | success |
| windows-latest | 3.2 | 2.7.2 | `147297243851` | success |
| windows-latest | 4.0 | 4.0.24 | `147297244031` | success |
| windows-latest | 4.0 | 2.7.2 | `147297243998` | success |
| ubuntu-latest | 3.2 | 4.0.24 | `147297243453` | success |
| ubuntu-latest | 3.2 | 2.7.2 | `147297243913` | success |
| ubuntu-latest | 4.0 | 4.0.24 | `147297243926` | success |
| ubuntu-latest | 4.0 | 2.7.2 | `147297243790` | success |
| macos-latest | 3.2 | 4.0.24 | `147297243850` | success |
| macos-latest | 3.2 | 2.7.2 | `147297243788` | success |
| macos-latest | 4.0 | 4.0.24 | `147297244000` | success |
| macos-latest | 4.0 | 2.7.2 | `147297244003` | success |

### 每腿版本行原文（`Record Ruby and Bundler versions`）
同一 Ruby 档的五行在三个 os 上只有平台后缀不同，逐腿取值如下（取自 12 腿各自日志，`--log` 去前缀后原文）：

| 腿组 | `ruby -v` | `gem -v` | `gem list -e bundler` | `bundle _4.0.24_ -v` | `bundle _2.7.2_ -v` |
| --- | --- | --- | --- | --- | --- |
| windows / ruby 3.2 | `ruby 3.2.11 (2026-03-27 revision 5483bfc1ae) [x64-mingw-ucrt]` | `3.4.19` | `bundler (4.1.1, 4.0.24, 2.7.2, default: 2.4.19)` | `4.0.24` | `Bundler version 2.7.2` |
| windows / ruby 4.0 | `ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM [x64-mingw-ucrt]` | `4.0.20` | `bundler (4.1.1, 4.0.24, default: 4.0.20, 2.7.2)` | `4.0.24` | `Bundler version 2.7.2` |
| ubuntu / ruby 3.2 | `ruby 3.2.11 (2026-03-27 revision 5483bfc1ae) [x86_64-linux]` | `3.4.19` | `bundler (4.0.24, 2.7.2, default: 2.4.19)` | `4.0.24` | `Bundler version 2.7.2` |
| ubuntu / ruby 4.0 | `ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM [x86_64-linux]` | `4.0.20` | `bundler (4.0.24, default: 4.0.20, 2.7.2)` | `4.0.24` | `Bundler version 2.7.2` |
| macos / ruby 3.2 | `ruby 3.2.11 (2026-03-27 revision 5483bfc1ae) [arm64-darwin23]` | `3.4.19` | `bundler (4.0.24, 2.7.2, default: 2.4.19)` | `4.0.24` | `Bundler version 2.7.2` |
| macos / ruby 4.0 | `ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM [arm64-darwin24]` | `4.0.20` | `bundler (4.0.24, default: 4.0.20, 2.7.2)` | `4.0.24` | `Bundler version 2.7.2` |

- 说明两处易误读：`bundle _4.0.24_ -v` 在 Bundler 4 上只打印 `4.0.24`（不再带 `Bundler version ` 前缀），`bundle _2.7.2_ -v` 仍打印 `Bundler version 2.7.2`；Windows 腿的 `gem list -e bundler` 多出 `4.1.1`，因为 `ruby/setup-ruby@v1` 为修 `bin/bundle` 在 bash 下的启动问题会自动装最新的 Bundler（日志原文 `Installing latest Bundler for ruby-3.2.11 on Windows because bin/bundle does not work in bash otherwise`）。
- 其余门禁在 12 腿上的取值：`Run fast-path CI gates` 各腿分别打出 `fast-path-gates: PASS profile=4.0.24 …` 与 `PASS profile=2.7.2 …`（artifacts 路径按 runner 工作区不同）；`Plan cache and process lock specs` 为 `68 examples, 0 failures, 0 errors, 0 pending`（`spec/m8_plan_cache_spec.cr`）与 `1 examples, 0 failures, 0 errors, 0 pending`（`spec/process_lock_spec.cr`）；`Require old binary to fail the capability example` 在 12 腿都打出 `old binary failed the capability gate as required (exit=1)`。

### 缺口
- **无 `macos-15-intel` 腿**：矩阵仍是 `macos-latest`（实测 `[arm64-darwin24]`），x86_64 Darwin 未覆盖。
- **无 `actions/cache`**：workflow 内 `cache` 字样只出现在步骤名 `Plan cache and process lock specs`（`:85`）与 spec 文件名（`:86`），没有任何依赖缓存，12 腿每跑都重新装 Bundler。
- **主 `ci.yml` 仍 `disabled_manually`**（workflow id `410175901`，`gh api` 返回 `state=disabled_manually`）：本任务的 Ruby 矩阵只挂在 gate 级 workflow 上，全量 `ci.yml` 的 Ruby 覆盖仍缺席；启用属仓库设置写操作，未获授权，本轮未启用，仅记为声明缺口。
- **矩阵只覆盖 gate 级**：`fast-path-gates.yml` 跑的是轻量驱动检查（`ruby -c server.rb` / `bin_stubs_test.rb` / `fast_path_gates_test.rb`）加两个 spec（`spec/m8_plan_cache_spec.cr`、`spec/process_lock_spec.cr`），不是全量 `crystal spec`；矩阵绿不等于全量 spec 在多 Ruby 上绿。
- 补记基线：run [48005537414](https://github.com/ShiningRay/celerite/actions/runs/48005537414)（head `5984e28`，event `push`，conclusion `success`）为 task-617 开工前的六腿绿基线（`os × bundler_ref`，无 ruby 维）。

### 未验证
- `docs/roadmap.md:96` 未勾选（task-617 明确由后续任务勾选）；勾选不影响 `docs/roadmap.md:98` 的「未完整通过」。
- 全量 `crystal spec` 在 Ruby 3.2 / 4.0 两档上未跑：本任务只跑 gate 级两个 spec 与 workflow 内既有门禁。
- `macos-15-intel`（x86_64）与 `actions/cache` 均未落地，属后续切片。