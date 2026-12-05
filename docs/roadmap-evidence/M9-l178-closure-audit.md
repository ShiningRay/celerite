# M9 L178 闭合审计（task-414）

L178 已按字面口径勾选；L179–L181 未完成；`docs/roadmap.md:183` 未达成；M9 未完成。

## 1. 基线与裁定依据

- 审计基线：`HEAD == origin/main == 4a50837a3bbe68744f7aa02ecc13b320bacde23e`；`git fetch origin` 后 `git status --porcelain --untracked-files=no` 为空（tracked 树干净）。
- 本任务改动仅 `docs/roadmap.md:178`：`- [ ]` → `- [x]`，行内文字零改动。`git diff -U0 -- docs/roadmap.md` 只有 `@@ -178 +178 @@` 一行，唯一字节变化为行首 `' '` → `'x'`。
- 裁定依据：口径同前后先例（`docs/roadmap.md:5`「`[x]` 只表示已有实现或场景证据」；task-384 勾 L165、task-394 勾 L161、task-404 勾 L176）。终裁：`4a50837` 上七子句在字面口径内全部落地，无新发现的产品缺陷，剩余全落在已披露边界内。
- 锚点核对：S1–S7 与 D1–D16 的行号均在 `4a50837` 上逐条实测，未发现漂移；下文直接引用终端裁定给出的行号。

## 2. S1–S7 子句判定

| 子句 | 判定 | 锚点（`4a50837`） |
| --- | --- | --- |
| S1 流式 gzip/tar | 已实现：`.gem` 容器与内层 `data.tar.gz` 均按条目流式读取，普通文件 data 以有界只读包装器逐块 `IO.copy` 落盘，不再整条目入内存。 | `src/celerite/tar.cr:105`/`:339`；`src/celerite/installer.cr:844`/`:847`/`:869`/`:877` |
| S2 逐文件路径检查 | 已实现：`payload_destination` 逐组件拒绝 `.`/`..`/绝对路径/盘符/空组件，并按大小写敏感前缀复核最终路径必须落在安装根内。 | `src/celerite/installer.cr:788-815` |
| S3 逐文件权限检查 | 已实现：POSIX 上按 tar mode 计算权限（`payload_permissions`），写入后 `chmod`；Windows 分支不伪装 POSIX 权限位，仅沿用创建语义。 | `src/celerite/installer.cr:769-777`/`:872-879`/`:864-870` |
| S4 逐文件与总量大小检查 | 已实现：单条目上限 1 GiB、总量上限 4 GiB，均可经环境变量调整；超限 fail-closed，目录条目不计入总量。 | `src/celerite/installer.cr:856-860`/`:884-889`/`:823-829`、`:26-27` |
| S5 临时目录 + 原子 rename | 已实现：解包先落 `@install_root` 下的 `.celerite-install-<pid>-<rand>` 临时目录，再按 part 逐个 rename 到最终位置；目录 mkdir 已纳入失败守卫。 | `src/celerite/installer.cr:376`、`:471-525` |
| S6 失败清理 | 已实现：解包/发布异常删除临时树、回滚已 rename 的 part、按快照恢复 plugins、回滚已发布 bin stub；worker 首个失败取消余项、丢弃全部已产出 staged 结果并在 `ensure` 清理剩余 staging。 | `src/celerite/installer.cr:427-433`/`:528-545`/`:547`/`:627-637`/`:652-686`/`:709-717`、`StagedInstall#discard :353`；`src/celerite/cli/commands_install.cr:854-857`/`:890-892` |
| S7 有界 Fiber worker | 已实现：`InstallWorker` bound 默认 1，`jobs>1` 时以 bound 个 Fiber + 每项结果槽并发下载/校验/解包，首个失败取消余项；发布与扩展构建仍在调用 Fiber 上按提交顺序串行，构建参数含 `build.<gem>`，主 installer 传递 target-rbconfig（非主 remote 见 D12）。 | `src/celerite/install_worker.cr:34-51`/`:53-94`/`:96-110`；`src/celerite/cli/commands_install.cr:776-785`/`:825`/`:860-881`；扩展有序 `src/celerite/installer.cr:477-493` |

## 3. D1–D16 强制披露

1. **D1 jobs 上界只经 `BUNDLE_JOBS`/config；`--jobs` 仅数值校验。** worker 并发度只取 `config["jobs"]`（来自 `BUNDLE_*`/本地/全局配置，缺省 1，`<1` 归 1），`--jobs`/`-j` 只在 `numeric_switch_error` 做数值校验并列入取值开关表，不直接改写 worker 上界（`src/celerite/cli/commands_install.cr:776-785`；`src/celerite/cli/commands.cr:830-848`、`:1037`）。
2. **D2 bridge 单 mutex 串行全部 RPC。** 客户端所有请求共用同一 `@mutex`（`src/celerite/bridge/client.cr:878`），`request` 内以 `@mutex.synchronize` 包住整次 RPC（`:1390`），N>1 时 Ruby 侧仍逐条排队。
3. **D3 发布与扩展构建串行。** job 池只并行下载/校验/解包；发布阶段 `(pure + ext).each` 在调用 Fiber 上按提交顺序单线程执行（`src/celerite/cli/commands_install.cr:866-881`），`publish_install` 内部顺序固定（`src/celerite/installer.cr:441-549`）。
4. **D4 扩展与 plugins 非 rename 原子发布。** 扩展直接构建进安装树的 `extensions/...`（`src/celerite/installer.cr:486-488`），plugins 直接写入安装根（`:505-507`）；只靠生成前快照与 `cleanup_plugins` 按字节恢复（`:652-686`），不享有 gem dir / spec / cache 的 rename 语义。
5. **D5 `.bat` 与无后缀 stub 共用判据。** `.bat` 自身无 marker，其删除判据完全复用无后缀 stub 的 `BinStubOwnership` 三态（`src/celerite/installer.cr:307-317`）；只有 `Owned` 才同删 stub 与 `.bat`（`:276-279`），`Missing`/`Foreign` 一律保留 `.bat`。
6. **D6 仅 Windows + RubyGems 4.0.16 实测。** marker/权限/清理行为只在 Windows + RubyGems 4.0.16 上实测：RubyGems 4.0.24 渲染与旧式 launcher 未核对（`docs/roadmap-evidence/M9-l178-install-failure-cleanup.md:177`/`:195`），task-411/412 声明亦记未跑 POSIX/CI（`docs/compat-evidence/2026-12-03.md:1345`/`:1396`）。
7. **D7 POSIX 未实跑。** `spec/m9_payload_permissions_spec.cr:79` 在 Windows 上以 `pending!` 跳过 POSIX 权限位断言，task-413 节仍记未跑原生 POSIX/CI 与全量 `crystal spec`（`docs/roadmap-evidence/M9-l178-install-failure-cleanup.md:206`）。
8. **D8 N>4 未压测、无真实网络并发。** job 池的等价性只实测到 `BUNDLE_JOBS=4`，N>4 未压测；`N=2/8`、真实网络并发、纯 Ruby + 原生 gem 混合均未跑（`docs/roadmap-evidence/M9-l178-install-failure-cleanup.md:168`）。
9. **D9 1 GiB 真实 payload 未跑。** 大小上限只用合成条目与超限夹具验证，未构造 1 GiB 真实 payload（`docs/roadmap-evidence/M9-l178-install-failure-cleanup.md:159`）。
10. **D10 CI 为 `disabled_manually`。** GitHub Actions 处于手动禁用状态，未在 CI 上执行任何门禁；`.github/workflows/ci.yml:3-6` 仍声明 `push`（main）与 `pull_request`，与禁用状态不一致。
11. **D11 `docs/roadmap.md:183` 未整体达成。** 验收句「常规 `.gem` 安装只需要一次元数据读取」仍不成立；同一 `.gem` 的多趟读取披露见 `docs/roadmap-evidence/M9-l176-closure-audit.md` 的 D4，本条归 L177/L183（`docs/roadmap.md:183`）。
> 已被 task-467（A）推翻/取代：`docs/roadmap.md:183` 仍未达成，但同一 `.gem` 的 Ruby 侧重复读点已由 task-422/425/427/430 消除；`remove_installed` 非安装主路径。
12. **D12 非主 remote 的 Installer 无 target_rbconfig。** `--target-rbconfig` 只写入主 installer（`src/celerite/cli/commands_install.cr:509-528`），`installers_by_remote` 为其他 remote 新建的实例未设置该字段（`:813-821`），故非主 remote 的原生扩展构建拿不到 target rbconfig。
13. **D13 重定向状态与安装计划非 Fiber 局部。** `Downloader` 的 `@redirect_count`（`src/celerite/downloader.cr:236`）、`@remote`（`:246`/`:354`）与 `Installer` 的 `@last_install_plan`（`src/celerite/installer.cr:51`/`:373`）都是实例状态而非 Fiber 局部；并发重定向时后设值可能覆盖先设值、把请求导向错误主机，checksum 仍会校验。
14. **D14 孤立 `.bat` 保守保留。** stub 缺失时无法判定 `.bat` 归属，一律不删（`src/celerite/installer.cr:276-279`；case6 `spec/m9_remove_installed_ownership_spec.cr:347`），由下一次安装重写。
15. **D15 旧式 `Gem.bin_path` launcher 判 Foreign。** 不含 `activate_and_load_bin_path('<gem>'` / `activate_bin_path('<gem>'` marker 的旧式 launcher 被判 `Foreign` 而保留（`src/celerite/installer.cr:307-317`），未在 RubyGems 4.0.24 渲染上核对。
16. **D16 L177 未勾、L179–L181 未完成、M9 未完成。** 本勾选只覆盖 L178 字面口径；L177 仍未勾选，L179–L181 仍未完成，M9 未完成（`docs/roadmap.md:177-181`）。
> 已被 task-467（A）推翻/取代：L177 已由 task-468 勾选；L179–L181 未完成、M9 未完成的表述仍成立。

task-418 关闭了 spec/cache ghost 与扩展目录丢失两条：generic publish 失败后不再恢复 spec/cache（避免「有 specs 无 gems」），扩展目录纳入失败重装快照并在 gem dir 仍在时恢复；实测与门禁见 `docs/compat-evidence/2026-12-03.md` 的 `## task-418` 小节。

## 4. 门禁与证据来源

本审计为只读；门禁数字引自 `docs/compat-evidence/2026-12-03.md` 的 task-413 小节（`git grep -n '^## task-413'` 定位行号，勿照抄 1398）。实测该标题在 `4a50837` 上位于 `docs/compat-evidence/2026-12-03.md:1398`。

- `crystal tool format --check src spec`：`FORMAT_EXIT=0`。
- `shards build`：`BUILD_EXIT=0`，仅既有 `File.executable?` 弃用警告（`src/celerite/cli/commands_install.cr:2205`/`:2268`）。
- `crystal spec spec/m9_install_worker_spec.cr`（连跑两次）：`11 examples, 0 failures, 0 errors, 0 pending`。
- `crystal spec spec/downloader_spec.cr`：`10 examples, 0 failures, 0 errors, 0 pending`。
- 12 文件回归：`108 examples, 0 failures, 0 errors, 1 pending`；pending 为 `spec/m9_payload_permissions_spec.cr:79` 的 Windows 专属 POSIX 权限跳过。
- `ruby script/compat-claims-index --check`：`compat-claims: 304 claims, index up to date`（`CLAIMS_EXIT=0`）。
- `git diff --check`：无输出，EXIT 0。

上述数字绑定 `4a50837` 的代码树；task-414 只改 docs，未改 `src/**`、`spec/**`、`script/**`、`.github/**`、`assets/**`、`docs/compat-claims/*`，故未重跑 Crystal 测试。

## 5. 取代指针范围

- `docs/compat-evidence/2026-12-03.md`：task-397 至 task-413 的 17 个 `## task-*` 标题行（含 task-398；任务书列名 16 个但要求 17 个，按实测 17 个处理）。
- `docs/roadmap-evidence/M9-l178-install-failure-cleanup.md`：全部 19 个 `## 0.`–`## 18.` 标题行。
- `docs/roadmap-evidence/M9-l176-streaming-tar.md`：`## 1. 结论` 下含 tar 流式结论的段落首行（`:5`）。
- `docs/roadmap-evidence/M9-l176-closure-audit.md`：结论句所在行（`:38`）。
- 未动 `docs/roadmap-evidence/M8-fast-path-plan.md`、`docs/roadmap-evidence/M8-plan-cache-plan.md`：两文件实测零 `L178` 命中，与本条无关。

## 6. 结论句

L178 已按字面口径勾选；L179–L181 未完成；`docs/roadmap.md:183` 未达成；M9 未完成。
