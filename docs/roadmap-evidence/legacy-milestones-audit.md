## 2026-11-24：M1–M5 遗留行审计（task-218）

审计对象：`docs/roadmap.md` 中 M1–M5 的全部未勾任务行。判定只以 `docs/compat-claims/` 的断言状态（已实现 / 已声明差异 / 未验证 / 未实现 / 已取代）为口径来源；M7 十一行全部勾选（2026-11-24）只作「M7 已收口」的前提，不自动把 M1–M5 的遗留行判为完成。本轮未跑 `script/differential`（本机另有全量差分占用端口 8765），也未跑 `crystal spec`；差分与套件结论一律按其采集日引用，不当作 HEAD 现状。

**口径更正：M1–M5 实际未勾 17 行**（L53、L65、L66、L67、L68、L81、L82、L92、L93、L94、L95、L96、L106、L107、L108、L109、L111），与派单所称「13 行」不符；本报告按逐条枚举的 17 行全审。

| 行号 | 里程碑 | 判定 | 一句话理由 |
| --- | --- | --- | --- |
| L53 | M1 | 可勾 [x] | 五类负向场景均有 spec 级判据，Ruby 不匹配另有差分级判据 |
| L65 | M2 | 条件勾选 [x]（2026-12-08 task-594） | 场景已补（`c2e2104` lock --pre 5 例、`83191b8` cooldown 5 例、`348c1e5` yank 4 例）；D4 锁内 yanked 分歧登记 `C-cross-016`，D5 残差见 `docs/roadmap.md:65`；不表示 M2 验收通过（`:70` 仍未完整通过） |
| L66 | M2 | 不可勾（缺 1 项） | 稳定求值指纹无任何断言，随 M8 第二行未开工（task-386 勾选，见文末） |
| L67 | M2 | 部分达成，建议改写后勾选 | 差分夹具齐备，残留的 Ruby/ABI 跨宿主矩阵属已声明差异 |
| L68 | M2 | 可勾 [x] | Rails 规模锁逐字节比对 + 安装树差异全归因、未解释差异 0 |
| L81 | M3 | 不可勾（缺 2 项） | 信号边界与独立 runtime setup 均为已声明差异 |
| L82 | M3 | 不可勾（缺 1 项） | 磁盘错误已补齐，中断清理仍无 oracle |
| L92 | M4 | 不可勾（缺 1 项，本机不可验证） | submodule 两侧无可执行证据；tag/glob/离线回落已达成 |
| L93 | M4 | 不可勾（缺 1 项） | 完整本地变更失效指纹归 M8（task-386 曾勾、task-387 已回退，见文末） |
| L94 | M4 | 本机不可验证 | Linux gnu/musl 与多 Ruby ABI 需其它宿主 |
| L95 | M4 | 部分达成，建议改写后勾选 | build args 与失败清理已达成，跨 ABI 隔离本机不可验证 |
| L96 | M4 | 本机不可验证 | CI 矩阵已配置但无运行记录入库；受支持 Ruby 仅 4.0 一档 |
| L106 | M5 | 不可勾（缺 1 项） | `doctor` 完整诊断面未实现（C-M7-3-031） |
| L107 | M5 | 部分达成（2026-12-08 task-602 补证据） | legacy 回退与 `--full-index` 已实现（`C-M7-4-032`）；DSL 任意 Ruby 语义与 mirror/proxy/SSL/鉴权面仍缺，整行未勾 |
| L108 | M5 | 可勾 [x] | 插件面断言已实现，五行有意差异已登记 |
| L109 | M5 | 不可勾（缺 3 项） | 公开 Ruby API、`bundler/inline`、插件可见对象均走参考 runtime |
| L111 | M5 | 部分达成，建议改写后勾选 | 64/45 口径成立，但「全部失败」已失真（19 passed） |

### L53 M1 负向测试（未知格式 / 无效版本 / 缺失 gem / Ruby 不匹配 / 权限错误）

- **判定**：可勾 [x]。括号内「权限错误与 Ruby 不匹配尚无完整证据」已过期，两项现均有判据（权限错误为 spec 级，见下）。
- **依据**：未知格式与无效版本——`spec/lockfile/parser_spec.cr` 的 `preserves unknown sections verbatim`、`marks lockfiles without known sections invalid`、`fails on malformed spec versions with position info`、`rejects merge conflicts`；缺失 gem——`C-M7-2-003`（已实现，`Could not find <full_name> in locally installed gems`，exit 7）；Ruby 不匹配——`C-M7-1-001`（已实现，exit 18，判据 `bash script/differential ruby-requirement-mismatch` 与 `spec/m7_ruby_runtime_enforcement_spec.cr`）；权限错误——`C-M7-5-024`（已实现，锁文件写出被拒 → `PermissionError` exit 23，`spec/m7_filesystem_errors_spec.cr`）、`C-M7-5-025`（已实现，文件系统错误分档映射，`spec/m7_filesystem_error_mapping_spec.cr`）。
- **建议陈述**：「对未知格式、无效版本、缺失 gem、Ruby 不匹配与权限错误做负向测试。（权限错误为 spec 级判据，只读锁文件形态无差分级夹具。）」
- **未验证**：只读锁文件形态在差分装具里不可表达（`C-M7-5-035` 边界），故权限错误无端到端差分取证；ENOSPC/EROFS 同样造不出。

### L65 M2 Ruby/RubyGems 约束、预发布、yank、source 优先级、cooldown

- **判定**：条件勾选 [x]（task-594，2026-12-08，依据 hanlin-t593 的 A-with-conditions）。2026-11-24 原判「缺 4 项证据」；其中 yank、预发布的解析/锁场景、cooldown 源级三项已由三提交补场景。残留 D4/D5 披露于 `docs/roadmap.md:65`，**不表示 M2 验收通过**（`:70` 仍「未完整通过」）。
- **依据**：`c2e2104`（task-588）`lock --pre` gating 5 例、`83191b8`（task-589）`source-level cooldown` 5 例、`348c1e5`（task-591）yank 解析/锁场景 4 例；原文与三情形对照见 `M7-cooldown-prerelease-yank.md`。约束面仍引 `C-M7-1-002`/`C-M7-1-003`/`C-M7-1-005`；cooldown 边界改由 `C-cross-004`（已声明差异，按候选源生效 + `primary_remote file:` 残差）承接；锁内 yanked 安装分歧由 `C-cross-016`（已声明差异，参考 4.0.24 exit 7 / celerite exit 0）承接。
- **建议陈述**：已按 t593 草案改写为单行并勾选，保留 D1–D7 括注与「L65 勾选≠M2 验收通过（`:70` 仍未完整通过）」。
- **未验证 / 残差**：D4 锁内 yanked + `install` 无 unlock 的参考 exit 7 vs celerite exit 0；D5 `primary_remote` 为 `file:` 时 cooldown 全局短路、2.7.2/POSIX/CLI 端到端优先级/真实索引/CDN/参考 jsonl 未入库；D6 `--pre --conservative`/`--patch --pre` 未证；D7 engine/ABI 矩阵未关（`C-M7-1-015`/`C-M7-1-016`）。

### L66 M2 Gemfile bridge 求值、gemspec 求值与稳定指纹

- **判定**：不可勾（缺 1 项：稳定求值指纹）。
- **依据**：bridge 求值与 gemspec 求值已有覆盖——`C-cross-008`（已声明差异，Ruby 运行时经参考 `bundler/setup`，判据 `bash script/differential ruby-api`）、`C-M7-5-007`/`C-M7-5-008`（已实现，path 源默认三档 glob、按 gemspec 自身 name 匹配）；指纹无任何断言，`docs/compat-claims/` 检索「指纹」零命中，且 M8 的求值指纹行仍未勾选。
- **建议陈述**：「实现 Gemfile bridge 求值与 gemspec 求值；稳定指纹归 M8。」
- **未验证**：Gemfile 内容 SHA-256 之外的指纹缺口按 roadmap 原文与 M8 行判定，未读实现代码复核现状。

### L67 M2 `lock`、`install` 解析阶段、`update --conservative`、平台管理

- **判定**：部分达成，建议改写陈述后勾选。括号内「Ruby/平台约束完整验收在 M7」的欠账在 M7 已结为「已声明差异」，可写死进陈述而不再挂 M7。
- **依据**：夹具齐备——`fixtures/differential/` 的 `lock-file-pin`、`lock-file-unlock`、`lock-file-update`、`update-conservative`、`update-prefer-patch`、`multi-platform-lock`、`platform`、`platform-variant-fail`；断言——`C-M7-1-011`（已实现，platform 命令）、`C-M7-1-017`（已实现，`--ruby` 更新锁内 RUBY VERSION）、`C-M7-9-002`（已实现，锁按本地平台变体物化，判据含 `platform-variant-fail` 与 `multi-platform-lock`）；残留为 `C-M7-1-015`/`C-M7-1-016`、`C-M7-5-030`/`C-M7-5-031`/`C-M7-5-036`（已声明差异，多 ABI 本机不可验证）。
- **建议陈述**：「实现 `lock`、`install` 的解析阶段、`update --conservative` 与平台管理；Ruby/ABI 跨宿主矩阵记为已声明差异（多 ABI 本机不可验证）。」
- **未验证**：本轮未复跑这些夹具，PASS 结论取自 `docs/compat-report.md` 的 `## Current metrics` 及其采集日，不绑定 HEAD `3fd7a8d`。

### L68 M2 真实项目锁文件的解与 diff 回归

- **判定**：可勾 [x]。
- **依据**：`docs/roadmap-evidence/M7-9-rails-regression.md` 的「task-175 之后 rails 规模 install 的锁逐字节比对（task-179）」（`Gemfile.lock` 10663 字节 / 64 specs，SHA-256 已记录）；`C-M7-9-005`（已实现，rails 规模 install 不再把锁收缩成 1 条 spec）、`C-M7-9-009`（已声明差异，安装树集合级一致、27 处内容差异全部归因、未解释差异 0）；归一化规则逐条登记于 `C-M7-7-001`（已实现，N1–N10）。
- **建议陈述**：（不改；可在括号补「差异按 N1–N10 归一化规则登记，不静默忽略」）
- **未验证**：rails 规模夹具不入库，`C-M7-9-003`（已取代）边界明写「端到端无入库判据」，故该回归是一次性证据，不能在 HEAD 重跑为门禁。

### L81 M3 `exec`、runtime setup、`ruby -rbundler/setup` 适配

- **判定**：不可勾（缺 2 项：① 信号覆盖 ② 独立 runtime setup）。
- **依据**：`Kernel.load` 与 `disable_exec_load` 见 `C-cross-002`（已声明差异，判据 `bash script/differential exec-loader exec-loader-disabled exec-thor-version`）；runtime 见 `C-cross-008`（已声明差异，`ruby-api`，边界明写「不声称 Crystal 自带 Ruby API」）；信号见 `C-cross-001`（已声明差异，`bundle exec` 子进程在 Windows 共享控制台，INT/TERM 不随父进程）；`C-M7-5-035` 的 task-213 更新记 Crystal 在 Windows 上 `Signal::INT.trap` 抛 `NotImplementedError`。
- **建议陈述**：「实现 `exec`、runtime setup 与 `ruby -rbundler/setup` 适配；嵌套调用、退出码、`Kernel.load` 与 `disable_exec_load` 有差分；信号与轻量 runtime 记为已声明差异（Windows 无法捕获 INT，独立 runtime 归 M9）。」
- **未验证**：参考侧真实长 install 的 Ctrl-C 行为未取证（`docs/compat-evidence/2026-11-23.md` 的「M7-5 的磁盘错误 oracle 与 Windows 中断行为（task-213）」记连续投递未生效）。

### L82 M3 中断、磁盘错误、校验失败、无网络、重复安装、多进程竞争

- **判定**：不可勾（缺 1 项：中断与安装失败原子清理）。
- **依据**：磁盘错误已由 task-214 补齐为差分级——夹具 `install-lockfile-path-is-directory`（exit 32）与 `install-bundle-path-is-file`（exit 13）双 profile PASS、旧二进制负对照 FAIL，见 `C-M7-5-035` 的 task-214 更新与 `docs/compat-evidence/2026-11-23.md` 的「磁盘错误两形态的错误映射与退出码对齐（task-214）」；校验失败 / 重复安装 / 无网络见 `C-M7-5-019`/`C-M7-5-020`/`C-M7-5-021`（已实现）；锁互斥与并发串行化见 `C-cross-003`（已实现）；安装失败清理见 `C-M7-5-027`/`C-M7-5-028`（已实现，`spec/m7_install_failure_spec.cr`，只删 `specifications/<full>.gemspec`、cache 不留 `.gem`）。
- **建议陈述**：「验证磁盘错误、校验失败、无网络、重复安装与多进程竞争；中断清理记为已声明差异（Windows 无 INT 捕获）。」
- **未验证**：ENOSPC / EROFS / 只读锁文件形态无 oracle；中断侧参考行为只有源码锚点，无逐字输出。

### L92 M4 Git 源 branch/ref/tag/revision/submodule、缓存、锁 revision

- **判定**：不可勾（缺 1 项：submodule 端到端证据），该项本机双侧不可验证。
- **依据**：`C-M7-5-002`/`C-M7-5-003`（已实现；GIT 锁段顺序；`git-tag` 与 `git-glob` 双 profile PASS，task-211 更新见 `docs/compat-evidence/2026-11-23.md` 的「M7-5 收口与剩余声明的定性（task-211）」）；源身份含 uri/ref/branch/glob/submodules 见 `C-M7-5-005`（已实现）；离线回落见 `docs/compat-evidence/2026-11-23.md` 的「GIT 源失败时回落到缓存数据（task-155）」；submodule 见 `C-M7-5-004`（已声明差异，参考侧 git ≥2.38 拒 `fatal: transport 'file' not allowed`，双侧跳过）。
- **建议陈述**：「实现 Git 的 branch/ref/tag/revision/glob、缓存与锁 revision；submodule 记为已声明差异（本机双侧不可验证）。」
- **未验证**：submodule 需真实网络 URL 或装具级 `protocol.file.allow=always`，本机均未取得。

### L93 M4 path、gemspec、monorepo 与本地变更失效策略

- **判定**：不可勾（缺 1 项：完整本地变更失效指纹）。
- **依据**：`C-M7-5-007`（已实现，path 源默认三档 glob）、`C-M7-5-008`（已实现，按 gemspec 自身 name 匹配）、`C-M7-5-009`（已实现，glob 变化按可见 name/version 集决定是否重解）、`C-M7-5-033`（已实现，显式深层 glob）；多 gemspec 与 monorepo 见 `docs/compat-evidence/2026-11-23.md` 的「多 gemspec path 源的 cache/package 与显式深层 glob（task-187）」；失效指纹无任何断言，M8 的指纹行未勾。
- **建议陈述**：「实现 path、gemspec 与 monorepo 的解析/安装，并按 gemspec 的 name/version 集判定重解；完整失效指纹归 M8。」
- **未验证**：未读 `src/` 复核是否另有基于 mtime 或内容哈希的失效实现。

### L94 M4 平台专有 gem、多 ABI、锁平台规范化、离线 cache

- **判定**：本机不可验证（缺 2 项需其它宿主：Linux gnu/musl 的真实 ABI 行为、多 Ruby ABI；离线 cache 已达成）。
- **依据**：`C-M7-5-030`（已声明差异，gnu/musl 只到平台字符串归一）、`C-M7-5-031`（已声明差异，多 ABI 只在宿主 `x64-mingw-ucrt` 取证）、`C-M7-5-036`（已声明差异，本机仅 `ruby 4.0.6 [x64-mingw-ucrt]` 一套，`BUNDLER_REF_VERSION=2.7.2` 不改变 ABI）；锁平台规范化见 `C-M7-9-002`（已实现）与夹具 `multi-platform-lock`、`multi-platform-install`；离线见 `C-M7-5-019`/`C-M7-5-020`/`C-M7-5-021`（已实现）。
- **建议陈述**：「完成平台专有 gem 与锁平台规范化、离线 cache；Linux gnu/musl 与多 Ruby ABI 记为已声明差异（本机不可验证）。」
- **未验证**：真实离线缓存矩阵（真实 https 离线、`--local` + git 源、`--local` + `--frozen`、`BUNDLE_LOCAL` 设置项）见 `C-M7-5-019` 边界，未取证。

### L95 M4 经 bridge 执行原生扩展构建

- **判定**：部分达成，建议改写陈述后勾选（跨 Ruby ABI 隔离一项本机不可验证）。
- **依据**：`build.<gem>` 经桥传参见 `C-M7-4-027`（已实现，`spec/m7_build_args_spec.cr`）；失败清理见 `C-M7-5-027`/`C-M7-5-028`（已实现，`spec/m7_install_failure_spec.cr`）；racc 与 target-rbconfig 取证见 `docs/compat-evidence/2026-11-23.md` 的「M7-5 收口与剩余声明的定性（task-211）」；跨 ABI 隔离见 `C-M7-5-031`（已声明差异）。
- **建议陈述**：「经 bridge 执行原生扩展构建，复现 build args 与失败清理；跨 Ruby ABI 隔离记为已声明差异（本机无第二 ABI）。」
- **未验证**：`extensions/<platform>/<abi>/` 子目录形态未单独夹具断言（`C-M7-1-015` 边界）。

### L96 M4 macOS/Linux/受支持 Ruby 矩阵与 Windows 单列计划

- **判定**：本机不可验证（缺 3 项：CI 各组合的实跑证据、受支持 Ruby 多版本矩阵、Windows 单列实现计划）。
- **依据**：`.github/workflows/ci.yml` 已配置四宿主 job（`ubuntu-latest`、`macos-latest`、`macos-15-intel`、`windows-latest`）但 `ruby-version` 只有 `"4.0"` 单档；仓库内 `docs/compat-matrix/generated/` 只有本机生成的差分与上游报告（`differential-4.0.24-2026-11-11.md`、`upstream-lockfile-v4.0.24.md`、`cli-2.7.2.md`、`cli-4.0.24.md`），无 CI 运行记录；`C-M7-5-036`（已声明差异）记本机只一套 Ruby。
- **建议陈述**：「建立 macOS/Linux/Windows CI 矩阵并以运行记录佐证；受支持 Ruby 多版本矩阵与 Windows 单列实现计划随后补齐。」
- **未验证**：CI 是否已在远端执行、结果如何，本机无记录可查（未验证）；四宿主 job 的实际覆盖深度未核。

### L106 M5 内置命令、flags、alias、help、错误格式、配置持久化

- **判定**：不可勾（缺 1 项：`doctor` 完整诊断面；另 2 项为未验证与已声明差异）。
- **依据**：`C-M7-3-031`（**未实现**，`doctor` 的 home 权限、路径组件与 Gem path 规则未做，判据 `bash script/differential doctor-no-lockfile`）；`C-M7-3-021`（未验证，IRB 可用时的交互式 console）；`C-M7-3-033`（已声明差异，无手册页命令只渲染 usage 加 class options）；`C-M7-3-006`/`C-M7-3-014`/`C-M7-3-016`/`C-M7-3-018`/`C-M7-3-020`（已声明差异）。
- **建议陈述**：「完成内置命令、flags、help 与错误格式；`doctor` 诊断面、console 交互与 option 表记为未实现/已声明差异。」
- **未验证**：`alias` 与「配置持久化」在 claims 未找到独立断言（检索仅命中 `C-M7-3-015` 的 `gem` 问卷持久化），可能由斜杠命令夹具间接覆盖，但我未找到判据。

### L107 M5 Gemfile 任意 Ruby DSL 语义与全部 source 行为

- **判定**：部分达成（2026-12-08 task-602）——legacy 全量索引回退与 `--full-index` 语义已实现并有差分/spec 判据；Gemfile 任意 Ruby DSL 语义与 mirror/proxy/SSL/鉴权面按原判仍缺，整行未勾。
- **依据**：`C-M7-4-032`（**已实现**，判据 `bash script/differential install-local-full-index`、`bash script/differential lock-full-index`、`spec/m7_legacy_fallback_spec.cr`（6 例）、`spec/legacy_index_spec.cr`（14 例）、`spec/legacy_index_source_spec.cr`（11 例），原文见 `M7-legacy-index-fallback.md`）；`C-M7-4-020`/`C-M7-4-021` 已由该断言取代（原「未实现」/「未验证」缺口记录保留，取代指针指向 032）；`C-M7-4-011`（**未实现**，紧凑索引 301/302/303/307/308 跟随不计数、无上限）仍成立；source 面见 `C-M7-4-001`（已实现）至 `C-M7-4-019`（已声明差异）区间，以及 `C-M7-6-019`、`C-M7-6-026`（均已实现）所在的插件 source 族。
- **建议陈述**：「完成 Gemfile 任意 Ruby DSL 语义与 source 的 mirror/proxy/SSL/鉴权行为；legacy 全量索引回退与 `--full-index` 记为未实现/未验证。」
- **未验证**：403 回退只有 loopback HTTP spec 证据（非差分，`file://` 无法复现 403）；真实 rubygems.org 403、2.7.2 profile、POSIX、HTTP 代理下的回退未实测；Gemfile DSL 的「任意 Ruby 语义」无单独断言，只由求值夹具与 `C-cross-008` 边界间接覆盖。

### L108 M5 插件安装、index、命令分发、hook、自定义 source、PATH fallback

- **判定**：可勾 [x]。
- **依据**：命令索引与分发 `C-M7-6-001`/`C-M7-6-002`/`C-M7-6-029`（已实现，含 PATH 上 `bundler-<name>` 兜底）；生命周期 hook `C-M7-6-009`…`C-M7-6-013`（已实现）；自定义 source `C-M7-6-019`…`C-M7-6-027`（已实现，含真实打包第三方插件 gem 的端到端 `C-M7-6-026`）；安装与 index `C-M7-6-028`/`C-M7-6-034`/`C-M7-6-036`/`C-M7-6-038`（已实现）；五行有意差异 `C-M7-6-014`、`C-M7-6-039`、`C-M7-6-040`、`C-M7-6-041`、`C-M7-6-042`（已声明差异）。
- **建议陈述**：（不改）
- **未验证**：第三方插件生态只做抽样（`C-M7-6-039` 边界），不代表全生态。

### L109 M5 公开 Ruby API、`bundler/inline`、插件可见对象

- **判定**：不可勾（缺 3 项：公开 `Bundler` Ruby API 面、`bundler/inline` 适配、插件可见对象）。
- **依据**：`C-cross-008`（已声明差异，Ruby 运行时场景走参考 `bundler/setup`，判据 `bash script/differential ruby-api`，边界明写「不声称 Crystal 自带 Ruby API」）；`inline` 在 `docs/compat-claims/` 零命中；第三方插件 fixture 存在（`C-M7-6-026`/`C-M7-6-038`）但都在参考 runtime 之上。
- **建议陈述**：「在参考 Bundler runtime 上提供插件可见对象与第三方插件 fixture；公开 Ruby API 与 `bundler/inline` 归 M9。」
- **未验证**：是否存在独立 Ruby 适配层代码未读 `src/` 复核；本报告只断言无判据。

### L111 M5 运行适用的上游 Bundler suite

- **判定**：部分达成，建议改写陈述后勾选。当前口径仍是 **64 examples / 45 failures**（19 passed；桶 `env:out-of-process-artifice` 44 / `fixture:fetch-failed` 1 / `env:low-il-shm` 0 / `product:candidates` 0，2026-11-23 task-193 复采，2.7.2 profile 未复采），但原文「现存 64 例记录全部失败」已失真。
- **依据**：`docs/compat-report.md` 的 `## Current metrics` 与 `## Upstream spec suite coverage boundary`（三条基线并列，45 failures 为当前权威值）；覆盖边界仅 lockfile 家族见 `C-M7-8-004`（已声明差异，`script/upstream-specs` 固定 `v4.0.24` revision）；`C-M7-8-021`（已实现，task-193 复采后 product 候选为 0）；逐条定性见 `docs/roadmap-evidence/M7-8-upstream-specs.md` 的「50 条失败的逐条定性与分桶改名（task-193）」；复审与口径统一见 `docs/compat-evidence/2026-11-23.md` 的「M7-8 行闭合判据复审（task-205）」与「M7-8 口径统一与陈述改写（task-209）」。
- **建议陈述**：「运行适用的上游 Bundler lockfile 家族 suite（固定 v4.0.24 revision），逐项记录例外并复审确认；当前基线 64 examples / 45 failures（19 passed，env 桶 44+1，product 候选 0），不是绿色上游测试。」
- **未验证**：「由评审确认」未找到具名评审记录，只有 task-205 的闭合判据复审与 task-209 的口径统一；`C-M7-8-016`（未验证）记 2.7.2 profile 未复采；45 failures 未在 HEAD `3fd7a8d` 重跑。

### 审计自身的边界

- 未执行 `script/differential`（端口 8765 被本机另一全量差分占用）与 `crystal spec`，所有差分/套件 PASS 均按其采集日引用，**不绑定本次工作树的 HEAD `3fd7a8d`**。
- 判定以 claims 状态为准；claims 的「判据失效即降级为未验证」规则（`docs/compat-claims/README.md`）意味着凡判据文件在 HEAD 被改名或删除，上述「已实现」需重新取证 —— 本轮只核了判据文件存在性于我引用到的几个 spec（`parser_spec.cr`、`m7_filesystem_errors_spec.cr`、`m7_filesystem_error_mapping_spec.cr`、`m7_install_failure_spec.cr`、`m7_build_args_spec.cr`、`m7_installed_discovery_spec.cr`、`m7_resolver_ruby_constraints_spec.cr`），未全量核 259 条断言。
- 未读 `src/` 实现代码，故「无判据」不等同「未实现」；两者在逐行文字中已分开表述。

## 2026-11-24：M1–M5 遗留行的首辅裁定（task-220）

裁定范围：`docs/roadmap.md` 的 17 行（L53、L65、L66、L67、L68、L81、L82、L92、L93、L94、L95、L96、L106、L107、L108、L109、L111）。本笔只改陈述文字，复选框一律未动（改前/改后均为 `- [x]` 31、`- [ ]` 33），勾选由首辅另起一笔。陈述一律采用上文各条「建议陈述」；L108 的建议陈述为「不改」，该行原样保留。

### 勾选（陈述已按裁定收窄）

- **L53（M1）**：为何可勾——五类负向场景均有判据：未知格式与无效版本走 `spec/lockfile/parser_spec.cr`，缺失 gem 走 `C-M7-2-003`（exit 7），Ruby 不匹配走 `C-M7-1-001`（exit 18），权限错误走 `C-M7-5-024`/`C-M7-5-025`（spec 级）。被接受的已声明差异：无；只余 `C-M7-5-035` 的「只读锁文件形态无差分级夹具」边界，已写进陈述括号。
- **L67（M2）**：为何可勾——`lock-file-pin/unlock/update`、`update-conservative`、`update-prefer-patch`、`multi-platform-lock`、`platform`、`platform-variant-fail` 夹具齐备，`C-M7-1-011`、`C-M7-1-017`、`C-M7-9-002` 已实现。被接受的已声明差异：`C-M7-1-015`、`C-M7-1-016`、`C-M7-5-030`、`C-M7-5-031`、`C-M7-5-036`（多 ABI 本机不可验证）。
- **L68（M2）**：为何可勾——`C-M7-9-005` 已实现（rails 规模 install 不再把锁收缩成 1 条 spec）、`C-M7-9-009` 已声明差异（安装树集合级一致、27 处内容差异全部归因、未解释差异 0），锁逐字节比对为 10663 字节 / 64 specs 且 SHA-256 已记录。被接受的已声明差异：`C-M7-9-009`；归一化口径记于 `C-M7-7-001`（N1–N10），已按建议陈述的可选项补入括号。
- **L95（M4）**：为何可勾——`C-M7-4-027`（build args 经桥传递）、`C-M7-5-027`/`C-M7-5-028`（失败清理）已实现，racc 与 target-rbconfig 有取证。被接受的已声明差异：`C-M7-5-031`（跨 Ruby ABI 隔离，本机无第二 ABI）。
- **L108（M5）**：为何可勾——命令索引与分发 `C-M7-6-001`/`C-M7-6-002`/`C-M7-6-029`（含 PATH 上 `bundler-<name>` 兜底）、生命周期 hook `C-M7-6-009`…`C-M7-6-013`、自定义 source `C-M7-6-019`…`C-M7-6-027`（含 `C-M7-6-026` 真实打包第三方插件 gem 的端到端）、安装与 index `C-M7-6-028`/`C-M7-6-034`/`C-M7-6-036`/`C-M7-6-038` 均已实现。被接受的已声明差异：`C-M7-6-014`、`C-M7-6-039`、`C-M7-6-040`、`C-M7-6-041`、`C-M7-6-042`（五行有意差异；`C-M7-6-039` 边界明写第三方插件生态只做抽样）。陈述无需改写。
- **L111（M5）**：为何可勾——`C-M7-8-004`（覆盖边界固定 `v4.0.24` revision）已声明差异、`C-M7-8-021`（task-193 复采后 product 候选 0）已实现，64 examples / 45 failures 的基线有 `docs/compat-report.md` 的 `## Current metrics` 与 `## Upstream spec suite coverage boundary` 及 `docs/roadmap-evidence/M7-8-upstream-specs.md` 逐条定性支撑。被接受的已声明差异：`C-M7-8-004`（仅 lockfile 家族）。括注已改为「64 examples / 45 failures（19 passed，env 桶 44+1，product 候选 0）」，删去「全部失败」这一已失真的表述。

### 暂不勾选

- **L65（M2）**（历史判定；2026-12-08 task-594 已按 A-with-conditions 条件勾选，见本文件 `:10` 与 `:34-39`，D4/D5 残差记于 `docs/roadmap.md:65`）：原缺项 4——yank（claims / compat-report / roadmap-evidence 全目录零命中）、预发布的解析与锁场景（只有版本排序 unit）、source 优先级的独立判据、engine/ABI/Gemfile 目标 Ruby 的完整矩阵。承接：engine/ABI 由 `C-M7-1-015`/`C-M7-1-016`（已声明差异）承接；yank、预发布解析与 source 优先级三项现由 `C-cross-016`、`M7-cooldown-prerelease-yank.md` 与 `C-cross-004` 承接，不再无判据。
- **L66（M2）**：缺项——稳定求值指纹（claims 检索「指纹」零命中）。承接——M8 的求值指纹行（该行仍未勾选），陈述已写「稳定指纹归 M8」。
- **L81（M3）**：缺项 2——信号覆盖、独立 runtime setup。承接——信号随 `C-cross-001`（Windows 共享控制台，INT/TERM 不随父进程）与 `C-M7-5-035` 记已声明差异；独立轻量 runtime 归 M9；陈述已按此收窄。
- **L82（M3）**：缺项——中断与安装失败原子清理的中断侧 oracle。承接——中断清理记已声明差异（Windows 无 INT 捕获）；磁盘错误已由 task-214 补为差分级（`C-M7-5-035`，`install-lockfile-path-is-directory` exit 32 / `install-bundle-path-is-file` exit 13 双 profile PASS），ENOSPC / EROFS / 只读锁文件形态仍在 `C-M7-5-035` 边界内造不出。
- **L92（M4）**：缺项——submodule 端到端证据（本机双侧不可验证）。承接——`C-M7-5-004` 已声明差异（参考侧 git ≥2.38 拒 `fatal: transport 'file' not allowed`），需真实网络 URL 或装具级 `protocol.file.allow=always`。
- **L93（M4）**：缺项——完整本地变更失效指纹。承接——M8 的指纹行，陈述已写「完整失效指纹归 M8」。
- **L106（M5）**：缺项——`doctor` 完整诊断面。承接——`C-M7-3-031` **未实现**（home 权限、路径组件与 Gem path 规则），另有 `C-M7-3-021`（未验证，IRB 可用时的交互式 console）与 `C-M7-3-033` 等已声明差异；本行不勾。
- **L107（M5）**（历史判定；2026-12-08 task-602 已把 legacy 回退与 `--full-index` 补为 `C-M7-4-032`「已实现」并附差分/spec 判据，见本文件 `:22` 与 `:118-123`；整行仍未勾）：原缺项 2——legacy 全量索引回退、`--full-index` 语义。承接——`C-M7-4-020`/`C-M7-4-021` 的缺口记录已由 `C-M7-4-032` 取代；同族缺口 `C-M7-4-011`（紧凑索引重定向不计数、无上限）仍未实现；DSL 语义与 mirror/proxy/SSL/鉴权面不在本笔范围。
- **L109（M5）**：缺项 3——公开 `Bundler` Ruby API 面、`bundler/inline` 适配、插件可见对象。承接——公开 Ruby API 与 `bundler/inline` 归 M9；插件可见对象在参考 runtime 上做（`C-cross-008` 已声明差异，边界明写「不声称 Crystal 自带 Ruby API」）；陈述已按此收窄。

### 本机不可验证

- **L94（M4）**：收口需 Linux gnu/musl 宿主（真实 ABI 行为）与多 Ruby ABI 宿主（`C-M7-5-030`/`C-M7-5-031`/`C-M7-5-036` 均为已声明差异；本机仅 `ruby 4.0.6 [x64-mingw-ucrt]` 一套，`BUNDLER_REF_VERSION=2.7.2` 不改变 ABI）。离线 cache 与锁平台规范化已达成（`C-M7-5-019`/`C-M7-5-020`/`C-M7-5-021`、`C-M7-9-002`），故陈述改为「完成…；Linux gnu/musl 与多 Ruby ABI 记为已声明差异（本机不可验证）」，仍不勾选。
- **L96（M4）**：收口需 CI 各组合的**运行记录入库**：`.github/workflows/ci.yml` 已配四宿主 job（`ubuntu-latest`、`macos-latest`、`macos-15-intel`、`windows-latest`）但 `ruby-version` 只有 `"4.0"` 一档，`docs/compat-matrix/generated/` 只有本机生成的差分与上游报告；受支持 Ruby 多版本矩阵与 Windows 单列实现计划亦无记录可查。

### 共同边界

- 上述判定只以 `docs/compat-claims/` 的断言状态与各证据节为口径，**不绑定当前 HEAD `ff7c76c`**；差分与套件 PASS 一律按其采集日引用，不在本笔重跑。
- 勾选只表示「陈述收窄后已被证据满足」，不表示原括号里的全部愿望都实现了；被收窄掉的项在上文「暂不勾选」与「本机不可验证」两节逐条留痕。
- 本笔不改 `docs/compat-claims/`、`docs/compat-report.md`、`docs/compat-evidence/`；未跑 `script/differential`（端口 8765 被本机另一全量差分占用）与 `crystal spec`（本单纯文档）。行内一律 LF、无 BOM。

## 2026-12-03：L66/L93 历史遗留项勾选（task-386）

- 裁定依据：`docs/roadmap.md:5` 的 `[x]` 定义（「只表示已有实现或场景证据，不表示整个里程碑达到完整产品验收」）；`docs/roadmap.md:162` 的求值指纹行已 `[x]`（提交 `a048885`）。
- 审计原文：本文件 `:11`「L66 … 稳定求值指纹无任何断言，随 M8 第二行未开工」与 `:43-44`「缺 1 项：稳定求值指纹」；`:17`「L93 … 完整本地变更失效指纹归 M8」与 `:85-86`。两行唯一缺口均指向 M8 求值指纹行，而该行现已勾选。
- 验收证据：`docs/compat-claims/README.md:378`（`C-M8-1-014` 已实现，标注「M8 L162 收口」）；`docs/compat-claims/M8-batch-bridge.md:142`（节标题）与 `:149`（判据 `spec/m8_eval_fingerprint_config_abi_spec.cr` 6 例）；`docs/compat-evidence/2026-11-23.md:3613`（「求值指纹纳入配置与 ABI（M8 L162 收口，task-246）」）；`docs/roadmap-evidence/M8-closure-audit.md:320-332`（task-249/task-251 后的 L162 勾选裁定与独立复跑）。
- 勾选范围：只改 `docs/roadmap.md:66`、`:93` 行首 `- [ ]` → `- [x]`，行内文字未动；`:161` 仍 `- [ ]`，`:165`/`:166` 仍 `- [x]`，`:168` 未改。
- 声明：本次仅勾历史遗留项，不影响任何里程碑验收结论；M0–M6 的历史实施记录与 M8 整体验收（`docs/roadmap.md:168`）均不因本次勾选而改变。

## 2026-12-03：task-387 L93 回退（L66 维持勾选）

- 回退事实：`docs/roadmap.md:93` 的 `- [x]` 系提交 `1e66e46`（task-386）所勾，本笔回退为 `- [ ]`；行内文字一个字符未改。`docs/roadmap.md:66`（L66）维持 `- [x]`。
- 回退理由（大理寺卿核验 task-386 判 L93 不成立）：
  1. `assets/bridge/server.rb:507-510` 的 `bridge_fingerprint_gemspecs` 只取 `builder.gemspecs.filter_map(&:loaded_from)`，即只覆盖 Gemfile `gemspec` DSL 指令加载的 `.gemspec` 路径集；`:903-905` 的 `op_gemspec_paths` 同限定（`builder.gemspecs.map(&:loaded_from)`）。
  2. path-source/monorepo 场景的本地 gemspec **内容级**变更不在该指纹内：`C-M7-5-009` 的「按 name/version 集判定重解」不等于文件内容指纹，gemspec 内容变化而 name/version 不变时无失效判据。
  3. `docs/roadmap-evidence/M8-fingerprint-implementation-plan.md:180` 把 B1（gemspec 候选集重展开）列为必需项，`:359-364` 的 §9.1 记实现未做 `Dir.glob` 重展开，`C-M8-1-009` 边界将候选集写成残余风险。
- L66 维持 `[x]` 的依据：bridge 求值与 gemspec 求值本体已实现（`C-cross-008`、`C-M7-5-007`、`C-M7-5-008`）；其剩余项「稳定求值指纹」由 `docs/roadmap.md:162` 的 `[x]` 覆盖（`C-M8-1-014`，M8 L162 收口）。
- `L93 仍需补「path-source/monorepo 本地 gemspec 内容级失效指纹」后方可勾选。`
- 声明：本笔只回退 L93，不改变任何里程碑验收结论；L66 勾选与 M8 整体验收（`docs/roadmap.md:168`）均不受影响。

## L109 复核（task-558）

- 裁定来源：hanlin-t554 只读裁定 A-with-conditions（可勾，必须附披露）。本笔只按该裁定勾选 `docs/roadmap.md:109` 并写入披露括注，不改其它行。
- 逐子句结论：
  1. 「在参考 Bundler runtime 上提供插件可见对象」：成立（窄面）。hook 块在真实 Bundler 运行时里执行，`assets/bridge/server.rb:1673-1761` 的 `op_exec_plugin_hook` 负责 `require "bundler"` / `require "bundler/plugin"` 并按事件调用注册块；探针只覆盖 11 行/10 对象。
  2. 「第三方插件 fixture」：成立。`fixtures/differential/plugin-visible-api/` 提供 path 源 gem 与 hook 插件（离线、无网络），由 `spec/m9_plugin_visible_api_spec.cr` 在两侧 staged 副本中驱动。
  3. 「公开 Ruby API 与 `bundler/inline` 归 M9」：范围切分，不阻塞本行；`bundler/inline` 已由 C-cross-015 单列（`docs/compat-claims/cross-cutting.md`），对应 L180 已勾。
- 披露 D1–D4（已写入 `docs/roadmap.md:109` 括注）：
  - D1 探测面窄：11 行/10 对象（VERSION/definition/root/settings/ui/Source 常量/Plugin::API::Source 常量/api.cache_dir/api.tmp/`respond_to?(:definition)`）。
  - D2 两侧共用同一份 Bundler 4.0.24 参考库（`CELERITE_REFERENCE_BUNDLER_LIB`）：证明桥接暴露了真实 Bundler 上下文，不等同于两套独立实现的逐字节行为差分。
  - D3 `PluginHookSpec` 双触发归 C-M7-6-041；Windows Fiddle、其余 SharedHelpers 未覆盖。
  - D4 「公开 Ruby API 与 `bundler/inline` 归 M9」为范围切分，C-cross-015/L180 已单列。
- 实跑证据（既有记录，本笔未重跑）：
  - 绿：`crystal spec spec/m9_plugin_visible_api_spec.cr` → `2 examples, 0 failures, 0 errors`（`docs/roadmap-evidence/M9-plugin-visible-api.md:206-214`）；hanlin-t554 独立复跑同结果。
  - 反例红：夹具版本改为 `Bundler::VERSION + "-x"` 后同 spec → `2 examples, 1 failures`，失败于 `spec/m9_plugin_visible_api_spec.cr:264` 的版本正则拒绝 `bundler_version=4.0.24-x`（同文件 `:216-234`）。
- 声明：本笔按 `docs/roadmap.md:5` 的 `[x]` 口径（只表示已有实现或场景证据）勾选，**不视为 M7 验收达成**；`docs/roadmap.md:113` 的 M7 验收仍为「未达到」。
