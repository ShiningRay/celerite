# M7-8 上游 lockfile 套件：真实驱动、退出码与失败分桶（claims）

本文件是 M7-8 的断言账本：把 `../compat-evidence/` 与 `../../script/upstream-specs` 已取证的结论逐条固化为可复跑断言。原始建档、逐字输出与分桶快照仍留在 evidence，本文件只写结论与判据。范围 = `script/upstream-specs`（上游 Bundler lockfile 家族 harness）的驱动方式、退出码语义、覆盖边界与失败分桶，以及被该套件点出的 lockfile 行为断言；度量数字归 `../compat-report.md` 的 Current metrics，不进本文件。

## C-M7-8-001 套件经 PATH 上的 `bundle` shim 把上游例内的 `bundle` 调用真实路由到 Celerite

- 状态：已实现
- 参考行为（4.0.24）：上游 `bundle` 调用统一走 `spec/support/helpers.rb:70-100` 的 `def bundle(cmd, options = {}, &block)`，它取 `bundle_bin`（默认 `installed_bindir.join("bundle")`）并把 `:env`/`:dir`/`:raise_on_error` 从 options 里摘出来，其余转成 `" --#{k} #{v}"` 形式的 argv。
- 我方行为：`script/upstream-specs:244-276` 在 shim 目录写 `bundle`/`bundle.cmd`/`bundle.bat` 并把该目录前置进 `PATH`；`:357-362` 默认把 `rspec_pre_args` 设为 `-r script/upstream-specs-celerite-override.rb`；`script/upstream-specs-celerite-override.rb:29-60` 重写 `Spec::Helpers#bundle`，按 `CELERITE_BIN` 取二进制、映射 `:env`/`:raise_on_error`/`:dir` 并清空 `BUNDLE_GEMFILE`。
- 判据：`bash script/upstream-specs`
- 边界：`CELERITE_SKIP_TEST_DEPS=1` 时跳过上游 `install_test_deps`（`spec/support/rubygems_ext.rb:30-32`、`:58-67`），故部分用例依赖的 dev 依赖不在场。
- 生效：task-8（默认加载 override）
- 取代：无

## C-M7-8-002 `CELERITE_BUNDLE_HELPER_OVERRIDE=0` 退回基线驱动，报告打印 `WARNING: NOT driving celerite`

- 状态：已实现
- 参考行为（4.0.24）：基线驱动即上游 binstub 自身，此时套件结果不代表 Celerite。
- 我方行为：`script/upstream-specs:357-362` 只在 `CELERITE_BUNDLE_HELPER_OVERRIDE` 不为 `0` 时才注入 `-r` override；`:389` 用 `grep -c -E 'celerite(\.exe)? '` 统计真实驱动次数写进 `- real-drive: <n> celerite invocations`（`:482`），为 0 时打印 `- WARNING: NOT driving celerite (helper override disabled or not applied)`（`:484`）。
- 判据：`CELERITE_BUNDLE_HELPER_OVERRIDE=0 bash script/upstream-specs`
- 边界：警告只是报告行，不改变退出码；误以为「跑过」的风险由该行与 real-drive 计数共同承担。
- 生效：task-8
- 取代：无

## C-M7-8-003 rspec 的非零退出经 `pipefail` 传成 harness 的退出码

- 状态：已实现
- 参考行为（4.0.24）：上游套件以 rspec 退出码表达「有失败」，harness 不得吞掉。
- 我方行为：`script/upstream-specs:52` 为 `set -uo pipefail`；`:364`/`:366` 的 rspec 调用行不带 `|| true`；`:369` 记 `rspec_status=$?`，报告仍照常写完（`:461-502`），`:514` 为 `exit "$harness_rc"`（`harness_rc` 默认等于 `rspec_status`）。
- 判据：`bash script/upstream-specs`
- 边界：脚本里仍有若干 `|| true`（`:107` 的 sparse-checkout、`:234-236` 的 gem fetch/generate_index、`:262` 的 chmod、`:325-337` 的探测、`:370`/`:372`/`:389` 的 tail/grep 统计），它们都不在 rspec 退出码通路上；`docs/compat-report.md` 里「移除 line 64 附近 `|| true`」的措辞指向那次 rspec 管道改动，而非 `:64` 本身。
- 生效：task-8（2026-11-10）
- 取代：无

## C-M7-8-004 套件只跑 lockfile 家族的 `spec/lock/lockfile_spec.rb`，不作 full upstream suite 声明

- 状态：已声明差异
- 参考行为（4.0.24）：上游 Bundler 的 spec 树包含 resolver/runtime/resource/plugins 等多个家族；只跑 lockfile 家族不能替代整体兼容性结论。
- 我方行为：`script/upstream-specs:364`/`:366` 只把 `spec/lock/lockfile_spec.rb` 传给 rspec。
- 判据：`bash script/upstream-specs`
- 边界：其余家族只有选定差分行为覆盖；`docs/upstream-spec-spike.md` 记录初始适用性评估；pending 与未执行用例、以及「由参考 Ruby runtime 提供」的行为都不算通过——覆盖边界的正式措辞在 `../compat-report.md` 的 `## Upstream spec suite coverage boundary` 节。
- 生效：task-8
- 取代：无

## C-M7-8-005 失败按异常类与消息特征分到七个桶，harness 与离线重算共用同一规则模块

- 状态：已实现
- 参考行为（4.0.24）：上游失败原因分环境（artifice 不可达、网络策略、Low-IL 共享内存、跳过 dev 依赖）与产品两类，混在一起无法判断兼容性缺口。
- 我方行为：`script/upstream-specs-buckets.rb:7-19` 的规则表自上而下首命中，`:42` 的 `classify(klass, message, backtrace)` 产出 `env:out-of-process-artifice`（task-193 由 `env:artifice-unreachable` 更名，判定条件与桶序不变）/`env:network-policy`/`env:low-il-shm`/`env:test-deps-skipped`/`fixture:missing-gem-files`/`fixture:fetch-failed`/`product:candidates` 七个桶；`script/upstream-specs:199-234` 用 `-r script/upstream-specs-buckets.rb` 调同一函数写 `failure-buckets.md`，`:210-212` 的注释明写「规则表放在该模块里，离线重算也走同一分类」。
- 判据：`bash script/upstream-specs`
- 边界：桶名与顺序由 `:30-37` 的 `ORDER` 固定；分桶只用于归因，不改变 rspec 退出码。
- 生效：task-91
- 取代：无

## C-M7-8-006 断言失败一律归 `product:candidates`，不因消息里出现 `Fetching ` 落入夹具桶

- 状态：已实现
- 参考行为（4.0.24）：锁体断言失败是产品行为差异；夹具问题不会表现为 `RSpec::Expectations::ExpectationNotMetError`。
- 我方行为：`script/upstream-specs-buckets.rb:48` 在 `klass == ASSERTION_CLASS`（`RSpec::Expectations::ExpectationNotMetError`）时直接返回 `product:candidates`，`:49` 对消息同时含 `expected:` 与 `got:` 的也归产品桶，两者都排在 `:53` 的 `text.include?("Fetching ")` 判定之前；`:26` 的注释记录该顺序来自 task-86 发现「`got:` 文本合法包含 `Fetching source index ...` 导致锁体断言被扫进夹具桶」。
- 判据：`bash script/upstream-specs`
- 边界：仅对异常类与该消息形态成立；其他失败仍按 `Fetching ` 归 `fixture:fetch-failed`。
- 生效：task-91
- 取代：无

## C-M7-8-007 环境类桶先于产品类桶判定

- 状态：已实现
- 参考行为（4.0.24）：引用环境字符串（`Could not reach host`、`HTTP 403`、`0xC0000022`、`sinatra/base`）的断言失败仍属环境问题。
- 我方行为：`script/upstream-specs-buckets.rb:44-47` 的四条环境判定（artifice 不可达、403、`NtCreateDirectoryObject`/`0xC0000022`、缺 dev 依赖）都排在 `:48` 的异常类判定之前；`:21-26` 的注释说明该顺序的理由。
- 判据：`bash script/upstream-specs`
- 边界：环境桶由宿主条件决定，同一用例在不同宿主上可能换桶；换桶不等于产品行为改变。
- 生效：task-91
- 取代：无

## C-M7-8-008 CHECKSUMS 段整行缺失时 `install` 打印 `Resolving dependencies...` 并真解析

- 状态：已实现
- 参考行为（4.0.24）：`lib/bundler/definition.rb:626-628` `install_needed?` = `resolve_needed? || missing_specs?`；`:647-649` `resolve_needed?` = `unlocking? || something_changed?`；`:630-645` `something_changed?` 里 `:641` 的 `@locked_spec_with_missing_checksums` 无条件参与，故缺行必然触发解析，`:342-363` 的 `resolve` 走 `start_resolution` 后由 `lib/bundler/resolver.rb:34` 打印该行。缺行由 `lib/bundler/lockfile_parser.rb:259-288` 登记 nil、经 `lib/bundler/checksum.rb:204-206` 的 `missing?` 判定。
- 我方行为：`src/celerite/definition.cr:598` 的 `checksums_need_refresh?` 返回 `ChecksumsRefreshReason?`（`:580-583` 定义 `Missing`/`Empty`），`:619` 对缺行返回 `Missing`；`src/celerite/cli/commands_install.cr:369` 据此放弃复用、`:376` 只在成因为 `Empty` 且 profile 非 2.x 时抑制 `show_resolving`。
- 判据：`bash script/differential checksums-refresh-cache-deleted`；`crystal spec spec/m7_checksums_trigger_spec.cr`
- 边界：该夹具用预置初态替代中间步骤；`file://` 索引不写 digest，故两侧只补回裸行；空值形态在 2.7.2 上未实测（见 C-M7-8-009）。
- 生效：task-116
- 取代：无

## C-M7-8-009 CHECKSUMS 条目存在但值空时不触发解析，`install` 不打印 `Resolving dependencies...`

- 状态：已实现
- 参考行为（4.0.24）：`lib/bundler/definition.rb:642` 把空值形态交给 `:651-659` 的 `empty_checksums_actionable?`，后者读 `sources.local_mode?`，求值发生在 `setup_domain!` 的 `remote!` 之前故为 local，返回 false，于是 `something_changed?` 不成立、只 debug 一句 `Found no changes, using resolution from the lockfile`。空值由 `lib/bundler/checksum.rb:207-212` 的 `empty?` 判定。
- 我方行为：`src/celerite/definition.cr:620` 对空值返回 `ChecksumsRefreshReason::Empty`；`src/celerite/cli/commands_install.cr:376` 在成因为 `Empty` 且 bridge profile 不以 `2.` 开头时把 `show_resolving` 置 false；`src/celerite/cli/commands.cr:3025` 的 `lock` 侧只看成因是否为 nil。
- 判据：`bash script/differential checksums-empty-lock`；`crystal spec spec/m7_checksums_trigger_spec.cr`
- 边界：2.7.2 的 `lib/bundler/definition.rb:599-600` 把 `@locked_spec_with_empty_checksums` 直接并入 `resolve_needed?`，预计会打印该行，但我方抑制只作用于非 2.x；该形态在 2.7.2 上未实测（见 C-M7-8-016）。
- 生效：task-116
- 取代：无

## C-M7-8-010 锁依赖边缺失时自愈保持锁定版本，不升级到索引里的更高版本

- 状态：已实现
- 参考行为（4.0.24）：`lib/bundler/definition.rb:699-708` 的 `materialize` 捕获 `IncorrectLockfileDependencies` 后调 `reresolve_without([e.spec])`；`:782-785` 的 `reresolve_without` 只做 `resolution_base.delete(incomplete_specs)`；`:1321-1328` 的 `new_resolution_base` 仍把 `@originally_locked_specs` 交给 `Resolver::Base`（`lib/bundler/resolver/base.rb:10-33`），`@gems_to_unlock` 未被触碰，故 `Package#locked_version` 仍指向锁定版本、由 `lib/bundler/gem_version_promoter.rb:134-145` 的 `post_sort` 提到首位。
- 我方行为：`src/celerite/resolution.cr:1704` 的 `refresh_locked_dependencies` 负责补边；自愈分支不再写 `@unlock`，改为 `@excluded_locked_names << name` 并置 `@heal_locked_edges`，另新增 `preferred_locked_versions` 经 `make_source` 传入 `Resolver::ResolutionSource`，使被移出候选表的行仍贡献 `locked_version`。
- 判据：`bash script/differential install-autoheals-locked-dependency-edges`；`crystal spec spec/m7_lock_autoheal_spec.cr`
- 边界：宿主 gem 可见形态下我方多打 3–4 行 `Resolving dependencies...` 而参考 2 行，该形态依赖宿主安装状态故未做夹具；自愈只覆盖 GEM 源的锁定行，PATH/GIT 行的依赖边未纳入；`lock` 仍不补依赖边。
- 生效：task-115
- 取代：无

## C-M7-8-011 锁定 spec 行缺失但依赖边仍在时，`lock` 按参考剔除该行并重解析

- 状态：已实现
- 参考行为（4.0.24）：`lib/bundler/definition.rb:973-1015` 的 `check_lockfile` 用 `@locked_specs.validate_deps(s)` 分流 `:missing`/`:invalid`（`lib/bundler/spec_set.rb:87-96`），`:1001-1002` 记下首个缺行名，缺行/无效则把该 spec 从锁定集合删掉再解析；`lib/bundler/cli/lock.rb:78-97` 是 `lock` 的落盘路径。
- 我方行为：`src/celerite/resolution.cr:447` 提供 `incomplete_locked_spec_names`、`:669` 的 `drop_incomplete_locked_specs` 开关在 `:1195-1203` 把命中行并入 `@dropped_locked_names` 与 `@excluded_locked_names`，`:2113` 在构造时跳过这些名字；`src/celerite/cli/commands.cr:3032` 在 `lock` 路径打开该开关。
- 判据：`bash script/differential lock-missing-locked-spec-line`；`crystal spec spec/m7_lock_missing_spec_row_spec.cr`
- 边界：只覆盖 GEM 源的锁定行；`lock` 不补依赖边（那是 install 侧的自愈，见 C-M7-8-010）。
- 生效：task-117
- 取代：无

## C-M7-8-012 `--local` 且锁已存在时不再无条件复用锁定集合，Gemfile 新增的未安装依赖报 exit 7

- 状态：已实现
- 参考行为（4.0.24）：`lib/bundler/definition.rb:190` 的 `setup_domain!` 决定是否走远端源，`:342` 的 `resolve` 据 `no_resolve_needed?` 早返回，`:1051` 的 `converge_dependencies` 处理收敛；本地模式下缺失依赖由 `lib/bundler/resolver.rb:334` 的 `raise_not_found!` 报 `Could not find gem '<name>' in locally installed gems.`。
- 我方行为：`src/celerite/resolution.cr:1076` 的早返回条件加上 `lockfile_covers_all_dependencies?(deps)`（`:1323`，实现为「锁里 spec 名集合覆盖全部依赖名」），故锁里完全没有的依赖不会被静默丢弃，改由本地源报未找到并 exit 7、不写锁。
- 判据：`bash script/differential install-local-new-dep-not-installed`；`crystal spec spec/m7_local_install_missing_dep_spec.cr`
- 边界：该夹具用 `file://` 索引 + 预置 `bundle-preset`，只覆盖 `install --local`；`update --local` 的同形分歧靠同一修复消除但只有手工 A/B，无常驻夹具。
- 生效：task-120
- 取代：无

## C-M7-8-013 上游夹具仓被毒化时 harness 自愈，取不到本机 rake 缓存则 fail-open 并告警

- 状态：已实现
- 参考行为（4.0.24）：`spec/spec_helper.rb:141` 的 `before(:suite)` 调 `build_repo1`；`spec/support/builders.rb:29-31` 复制 `rake_path` 到 `gem_repo1/gems/`；`rake_path` 由 `spec/support/path.rb:298-300`/`:322-324` 在 `tmp/gems/base/<engine>/<ruby_version>` 下 glob `rake-*.gem` 解析，而该缓存只由 `spec/support/rubygems_ext.rb:58-67` 的 `install_test_deps` 播种——`CELERITE_SKIP_TEST_DEPS=1` 跳过它。缺 gem 时 `builders.rb:269-275` 的 `build_repo` 已 `mkdir_p` 过目录、`return if File.directory?(path)` 使空仓永久保留，`:183-186` 的 `build_repo2` 再 `cp_r` 复制空仓。
- 我方行为：`script/upstream-specs:121-156` 在 rspec 之前检查：`remote1/gems` 存在但无 `*.gem` 则删 `remote1` 与 `remote2`；`tmp/gems/base` 下无 `rake-*.gem` 则从 `Gem::Specification.find_by_name("rake").cache_file`（回退 `Gem.default_dir/cache/rake-*.gem`）复制进 `<engine>/<ruby_version>/cache/`；两者都取不到时打印 warning 并保留旧空仓库，不伪造成通过。
- 判据：`CELERITE_SKIP_TEST_DEPS=1 bash script/upstream-specs`
- 边界：修复依赖本机 rake gem 缓存；不改上游 spec 源码、不跳过也不弱化任何断言。
- 生效：task-23
- 取代：无

## C-M7-8-014 harness 的报告只写 `.upstream-specs/`，不写 `docs/`

- 状态：已实现
- 参考行为（4.0.24）：策展证据文档由人工追加，机器跑出来的快照不能直接进文档树。
- 我方行为：`script/upstream-specs:117-118` 把 `rspec-output.json` 与 `failure-buckets.md` 落在 `.upstream-specs/`；注释（`:34-35`）明写 harness 不得写 `docs/`。
- 判据：`bash script/upstream-specs`
- 边界：`.upstream-specs/` 是工作目录产物，不入库；`docs/compat-matrix/generated/` 下的策展文件由人工从产物摘录。
- 生效：task-8
- 取代：无

## C-M7-8-015 harness 只探测既有 celerite 二进制，不自行重建

- 状态：已实现
- 参考行为（4.0.24）：上游套件测的是 CLI 行为，二进制从哪来不属于套件职责。
- 我方行为：`script/upstream-specs:68-79` 只检查 `bin/celerite` 或 `bin/celerite.exe` 是否存在，缺失则 `:78` 退出 127，全程不调用 `shards build`。
- 判据：`bash script/upstream-specs`
- 边界：套件结果绑定当时的二进制时间戳，结论只在同一构建上可比；换构建后必须重采。
- 生效：task-8
- 取代：无

## C-M7-8-016 套件结论只覆盖 4.0.24 profile，2.7.2 未复采

- 状态：未验证
- 参考行为（2.7.2）：上游在 2.7.2 与 4.0.24 上的 lockfile 行为存在已知差异（例如空 CHECKSUMS 条目会直接并入 `resolve_needed?`，见 `lib/bundler/definition.rb:599-600`）。
- 我方行为：未改代码；`script/upstream-specs` 的 `UPSTREAM_REV` 默认 `v4.0.24`（`:32`），`.upstream-specs/v2.7.2` 下无 bundler checkout，故 2.7.2 从未在本 harness 上跑过。
- 判据：`UPSTREAM_REV=v2.7.2 bash script/upstream-specs`
- 边界：该组合当前跑不起来（缺 checkout），因此 2.7.2 侧的套件结论为空——不是「无差异」，只是未验证；2.7.2 的兼容结论目前只由差分夹具的定向用例支撑。
- 生效：task-118（复采记录中明确标注该 profile 未复采）
- 取代：无

## C-M7-8-017 补充 CHECKSUMS digest 与 `path_expander` 锁体行的两处未对齐

- 状态：已取代
- 参考行为（4.0.24）：`spec/lock/lockfile_spec.rb:1682`（`fills empty CHECKSUMS entries when not frozen, even if every gem is already installed`）要求把每个已安装 gem 的 CHECKSUMS digest 补齐；`spec/lock/lockfile_spec.rb:2215` 要求自愈后锁体含 `path_expander (1.1.1)` 行。
- 我方行为：未改代码；复采中该两处仍为失败，归入 `product:candidates`，尚未取到 oracle 也未修复。
- 判据：`bash script/upstream-specs`
- 边界：本轮只做到「定性为产品候选」，具体差异字节与参考写法的对照仍需一轮离线 oracle；在取到 oracle 之前不得当作已对齐。
- 生效：task-118
- 取代：C-M7-8-021（task-193 复采后 product 候选归零）

## C-M7-8-018 完整锁里指向 `bundler` 的依赖边不再让锁被误判为不完整而重写

- 状态：已实现
- 参考行为（4.0.24；2.7.2 同族）：`bundler` 没有自己的 spec 行，参考只在 CHECKSUMS 里合成 `LazySpecification`（`lib/bundler/lockfile_parser.rb:274-276`），它永不进解析器；`SpecSet#validate_deps`（`spec_set.rb:87-96`）在依赖边校验里同层跳过该名字，故指向 `bundler` 的边不会让完整锁看起来未被覆盖。
- 我方行为：`src/celerite/resolution.cr` 的 `lockfile_covers_dependencies?` 在 spec 依赖边循环首行跳过 `bundler`（与 `:1488` 依赖名循环的 `next if dep.name == "bundler"`、`incomplete_locked_names` 的同类跳过一致），rails 规模的 `bundler (>= 1.15.0)` 边因此不再把 `install` 推回 `run_resolution` 重写锁。
- 判据：`bash script/differential install-keeps-lock-with-bundler-edge`；`crystal spec spec/m7_install_keeps_lock_with_bundler_edge_spec.cr`
- 边界：修复与夹具在 task-166 的分支上（main 为 `1a66a38`/`74fb6e4`），双 profile PASS、spec 1 例通过；本账本所在提交（`045f778`）尚未并入该夹具与 spec，在本树跑判据只会得到 0 例静默通过，合入前不得据此判为已验证。
- 生效：task-166（1a66a38）
- 取代：无

## C-M7-8-019 `install` 重写锁时依赖行按字母序输出，锁内容与 `lock` 的产物一致

- 状态：已实现
- 参考行为（4.0.24）：`lib/bundler/lazy_specification.rb:117` 的 `to_lock` 把 spec 的依赖行按 `dep.to_s` 排序并去重，故 `lock` 与任何重写路径写出的行序都相同
- 我方行为：`src/celerite/lockfile/model.cr:110-124` 在 GEM 段渲染前对依赖行 `String.build` → `.uniq` → `.sort!`；`src/celerite/resolution.cr:1769-1775` 与 `:1785-1789` 用 `dependency_lock_lines` 做集合比较，纯换序不再算需要修复，故不会多写一次锁或多打一行 `Resolving dependencies...`
- 判据：`bash script/differential install-rewrites-lock-in-lock-order`；`crystal spec spec/m7_install_lock_dep_order_spec.cr`
- 边界：夹具用本地合成桩（`extra/vendor/cache`）而非真实 gem；`lock` 之后 `install --local` 不多出 `Resolving dependencies...` 由该夹具的 stdout 对照间接钉住，未单独断写盘次数；渲染时的排序与去重由 spec 钉住
- 生效：task-175（4b757bc）
- 取代：无

## C-M7-8-020 artifice 桶在 real-drive 下结构性不可判定，已改判为 `env:out-of-process-artifice`

- 状态：已声明差异
- 参考行为（4.0.24）：上游 `bundler/spec/support/helpers.rb:154-177` 把 `spec/support/artifice/*.rb` 桩以 `RUBYOPT=-r<stub>.rb` 注入同一个 Ruby 进程，`https://gem.repo{1..4}` 因此解析到桩，锁体行为在「无真网」前提下可判定。
- 我方行为：`script/upstream-specs-celerite-override.rb:39-41` 删除 `:requires`/`:load_path`/`:artifice` 选项，`:57-59` 以 `sys_exec` 起原生 `bin/celerite`——桩在子进程里拿不到，celerite 只能按真网访问 `gem.repoN`，失败消息固定为 `Could not reach host`。`script/upstream-specs-buckets.rb:44` 因而把这些失败归入 `env:out-of-process-artifice`（task-193 之前名为 `env:artifice-unreachable`）。
- 判据：`bash script/upstream-specs`；报告 `.upstream-specs/upstream-lockfile-v4.0.24-20261123T132826Z.md` 的 `## Failure buckets` 节（44 条 `env:out-of-process-artifice`，同报告 `real-drive: 69 celerite invocations`）。
- 边界：跨进程桩注入不可能，非产品缺口；该桶在 real-drive 下结构性不可判定，只有改跑参考侧 Ruby 驱动或另建「桩代理」通道（把 Rack app 跑成真 HTTP server 并允许改源 host）才能取得期望输出。故该桶条数不得读作兼容性缺口，其转绿/转红也不得记作修复或回归。
- 生效：task-193（`script/upstream-specs-buckets.rb` 的桶名与注释）
- 取代：无（仅更名；C-M7-8-005 正文里的桶名列表已同步为 `env:out-of-process-artifice`）

## C-M7-8-021 task-193 复采后 product 候选为 0：`spec/lock/lockfile_spec.rb:1682` 归 artifice 桶、`:2215` 由 task-149 修复

- 状态：已实现
- 参考行为（4.0.24）：`:1682`（`fills empty CHECKSUMS entries when not frozen, even if every gem is already installed`）要求把每个已安装 gem 的 CHECKSUMS digest 补齐；`:2215` 要求自愈后锁体含 `path_expander (1.1.1)` 行。两例在上游均应为绿，失败即产品差异。
- 我方行为：task-193 复采（`.upstream-specs/upstream-lockfile-v4.0.24-20261123T132826Z.md`）`product:candidates` 为 0：`:1682` 的失败错误面改为 `Could not reach host`，按规则表归 `env:out-of-process-artifice`，属装具跨进程限制、非产品缺口（见 C-M7-8-020）；`:2215` 由 task-149 的锁缺 spec 行自愈修复转绿。
- 判据：`bash script/upstream-specs`；`bash script/differential lock-missing-spec-row`；逐条定性见 `../compat-evidence/2026-11-23.md` 的 task-193 节。
- 边界：两条的「产品候选」定性撤销以 task-193 的 50 条逐条表为准；task-209 未重跑套件，`product:candidates` 计数未独立复核。`:1682` 的下游 CHECKSUMS digest 行为在离线 `file://` 形态下仍无 oracle（见 C-M7-8-017 边界）。
- 生效：task-193
- 取代：C-M7-8-017

## C-M7-8-022 fresh-evaluation `install` 会重新发现 Bundler 4.x cache 并写入自摘要

- 状态：已实现
- 参考行为（4.0.24）：`vendor/reference/v4.0.24/lockfile_generator.rb:105-155` 的 `bundler_checksum` 在非 frozen、非 `.dev` 且未设 `SKIP_BUNDLER_CHECKSUM` 时，若 Bundler cache 文件存在便登记 `bundler (<version>) sha256=<digest>`；cache 缺失时才按 locked/bundled-with 变化回退或删除。
- 我方行为：`src/celerite/resolution.cr:374-389` 的 fresh-evaluation 私有构造不再强制 `@bundler_cache_path = nil`，改为 `query_bundler_cache_path`；checksum refresh 的 `reuse=false` 路径因此仍能取得桥查询的 Bundler cache path，并由 `src/celerite/resolution.cr:3444-3463` 写入 Bundler 4.0.24 自摘要。`from_plan` 的显式 `bundler_cache_path` 构造保持不变。
- 判据：`crystal tool format --check src spec`；`crystal build --no-codegen src/cli.cr`；`crystal build src/cli.cr -o bin/celerite.exe`；`crystal spec spec/m7_checksums_trigger_spec.cr spec/m8_eval_cache_store_spec.cr spec/m8_eval_single_entry_spec.cr --no-color`（22 examples, 0 failures）；`ruby script/compat-claims-index --check`；`git diff --check`。双 profile 定向差分 `install-after-lock-keeps-transitive`、`install-force-ruby-platform`、`install-keeps-lock-with-bundler-edge`、`install-noop-summary` 由首辅另行执行。
- 边界：两条真实 CLI 回归分别覆盖 file:// 索引+预装 preset+空 Bundler CHECKSUMS 行，以及 lock→install 保留传递依赖；修前负例均只缺 Bundler 自摘要。format、no-codegen、binary build 与 targeted spec 已通过；双 profile 定向差分本阁臣未运行。本修复只针对 Bundler 4.x，不改变 Bundler 2.7.2 的 CHECKSUMS 删除逻辑，不硬编码 cache path 或 digest，不勾选路线图。
- 生效：task-315
- 取代：无

## C-M7-8-023 锁平台生成按 `Gem::Platform` 兼容性避免重复追加 local

- 状态：已实现
- 参考行为（4.0.24）：`vendor/reference/v4.0.24/definition.rb:844-847` 的 `current_platform_locked?` 用 `Bundler.local_platform === bundle_platform` 判断已有锁平台是否覆盖本机；`:850-857` 的 `add_current_platform` 在已有兼容且最具体的锁平台时不再追加 local，只有无兼容平台才写入 `Bundler.local_platform`。
- 我方行为：`src/celerite/resolution.cr:395-403` 新增可注入 local 的 `Resolution.current_platform_locked?`，按 exact local、generic `ruby`、`local.match?(locked_platform)` 逐项判断；`:3279-3288` 的锁重写/生成入口接受显式 local 以便跨主机回归；`:3371` 将原来的字符串 `includes?` 改为该语义判断，从而已有 `x86_64-linux-gnu` 时不再额外写入 `x86_64-linux`。force ruby 仍在原分支只加 `ruby`，added/removed/normalize 顺序未改。
- 判据：`crystal tool format --check src spec`；`crystal build --no-codegen src/cli.cr`；`crystal build src/cli.cr -o bin/celerite.exe`；`crystal spec spec/m7_current_platform_locked_spec.cr --no-color`（13 examples, 0 failures, 0 errors, 0 pending）；`ruby script/compat-claims-index --check`；`git diff --check`。
- 边界：task-319 按首辅裁定占用 023，022 保留给 task-315；新增 spec 覆盖 GNU Linux、无兼容、Linux ruby-only、Windows ruby-only/universal-mingw、第三平台、force ruby、add/remove/normalize。首辅完整 PATH 独立复验 format/build/13/0/claims/diff 均通过；Rails run46245595577 证实 8 样本 lock SHA 均等于参考，但 hot/noop stdout 仍有额外 Resolving/Fetching 分歧，未宣称 L166 完成。
- 生效：task-319
- 取代：无

## C-M7-8-024 Bundler 4.0.24 `outdated` 的 Release Date 读取 latest gem 包，2.7.2 不增加该列

- 状态：已实现
- 参考行为（4.0.24）：`C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-4.0.24/lib/bundler/cli/outdated.rb:338-358` 的表头包含 `Release Date`，日期直接取 `active_spec.date` 并转 UTC、按 `%Y-%m-%d` 输出；日期等于 `Gem::DEFAULT_SOURCE_DATE_EPOCH` 对应的 UTC 日（本机 RubyGems 为 1980-01-02）时返回空串。`C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-2.7.2/lib/bundler/cli/outdated.rb:176-223` 仍为五列，parseable 文本也没有 `released` 字段。
- 我方行为：`src/celerite/cli/commands_surface.cr:3536-3539,3586-3589,3624-3634` 仅在非 2.x profile 追加该列；下载 latest gem 时不再传 current checksum，改用 `nil` checksum，日期取 latest 包的 gemspec date；按 `Time.unix(315_619_200).to_s("%Y-%m-%d")` 过滤默认 epoch 的 UTC 日，其余日期保持日字符串。
- 判据：`crystal tool format --check src spec`；`shards build`；`crystal build --no-codegen src/cli.cr`；`crystal build src/cli.cr -o bin/celerite.exe`；`crystal spec spec/m7_outdated_release_date_spec.cr --no-color`（3 examples, 0 failures, 0 errors, 0 pending；首辅独立复验 16.65s）；`ruby script/compat-claims-index --check`；`git diff --check`。
- 边界：新 spec 覆盖 current/latest checksum 不同、DEFAULT_SOURCE_DATE_EPOCH 空日期与 2.7.2 五列输出；未运行全量 spec、Rails、全量 differential 或 CI。任务给定的 `.upstream-specs/v4.0.24` 快照在本工作树缺件，参考行号由本机已安装 Bundler 4.0.24/2.7.2 源码核对；未改 resolution/benchmark/roadmap/compat-report，未 push。
- 生效：task-322
- 取代：无

## C-M7-8-025 solve_batch 在同源候选缺失时回落旧 resolver，保留 no-matching-version 的 exit 7

- 状态：已实现
- 参考行为（4.0.24）：`vendor/reference/v4.0.24/resolver/resolver.rb:334-375` 在候选集合为空时构造 `Could not find gem ...` 并最终 `raise GemNotFound`；CLI 将该错误映射为 exit 7。候选存在但联合约束冲突仍属求解失败，不得一律降级成未找到。
- 我方行为：`src/celerite/resolution.cr:1344-1351,1412-1423` 在 `parsed_candidates` 后、RPC 前逐个检查 top-level requirement；只使用与 requirement `source_id` 相同的候选桶（无显式 source 时为 `default`），且候选版本必须满足完整 `Gem::Requirement`。任一直接依赖无满足候选时 `build_solve_batch_request` 返回 nil，由旧 resolver 生成真实 `GemNotFoundError`/exit 7；候选存在时仍发送 batch，保留 `requirements_conflict` 等语义失败。
- 判据：2026-11-29 在 `C:\Temp\celerite-t328` 补齐 MSYS2 PATH 后执行：`crystal tool format --check src spec` EXIT=0；`crystal build --no-codegen src/cli.cr` EXIT=0；`crystal build src/cli.cr -o .tmp-lead328/celerite.exe` EXIT=0；`crystal spec spec/m8_resolution_solve_batch_spec.cr --no-color` = **25 examples, 0 failures, 0 errors, 0 pending（1:24）**；`ruby test/solve_batch_harness_test.rb` = **35 checks, 0 failures**；`ruby script/compat-claims-index` 写入 302 claims，随后 `--check` = **302 claims, index up to date**；`git diff --check` EXIT=0。首轮目标 spec 暴露既有 mock 未响应 `bundler_cache_file`，已在该 focused spec 的 mock 中补真实初始化 op 后复跑全绿，未改产品凑绿。
- 边界：只预检 top-level 版本 requirement 与 source identity，不提前判定平台、Ruby 或联合冲突；不改 bridge/server/schema、progress、benchmark/roadmap/compat-report，不运行完整 spec、Rails、全量 differential 或 CI，不勾选 L161/L165/L166。
- 生效：task-323
- 取代：无

## C-M7-8-026 check 按平台兼容性判断、无变化 install 不触发 remote compatibility/stale probe

- 状态：已实现
- 参考行为（4.0.24）：`vendor/reference/v4.0.24/definition.rb:844-847` 用 `Bundler.local_platform === bundle_platform` 判断锁平台覆盖；`:190-203` 只在 checksum refresh、非 local 且 `install_needed?` 或空 checksums 时打开 remote domain；`:626-648` 的 `install_needed?` 由真实 resolve/missing specs 决定，不把未安装的外国平台锁行当作本机安装需求。
- 我方行为：`src/celerite/cli/commands.cr:4165-4181` 的 `platform_missing?` 改为 `ruby`、exact local 与 `Gem::Platform.new(entry).match?(Gem::Platform.local)` 兼容判断，GNU-specific 锁可满足 generic Linux，foreign musl 仍触发 Resolving，同时保留无 native variant 时 ruby 锁满足 check。`src/celerite/cli/commands_install.cr:640-679,1497-1527` 先选 requested dependency closure 的本地最佳 GEM variant，再仅对实际未装行启用 compatibility/autoheal；`--force`/`--redownload` 与 frozen 仍保留真实校验，纯 no-op locked reuse 跳过锁文件重写。`src/celerite/resolution.cr:1949-1958` 对无 compatibility、非 frozen、无 autoheal 的纯 locked reuse 在 materialize 后执行本地 `heal_missing_locked_spec_rows` 并早退，不再执行第二次静默 remote stale probe。
- 判据：2026-11-29 在 `C:\Temp\celerite-t332` 用完整 PATH（Node/MSYS2/Ruby40/Git/GNU Make）与树内 `.tmp-lead332` TMP/HOME/CACHE 实跑：`crystal tool format --check src spec` EXIT=0；`shards build` EXIT=0；`crystal build --no-codegen src/cli.cr` EXIT=0；`crystal build src/cli.cr -o bin/celerite.exe` EXIT=0（15,594,336 bytes）；`crystal spec spec/m8_check_platform_variants_spec.cr spec/m8_install_locked_noop_spec.cr spec/m7_install_ruby_compat_spec.cr spec/m7_lock_autoheal_spec.cr spec/m7_lock_spec_row_heal_spec.cr spec/m7_local_install_quiet_spec.cr --no-color` = **26 examples, 0 failures, 0 errors, 2 pending（22.28s）**。首轮两处失败已定位并修复：check 恢复 ruby fallback；no-op install 不再重排锁/补 Bundler 自摘要。
- 边界：仅完成获准定向门禁；未跑全量 spec、harness、differential、Rails 或 CI，未跑 base `1df0be5` binary 反假绿（首辅另证）。两个 generic Linux/GNU/musl check 用例在 Windows 主机 pending。未补 generic platform，未改 `build_solve_batch_request`、bridge、benchmark、workflow、client、roadmap 或 compat-report；未 push。
- 生效：task-325
- 取代：无

## C-M7-8-027 doctor 在 path/path.system 冲突时先打印两条通知，再于解析进度前以 exit 15 失败

- 状态：已实现
- 参考行为（4.0.24）：`vendor/reference/v4.0.24/settings.rb:312-319` 的 `Settings#validate!` 对配置副本逐项执行 validator，`path`/`path.system` 规则因此先打印两条 `Setting ... to nil` 通知；`C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-4.0.24/lib/bundler/cli/doctor/diagnose.rb:77-86` 随后进入 `check!`。`vendor/reference/v4.0.24/check.rb:14-20` 构造 definition 并调用 `definition.check!`，`vendor/reference/v4.0.24/definition.rb:172-182` 的 resolve 路径最终触发 `settings.rb:287-297` 的 `Path#validate!`，故冲突发生在 Fetching/Resolving 进度之前，stderr 为既存 path 冲突报告，exit 15。
- 我方行为：`src/celerite/cli/commands_surface.cr:1470-1474` 保留原有两条通知，在 `materialize_lockfile` 前调用 `InstallPaths.validate!(definition.config)`；`src/celerite/resolution.cr:63-70` 复用精确 `PathConflictError`，无冲突时直接返回，不改变 doctor/check/install 的正常路径。
- 判据：2026-11-29 在 `C:/Temp/celerite-t333` 执行：`crystal tool format --check src spec` EXIT=0；`crystal build --no-codegen src/cli.cr` EXIT=0；`crystal build src/cli.cr -o bin/celerite.exe` EXIT=0；新 binary 为 15,581,252 bytes、SHA-256 `7C4CCC6A16E58571B8F935E20AEB1B632F43042B001323D9008486B7F6569A6B`，设置 `CELERITE_TEST_BINARY=C:/temp/celerite-t333/bin/celerite.exe` 后 `crystal spec spec/m7_doctor_settings_spec.cr --no-color` = **6 examples, 0 failures, 0 errors, 0 pending（5.12s）**。修复前 `C:/temp/celerite-t330/bin/celerite.exe`（SHA-256 `B2363E0AEF8751F6A7F0421CBF10ED0B0F19DBD4544ABADC5B2EA685C39A9B77`）重跑同 spec = **6 examples, 1 failures, 0 errors, 0 pending（4.23s）**，唯一失败正是 stdout 多出 Fetching/Resolving 两行；无冲突 doctor/check 家族 = **21 examples, 0 failures, 0 errors, 0 pending（10.29s）**。首辅在 `C:/temp/celerite-t334` 独立复验新 binary 6/0、旧 binary 6/1，format/build/claims/diff 均通过。
- 边界：只收口 doctor 的 path/path.system 冲突早退顺序，不宣称 2.7.2 差分、全量 spec、Rails、CI 或完整 install 家族已验证。未改 resolution/benchmark/Rails/workflow/roadmap/compat-report；仅有两条既存 `File.executable?` deprecation（`src/celerite/cli/commands_install.cr:2121,2184`），与本修复无关。
- 生效：task-326
- 取代：无
