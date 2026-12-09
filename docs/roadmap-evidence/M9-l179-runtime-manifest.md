# M9 L179 S1：版本化 runtime manifest（task-416；task-417 累积化）

结论：Crystal 侧已能生成、严格读取并校验 `<install_root>/.celerite-runtime-manifest.json`。task-417 起 `gems[]` 是**累积**的——每次发布按 `full_name` upsert、按 `full_name` 稳定排序；同一安装根的写入用 sidecar 文件锁串行；既有文件**结构性**损坏或与当前环境不符时丢弃并从空集合重建，并向 stderr 写一行 `manifest_rebuilt: <reason>`；单条**已解析成功**的 gem 条目其产物或产物元数据缺失/不符（`gem_dir`/`spec_path` 缺失、`extension_dir`/`build_complete` 不一致、校验和不符）只裁剪该条，并向 stderr 写一行 `manifest_pruned: <full_name>: <reason>`（task-419）；单条 `gems[]` 缺键、类型错、未知键或非对象在严格 `from_json` 阶段即失败，归整档重建；`StaticGemspec` 回退（`plan == nil`）的安装也写一条 `metadata_source: "fallback"` 的最小记录。Ruby 适配层、fixture 差分与运行时消费者仍属 S2，未做；`docs/roadmap.md:179` 未勾选，`docs/roadmap.md:183`「常规 .gem 安装只需要一次元数据读取」未达成。

## 1. 范围与基线

- task-416（`af4112f`）基线 `e9d19e1`：新增本文件与 `src/celerite/runtime_manifest.cr`，安装成功后写一条 manifest。
- task-417 基线：`HEAD == origin/main == af4112f`（`git fetch origin` 后 `git status --porcelain --untracked-files=no` 为空，tracked 树干净）。
- task-417 改动文件：`src/celerite/runtime_manifest.cr`、`src/celerite/installer.cr`、`spec/m9_runtime_manifest_spec.cr`（追加 5 例，既有 25 例断言未改）、`spec/m9_install_worker_spec.cr`（首辅授权：修 parity 的 manifest 时钟抖动，见 §4.9）、本文件、`docs/compat-evidence/2026-12-03.md`（追加 `## task-417`）。
- 未改：`docs/roadmap.md`、`docs/compat-claims/*`、其它 `src/**`/`spec/**`、`script/**`、CI、`assets/**`、发布顺序、bridge op 表、`InstallPlan::SCHEMA_VERSION`。

## 2. 格式与字段

- 路径：`RuntimeManifest.path_for(install_root)` = `<install_root>/.celerite-runtime-manifest.json`（`src/celerite/runtime_manifest.cr:273`）。
- 锁路径：`<install_root>/.celerite-runtime-manifest.lock`（`LOCK_FILENAME`，`src/celerite/runtime_manifest.cr:42`）。它是持久 sidecar，写完不删除，也不与 manifest 共用 inode（manifest 用 tmp+rename 换 inode，锁在稳定 inode 上）。
- `FORMAT = "celerite-runtime-manifest/1"`、`SCHEMA_VERSION = 1`（`:39-40`）。二者只版本化本文件，**独立于** `InstallPlan::SCHEMA_VERSION = 3`：install plan 描述一次元数据解析，manifest 描述一个安装根；不得把两个版本号互相推导。
- 顶层字段：

| 字段 | 类型 | 语义 |
| --- | --- | --- |
| `format` | String | 固定 `celerite-runtime-manifest/1` |
| `schema_version` | Int | 固定 `1` |
| `generator` | String | 生产者，如 `celerite 0.1.0` |
| `ruby_abi` | String | 安装目标 ABI，如 `4.0.0` |
| `platform` | String | `Gem::Platform.local.to_s`，如 `x64-mingw-ucrt` |
| `install_root` | String | 绝对安装根；路径字段相对它 |
| `lockfile_digest` | String? | 产生该安装的 lockfile 摘要；S1 恒为 `null`（见 §6.2） |
| `generated_at` | String | UTC ISO-8601，`%Y-%m-%dT%H:%M:%SZ`；每次写入取当前时钟 |
| `gems` | Array | **累积**的已发布 gem 条目，按 `full_name` 升序（task-417） |

- `gems[]` 字段：`name`、`version`、`platform`、`full_name`、`checksum`（String?）、`original_platform`（String?）、`metadata_source`（String?，task-417 新增，见下）、`require_paths`、`extensions`、`executables`、`bindir`、`gem_dir`、`spec_path`、`extension_dir`（String?）、`build_complete`（Bool）、`dependencies`（`[{name, type, requirements}]`）。
- `metadata_source`：`"plan"` 表示条目来自完整 `InstallPlan`；`"fallback"` 表示 `StaticGemspec` 回退、字段不完整（见 §4.7）；旧文件无该键时解析为 `null`。task-417 之前的读者按严格未知键拒绝新文件（fail-closed，符合仓库策略），task-417 读者接受旧文件——迁移是单向的。
- 路径字段一律相对 `install_root`、分隔符统一 `/`；`validate`/`resolve_inside` 展开后必须仍在根内，绝对路径、空路径、`..` 越界、已存在路径的 symlink/junction realpath 逃逸均返回 `{false, "path escape: <field>"}`（`:660-678`）。
- `from_json` 严格：未知顶层键、未知 gem 键、未知 dependency 键、缺字段或类型不符均抛 `RuntimeManifest::ParseError`，不静默忽略（`:487-513`）。`load`/`validate_file` 把解析失败与 IO 失败转成 `{nil, reason}` / `{false, reason}`，调用方不接异常（`:517`/`:527`）。

## 3. 样例（单条 entry，真实安装产出）

下例由真实 `assets/bridge/server.rb` + `gem build` 出的 `samplegem-1.0.0.gem` 经 `Installer#install` 写入，`RuntimeManifest.validate` 返回 `{true, ""}`；`install_root` 已替换为示例路径，其余为原值。本地 `gem_file:` 安装未带 checksum，故 `checksum` 为 `null`。task-417 起同一次安装若再发布第二个 gem，`gems[]` 会追加该 gem 并整体按 `full_name` 重排，顶层字段只有 `generated_at` 改变；本次门禁的真实 3-gem 安装（§8）即该形态。

```json
{
  "format": "celerite-runtime-manifest/1",
  "schema_version": 1,
  "generator": "celerite 0.1.0",
  "ruby_abi": "4.0.0",
  "platform": "x64-mingw-ucrt",
  "install_root": "C:/example/celerite-install",
  "lockfile_digest": null,
  "generated_at": "2026-12-04T06:34:48Z",
  "gems": [
    {
      "name": "samplegem",
      "version": "1.0.0",
      "platform": "ruby",
      "full_name": "samplegem-1.0.0",
      "checksum": null,
      "original_platform": null,
      "metadata_source": "plan",
      "require_paths": ["lib"],
      "extensions": [],
      "executables": ["samplegem"],
      "bindir": "bin",
      "gem_dir": "gems/samplegem-1.0.0",
      "spec_path": "specifications/samplegem-1.0.0.gemspec",
      "extension_dir": null,
      "build_complete": true,
      "dependencies": []
    }
  ]
}
```

## 4. 写/读/校验/合并/锁

1. **写时机**：仍在 `Installer#publish_install` 成功路径的最后一步、`publish_bin_stubs` 之后（`src/celerite/installer.cr:562`，实现 `:618`）。此前 gem dir / extensions / plugins / spec / cache / bin stub 已发布，manifest 反映实际布局。
2. **累积（task-417）与逐条校验（task-419）**：`RuntimeManifest.publish(root, ruby_abi, platform, generator, incoming, lockfile_digest = nil, timeout = LOCK_TIMEOUT) : PublishResult`（`src/celerite/runtime_manifest.cr:317`）在锁内读旧文件，先由 `validate_entries`（`:577`）分流整档重建与逐条裁剪，再把保留条目与 `upsert_gems(previous, [incoming])`（`:282`）合并——同 `full_name` 覆盖、不同追加——按 `full_name` 升序排序后整体重写。同样输入（除 `generated_at`）产出同样字节序。
3. **原子写**：仍为 `<path>.tmp.<pid>` + `File.rename`，失败删除 tmp（`:455`）；锁不保护 manifest inode，只保护「读→校验→合并→写」临界区。
4. **锁**：`RuntimeManifest.with_file_lock(root, timeout = 10.seconds)`（`:376`）。粒度 = 每个 `install_root` 一把锁；路径 `<install_root>/.celerite-runtime-manifest.lock`；以 `"a"` 打开（**不**用 `"w"` 截断：另一个写者可能正持有该文件的锁，Windows 对「锁住的文件被截断」返回 `ERROR_LOCK_VIOLATION`）。首选 `File#flock_exclusive(blocking: false)`，失败按 `LOCK_RETRY = 10.milliseconds` 重试，超过 `LOCK_TIMEOUT = 10.seconds` 抛 `RuntimeManifest::LockTimeout`（`:400`），消息含锁路径与超时毫秒数。
5. **无 flock 平台退化**：`flock_supported?` 探测到 `NotImplementedError`（Crystal 的 WASI 实现）时改用 O_EXCL 风格目录锁 `<lock>.d`（`Dir.mkdir` 原子创建，`File::AlreadyExistsError` 即有写者，按同一 10ms/10s 边界重试），临界区结束 `Dir.delete`（`:429`）。**已知退化**：进程在持锁期间崩溃会留下 `.d` 目录，后续写者只能超时失败，没有陈旧锁回收；Windows 与 POSIX 走 flock 主路径，该分支未在真实 WASI 上实跑（§7）。
6. **合并资格（task-419 起分两层）**：整档层要求「可解析 + `format` + `schema_version` + `same_path?(install_root)` + `ruby_abi` + `platform` + `lockfile_digest` 无条件相等（`unless current.lockfile_digest == lockfile_digest`；调用方传 nil 而文件带非 null digest 也算不符，nil 不是通配）」，另加严格解析（`from_json` 对未知顶层/条目键、缺键、类型不符、条目非对象抛 `ParseError`）；任一不满足 → 丢弃旧文件内容，从空集合写本次条目，`PublishResult#rebuilt_reason` 非 nil。结构通过后进入条目层：对**已解析成功**的每条既有 `gems[]` 独立跑 `validate_gem`（`src/celerite/runtime_manifest.cr:634`）与可选 checksum 比对；触发条件收敛为「该条产物或产物元数据缺失/不符」——`gem_dir missing`、`spec_path missing`、路径逃逸、`extension_dir`/`build_complete` 不一致、`checksum mismatch`；这些条进 `PublishResult#pruned`，其余保留；缺键/类型错/未知键/非对象不参与条目层判定（解析阶段已整档失败）。**不再要求所有旧条目产物存在**；单条缺失只裁剪该条，不触发整档重建。两层互斥：有 `rebuilt_reason` 时不逐条裁剪，有裁剪时不打 `manifest_rebuilt`。
7. **重建/裁剪信号**：`publish` 返回 `PublishResult`；`Installer#write_runtime_manifest`（`src/celerite/installer.cr:618`）对 `pruned` 每条写一行 `manifest_pruned: <full_name>: <reason>`（`:642`），仅 `rebuilt_reason` 非 nil 时写一行 `manifest_rebuilt: <reason>`（`:645`），两者互斥。均写 `@manifest_log`（默认 `STDERR`；构造器第 6 个参数，`:67`，供测试注入 `IO::Memory`）。stdout 协议不变；仓库无 logger，故用 CLI 既有的 `stderr.puts` 风格。
8. **失败语义**：manifest 写入失败仍在 `publish_install` 的 rescue 内，按既有规则 `clean_partial` + `restore_published_artifacts` 回滚，安装报错；`write_atomic` 自身失败只留 `<path>.tmp.<pid>` 并在 rescue 删除。
9. **parity 时钟抖动（task-417，首辅要求）**：`spec/m9_install_worker_spec.cr` 的 N=1/N=4 整树摘要**排除** `.celerite-runtime-manifest.json`（`m9w_tree_digest`，`:161`），另用 `m9w_manifest` 单独取文件，比较时删掉 `generated_at` 后逐字节相等，并断言 `generated_at` 可解析为 UTC、`gems[].full_name` 为 `["alpha-1.0.0","beta-1.0.0","gamma-1.0.0"]`。选择「测试侧排除 + 单独比较」而非生产端时间戳覆盖开关，避免为测试引入生产语义。
10. **回退条目（task-417）**：`staged.plan == nil` 时不再跳过写入。`fallback_runtime_gem`（`src/celerite/installer.cr:690`）写 `name`/`version`/`platform`/`full_name`/`gem_dir`/`spec_path`/`checksum`/`metadata_source: "fallback"`，并从已安装 spec 经 `Bridge::Client#load_installed_spec` 尽力取 `require_paths`/`bindir`/`executables`；bridge 调用失败或字段缺失时 `require_paths = []`、`bindir = "bin"`、`executables = staged.executables`。回退路径没有 `extensions` 信息，条目 `extensions` 为 `[]`、`extension_dir` 为 `null`。
11. **读/校验**：S1 只提供 API，无运行时消费者。`RuntimeManifest.load(path)`（`:517`）/ `validate_file(...)`（`:527`）供 S2 适配层或测试调用；`validate(current, install_root, ruby_abi, platform, lockfile_digest, checksums = nil)` 返回 `{Bool, String}`（`:547`），保持「全有或全无」的严格门：结构失败或任一旧条目被裁即 `{false, reason}`。发布路径不用 `validate`，而用 `validate_entries`（`:577`），后者把下列规则分两层：规则 1–6（及 JSON 解析失败）触发整档重建，规则 7–11 只裁剪该条。
12. **失效规则**（`validate`/`validate_file` 中任一不满足即 `{false, reason}`，不抛；`publish` 的条目层见 §4.6）：
    1. `format` 不等于 `celerite-runtime-manifest/1`；
    2. `schema_version` 不等于 `1`；
    3. 传入的 `install_root` 与文件记录不一致（Windows 大小写不敏感）；
    4. `ruby_abi` 不一致；
    5. `platform` 不一致；
    6. `lockfile_digest` 与文件记录不相等（无条件比较；传入 nil 而文件带非 null digest 同样失败，nil 不是通配）；
    7. `gem_dir` 不存在或不是目录；
    8. `spec_path` 不存在或不是文件；
    9. `extensions` 非空时 `extension_dir` 缺失/不是目录，或其中缺 `gem.build_complete`，或 `build_complete` 为 false；
    10. 任一相对路径逃逸安装根；
    11. 传入 `checksums` 映射且该 gem 的 `full_name` 对应值与文件 `checksum` 不一致。
13. **重装（force）**：同 `full_name` 的新条目覆盖旧条目（checksum/build_complete 等随之更新），`gems[]` 长度不变；不保留历史版本。

## 5. S1 已做 / S2 未做

**S1 已做**

- 新 schema + 独立版本号 + 严格解析 + 原子写。
- **累积清单**：按 `full_name` upsert、稳定排序；同一安装根的写入用 sidecar flock 串行；结构性损坏/环境不符的文件从空集合重建并报 `manifest_rebuilt`；**已解析成功**条目的产物或产物元数据缺失/不符只裁剪该条并报 `manifest_pruned`（task-419），单条缺键/类型错/未知键仍由严格解析归整档。
- **回退条目**：`plan == nil` 也写最小记录，`metadata_source: "fallback"` 明示字段不完整。
- 安装成功后生成/更新 manifest；失败路径与 `--no-install` 不生成。
- `validate` 覆盖 §4.12 列出的全部失效规则，含路径逃逸、缺失产物、`gem.build_complete`、可选 checksum 比对。
- `spec/m9_runtime_manifest_spec.cr` 30 例：既有 25 例（round-trip、路径包含、无 tmp 残留、同环境 `{true, ""}`、scheme/未知键/缺产物/ABI/platform/digest/逃逸/checksum/损坏 JSON/缺文件等负例，以及成功安装、注入失败、`--no-install` 三条接线用例）+ task-417 追加 5 例（3 gem 累积与排序、force 重装覆盖、损坏重建与信号、回退条目、锁串行）。
- `spec/m9_install_worker_spec.cr` 的 N=1/N=4 parity 现在对 `generated_at` 之外的 manifest 做逐字节比较，并在真实 CLI 路径上断言 3 个 gem 的累积 `full_name` 列表。

**S2 未做（不得声称完成）**

- Ruby 适配层：按 manifest 激活 gem、设置 `$LOAD_PATH`、执行 `Kernel.require`；不加载完整 `bundler/setup`。
- `Bundler.setup`/`require`/`Definition` 所需语义的逐步实现。
- 与 Bundler/RubyGems 的 fixture 差分（输出、锁文件、退出码断言）。
- 运行时读取 manifest 的路径（当前无消费者）。
- `"fallback"` 条目的 Ruby 激活兜底：回退 gem 的 `require_paths` 可能为 `[]`、`extensions` 未知，S2 适配层必须对这类 gem 走 Ruby 激活兜底，不能只信 manifest。
- `lockfile_digest` / `original_platform` / 回退条目的 `dependencies` 填充。

## 6. 已知边界

1. **只有 publish 路径更新 manifest**：`pristine`/`remove_installed`/手工删 gem 不立即更新清单；此类操作后旧条目仍在，直到下一次发布。task-419 起，下一次发布前的条目层校验（§4.6）会逐条检查产物：产物已消失的条目被裁剪并从清单移除，stderr 记 `manifest_pruned: <full_name>: <gem_dir missing|...>`，其余条目保留，**不会**整档重建；被裁剪条目只有在该 `full_name` 再次发布时才重新出现。消费者在 S2 仍须容忍「清单条目存在但产物在两次发布之间被移除」的窗口，或先跑 `validate_file`（对缺失产物的文件它仍返回 `{false, "gem_dir missing: ..."}`）。
2. **`lockfile_digest` 恒为 `null`**：发布路径当前没有 lockfile digest（`Installer` 未传该参数；`src/celerite/cli/commands_install.cr:2241-2242` 的 manifest 分支同样以 `nil` 调 `validate_file`），CLI 签名链未改。`validate` 对 `lockfile_digest` 做**无条件相等比较**（`runtime_manifest.cr:627`，`unless current.lockfile_digest == lockfile_digest`）：调用方传 nil 而文件带非 null digest 时同样得到 `lockfile digest mismatch` 整档重建，nil 不是通配符；这是预期行为，不用假值填充。
3. **回退条目字段不完整**：`metadata_source: "fallback"` 的条目没有 `original_platform`/`dependencies`，`extensions` 恒为 `[]`（回退路径不构建扩展），`require_paths` 在 bridge 读取失败时为 `[]`；S2 必须对这些 gem 走 Ruby 激活兜底。
4. **`checksum` 可能为 null**：只有带 checksum 的下载/安装路径才有值；本地 `gem_file:` 安装为 null，校验方需允许 null（`checksums` 未提供时不比对）。
5. **写入失败在 bin stub 之后**：若最后一个 bin stub 已发布而 manifest 写失败，安装报错并回滚已发布产物、无 manifest/tmp，但这是既有发布顺序的残余窗口，S1 未新增更细粒度回滚。
6. **锁未做跨进程压测**：单测用两个 Fiber + `Channel` 验证「第二个写者在第一个释放前已尝试、释放后获得锁」，真实多进程竞争未压测；无 flock 平台的 `.d` 退化分支未在 WASI 实跑，且崩溃会留下不可自动回收的锁目录（§4.5）。
7. **重装覆盖旧条目**：同 `full_name` 只保留最新一次发布的信息，不保留历史快照；与 spec/cache 的 restore 语义不同。
8. **安装根移动即失效**：`install_root` 与相对路径均按原根校验；移动后需重写 manifest。
9. **symlink/junction 逃逸只在实现层校验**：`realpath` 逻辑已写（`:660-678`），但本机创建符号链接需管理员权限，spec 未实跑该分支（见 §7）。
10. **`metadata_source` 是向后不兼容的新键**：task-416 二进制按严格未知键拒绝 task-417 写出的文件；这是有意的 fail-closed，不提供双写/降级。
11. **整档重建会丢历史**：既有文件**结构性**损坏/环境不符时整份丢弃，只保留本次发布条目（条目级裁剪只丢坏条，不影响其余条目）；这是任务要求的语义，但意味着结构性损坏场景下多 gem 清单需靠后续发布逐条恢复。

## 7. 未验证

- Ruby 适配层、fixture 差分、运行时消费者：未实现（S2）。
- 真实 macOS/Linux 运行：未跑；所有实跑在本机 Windows + Ruby 4.0.6 / RubyGems 4.0.16 完成。
- 跨进程 manifest 锁竞争：未压测（只有同进程 Fiber 单测）。
- 无 flock 平台（WASI）的目录锁退化：未实跑。
- symlink/junction 逃逸：实现存在，spec 未覆盖（Windows 创建符号链接需管理员权限，本机失败）；POSIX 未跑。
- `remove_installed`/`pristine` 后清单陈旧：未做端到端断言（见 §6.1）。
- manifest 写入失败后的 bin stub 残留窗口：未做故障注入。
- CLI `--jobs` 开关是否写入 `config`：本任务未改（沿用 task-409 结论，并发上界来自 `BUNDLE_JOBS`/`.bundle/config`）。
- 全量 `crystal spec`：未跑；只跑本 task 指定 spec 与 6 个回归 spec。
- CI：未跑（仓库 CI 处于手动禁用状态）。
- `docs/roadmap.md:183` 的「一次元数据读取」：未达成，也未测量。

## 8. 门禁（raw）

```text
$ crystal tool format --check src spec
FORMAT_EXIT=0

$ shards build
I: Dependencies are satisfied
I: Building: celerite
In src\celerite\cli\commands_install.cr:2205:43
Warning: Deprecated File.executable?. Use `File::Info.executable?` instead
In src\celerite\cli\commands_install.cr:2268:20
Warning: Deprecated File.executable?. Use `File::Info.executable?` instead
A total of 2 warnings were found.
BUILD_EXIT=0

$ crystal spec spec/m9_runtime_manifest_spec.cr  # run 1
Finished in 4.02 seconds
30 examples, 0 failures, 0 errors, 0 pending
SPEC1_EXIT=0

$ crystal spec spec/m9_runtime_manifest_spec.cr  # run 2
Finished in 3.18 seconds
30 examples, 0 failures, 0 errors, 0 pending
SPEC2_EXIT=0

$ crystal spec spec/m9_install_failure_cleanup_spec.cr spec/m9_install_worker_spec.cr spec/static_gemspec_spec.cr spec/m9_metadata_yaml_bridge_spec.cr spec/m9_install_upgrade_failure_preserves_old_spec.cr spec/m9_remove_installed_ownership_spec.cr
Finished in 13.47 seconds
64 examples, 0 failures, 0 errors, 0 pending
REG_EXIT=0

$ crystal spec spec/m9_install_worker_spec.cr -e "installs the same tree"  # 3 consecutive runs
run 1: 1 examples, 0 failures, 0 errors, 0 pending  (1.55s)
run 2: 1 examples, 0 failures, 0 errors, 0 pending  (1.14s)
run 3: 1 examples, 0 failures, 0 errors, 0 pending  (1.10s)
PARITY1_EXIT=0 PARITY2_EXIT=0 PARITY3_EXIT=0

$ ruby script/compat-claims-index --check
compat-claims: 304 claims, index up to date
CLAIMS_EXIT=0

$ git diff --check
DIFFCHECK_EXIT=0
```

真实 3-gem 安装（`vendor/cache` 里 3 个 `gem build` 产出的真 gem，`--local`，`BUNDLE_JOBS=1`；`--jobs 1` 开关当前只做数值校验、不写入 config，bound 实际来自 `BUNDLE_JOBS`，见 §7）：

```text
$ BUNDLE_JOBS=1 bin/celerite.exe install --local --jobs 1
Resolving dependencies...
Installing alpha 1.0.0
Installing beta 1.0.0
Installing gamma 1.0.0
Updating files in vendor/cache
Bundle complete! 3 Gemfile dependencies, 3 gems now installed.
Bundled gems are installed into `...\.tmp-417\real3\bundle`
CLI_EXIT=0

manifest = <bundle>/ruby/4.0.0/.celerite-runtime-manifest.json
count=3
full_name=alpha-1.0.0 metadata_source=plan gem_dir=gems/alpha-1.0.0 spec_path=specifications/alpha-1.0.0.gemspec
full_name=beta-1.0.0  metadata_source=plan gem_dir=gems/beta-1.0.0  spec_path=specifications/beta-1.0.0.gemspec
full_name=gamma-1.0.0 metadata_source=plan gem_dir=gems/gamma-1.0.0 spec_path=specifications/gamma-1.0.0.gemspec
install_root=...\bundle\ruby\4.0.0
format=celerite-runtime-manifest/1
generated_at=2026-12-04T08:02:42Z
gem_dir_exists=true spec_path_exists=true   # 三条逐项检查
LOCK_EXISTS=True  TMP_FILES=0
```

`shards build` 的 2 条 `File.executable?` deprecation warning 位于 `src/celerite/cli/commands_install.cr:2205`/`:2268`，为既有告警，与本 task 无关。

## task-419 逐条裁剪取代整档重建

- 执行人：工部尚书 gongbu-t419（首辅分派 task-419）。基线 `HEAD=origin/main=594e291`（`git fetch origin` 后 tracked 树干净；未跟踪噪音仅历史 `.tmp-*`、`docs/roadmap-gantt.*`、`script/roadmap-gantt.rb`）。

### 问题

`RuntimeManifest.validate` 把「某个旧条目的 gem 产物缺失」判成整档无效，`publish` 于是走「丢弃重建」，连仍然有效的条目一起丢。复现（父提交 594e291，新 spec 红灯原文）：

```text
$ crystal spec spec/m9_runtime_manifest_spec.cr -e "task-419"
1) task-419 per-entry runtime manifest pruning prunes only the entry whose gem_dir is gone and keeps the rest
   Failure/Error: manifest.not_nil!.gems.map(&.full_name).should eq(
     Expected: ["alpha-1.0.0", "delta-1.0.0", "gamma-1.0.0"]
          got: ["delta-1.0.0"]
   # spec\m9_runtime_manifest_spec.cr:1140
4 examples, 1 failures, 0 errors, 0 pending
```

对应旧 stderr 为 `manifest_rebuilt: gem_dir missing: gems/beta-1.0.0`（task-416 轮实测原文），alpha/gamma 被一并丢弃。

### 改法

- `RuntimeManifest` 新增 `PrunedEntry`（`full_name` + `reason`）、`Validation`（`rebuild_reason : String?` / `gems` / `pruned`）、`PublishResult`（`rebuilt_reason : String?` / `pruned`）。
- 新增 `validate_entries(current, install_root, ruby_abi, platform, lockfile_digest, checksums = nil) : Validation`：先 `structural_reason` 判整档（`format`、`schema_version`、`install_root`、`ruby_abi`、`platform`、`lockfile_digest`），通过后对每条 `gems[]` 独立跑 `validate_gem` 与可选 checksum 比对；坏的进 `pruned`，其余进 `gems`。
- `publish` 改用 `validate_entries`，返回 `PublishResult`；`Installer#write_runtime_manifest` 逐条打 `manifest_pruned: <full_name>: <reason>`，只有 `rebuilt_reason` 非 nil 才打 `manifest_rebuilt: <reason>`，两者互斥。
- `validate(current, ...) : {Bool, String}` 保留原「全有或全无」语义（结构失败或首条被裁即 `{false, reason}`），因为它是「整份文件可原样使用」的严格门；`validate_file` 仍不抛。
- 语义不变：按 `full_name` upsert 累积、按 `full_name` 稳定排序、sidecar flock（`LOCK_RETRY=10ms` × `LOCK_TIMEOUT=10s`）、fallback 最小记录、`generated_at` UTC、临时文件 + rename 原子写。
- `spec/m9_runtime_manifest_spec.cr` 追加 `describe "task-419 per-entry runtime manifest pruning"` 4 例（逐条裁剪、截断 JSON、未知顶层键、`schema_version=2`），本 spec 由 30 例增至 34 例。

### 逐条 vs 整档的边界

整档重建（仍打 `manifest_rebuilt`）：JSON 解析失败 / 顶层非对象 / 缺键或类型错 / 未知键 / `format` 不匹配 / `schema_version` 不匹配 / `install_root`、`ruby_abi`、`platform` 不匹配 / `lockfile_digest` 与调用方不一致。

逐条裁剪（打 `manifest_pruned`）：`gem_dir` 或 `spec_path` 缺失、空、绝对路径、`..` 逃逸、符号链接逃逸；`extensions` 非空但 `extension_dir` 为 nil/缺失/逃逸，或 `gem.build_complete` 缺失；调用方给出 `checksums` 且该条 `checksum` 不符。

`lockfile_digest` 仍是**整档**触发条件（本轮明确保留）：digest 描述「产出一整棵树的那次安装」，单条无法据此判断，故不改逐条。裁剪后写出的文件仍通过 `validate_file`。

### 未覆盖项

- 未把 `lockfile_digest` 改成逐条；未做「`gems` 数组含 `null` 元素」「同 `full_name` 重复条目」专项裁剪（前者解析阶段整档重建，后者由 upsert 的 map 覆盖）。
- 未跑 POSIX/CI 与全量 `crystal spec`；只跑本 task 的 manifest spec 与 6 个回归 spec。
- 未验证 S2 Ruby 适配层读取裁剪后 manifest 的行为（S2 未落地）。
- manifest 锁仍只有同进程 Fiber 单测，未做跨进程压测（沿用 §6.6）。

## task-420 `CELERITE_RUNTIME=manifest` 最小切片 S1（opt-in 适配层）

- 执行人：工部尚书 gongbu-t420（首辅分派 task-420）。基线 `HEAD=origin/main=ef00d60`。
- 范围：唯一新增资产 `assets/runtime/setup.rb`；`src/celerite/cli/commands_install.cr` 的 `exec_in_bundle` 增加 opt-in 分支与 `runtime_adapter_path`；新增 `spec/m9_runtime_adapter_spec.cr`（4 例）与 `fixtures/differential/runtime-manifest-app/**`。未改 `docs/roadmap.md`、`src/celerite/runtime_manifest.cr`、`src/celerite/installer.cr`、`assets/bundler_templates/**`、`assets/bridge/**`。

### 契约

- `celerite exec` 仅在 `ENV["CELERITE_RUNTIME"]? == "manifest"` 时走新路径；否则原代码逐字节不变（`-r.../bundler/setup`、`RUBYLIB` unshift、`BUNDLER_SETUP`、`BUNDLE_BIN_PATH` 全部照旧）。
- opt-in 分支的选路条件（全部满足才生效，任一失败即退出码 1，不回退 bundler）：
  1. `ENV["CELERITE_RUNTIME"]? == "manifest"`（精确串）；
  2. 能从 `BUNDLE_PATH`/配置算出 install root，且 `RuntimeManifest.path_for(root)` 指向的文件存在；
  3. Crystal 侧 `RuntimeManifest.validate_file(manifest, root, ruby_abi, Gem::Platform.local.to_s, nil)` 返回 `{true, ""}`：覆盖 format/schema_version/install_root/ruby_abi/platform，以及每条的 gem_dir/spec_path/extension_dir 逃逸与存在性；`lockfile_digest` 传 nil（S1 写 manifest 时未写 digest）；
  4. 能解析出 definition（`--gemfile`/`BUNDLE_GEMFILE`/cwd Gemfile）；
  5. 适配层文件存在：`CELERITE_RUNTIME_ADAPTER` > 源内相对路径 `assets/runtime/setup.rb` > 可执行文件旁三级。
- 成功时：`RUBYOPT` 前置 `-r<adapter 绝对路径，正斜杠>`，丢弃用户 RUBYOPT 里既有的 `-rbundler/setup`/`*/bundler/setup`；不写 `BUNDLER_SETUP`、不 unshift `RUBYLIB`；注入 `CELERITE_RUNTIME_ROOT`、`CELERITE_RUNTIME_MANIFEST`；仍写 `BUNDLE_GEMFILE`/`BUNDLE_LOCKFILE`/`BUNDLER_VERSION` 与 PATH 的 bin_dir。
- 失败时 stderr 一行 `celerite runtime: rejected runtime manifest <path>: <reason>`，退出码 1；reason 原样来自 `RuntimeManifest.validate_file`（missing/corrupt/install_root mismatch/ruby ABI/platform 等）。

### 适配层字段映射（`assets/runtime/setup.rb`）

| manifest 字段 | 适配层行为 |
| --- | --- |
| `format` / `schema_version` | 必须为 `celerite-runtime-manifest/1` / `1`，否则诊断 + exit 1 |
| `install_root` | 与 `CELERITE_RUNTIME_ROOT` 规范化后比较，不一致 exit 1 |
| `gems[].gem_dir` / `spec_path` | 相对 install_root 解析；逃出 root 或缺失 exit 1 |
| `gems[].spec_path` | `Gem::Specification.load`；缺失/解析失败/空 spec exit 1 |
| `gems[].require_paths` | 相对 `gem_dir` 的每个目录 `unshift` 进 `$LOAD_PATH`；目录不存在 exit 1 |
| `gems[].extension_dir` | 非空时同样 `unshift` 并检查存在性 |
| `gems[].name` | `Gem.loaded_specs[name] ||= spec`（不覆盖已加载项） |
| 环境 `CELERITE_RUNTIME_REQUIRE` | 逗号分隔，逐个 `Kernel.require`；`LoadError` 转诊断 + exit 1 |
| 环境 `CELERITE_RUNTIME_DEBUG=1` | 把已激活路径打到 stderr；默认静默 |

### 与 Bundler 语义的覆盖/未覆盖对照

| Bundler 语义 | S1 状态 |
| --- | --- |
| 按 lockfile 激活一组 gem 的 spec | 覆盖（manifest 为 S1 安装产物的快照） |
| `$LOAD_PATH` 指向 gem 的 require_paths | 覆盖 |
| 原生扩展目录进入 `$LOAD_PATH` | 实现 `extension_dir` 分支，本轮未实测 |
| 显式 require 列表（`CELERITE_RUNTIME_REQUIRE`） | 覆盖（不做依赖图展开） |
| `Bundler.setup` / `Bundler.require` / `Bundler.definition` | 未覆盖（不加载 `bundler`） |
| `bundle exec` 的 binstub/PATH 语义 | 未覆盖（沿用 celerite 现有 PATH 处理） |
| 依赖图解析、group/without 过滤、platform 选择 | 未覆盖（manifest 是安装结果，不再解析） |
| 自动 require Gemfile 中的 gem | 未覆盖（只 require 显式列出的 feature） |
| path/git source | 未覆盖（S1 manifest 不含 path gem；本地索引 gem 已实测） |
| 多版本共存/冲突选择 | 未覆盖（manifest 按 full_name upsert，见 task-419） |

### L179 仍不可勾

- 本切片只实现「manifest 读 + 小型适配层 + opt-in 注入」。L179 要求「逐步实现 `Bundler.setup`/`require`/`definition` 所需语义」，本切片明确不提供这三个 API，也不提供 `Bundler` 常量；失败即退出，没有 bundler 语义回退。
- 默认路径逐字节未变（仍有 `-r.../bundler/setup`），未设置 `CELERITE_RUNTIME` 时新路径完全不可达，对既有用户没有行为切换。
- 因此 `docs/roadmap.md:179` 保持 `- [ ]`；同时未达 L180/L181/L183。勾选需先覆盖上表「未覆盖」项并有独立验收。

### 未覆盖项/未验证

- 未跑 POSIX/CI 与全量 `crystal spec`；仅本机 Windows + Ruby 4.0.6。
- 适配层只测纯 Ruby 本地索引 gem（`foo-0.1.0`）；未测原生扩展、多 gem 依赖链、executables/binstub、group 过滤。
- 未测 `CELERITE_RUNTIME_ADAPTER` 指向不存在文件、适配层自身崩溃、manifest `gems` 为空数组等边界（Crystal 侧 validate 允许空数组，适配层对空数组静默成功）。
- 未验证与真实 Bundler `bundle exec` 在 `$LOAD_PATH` 顺序、`Gem.loaded_specs` 全量内容上的等价性；只断言 fixture app 的 stdout/exit 与探针的关键事实。
- `assets/bundler_templates/**` 的 `Executable:14` 仍 `require "bundler/setup"`，本轮未动；S1 只覆盖 celerite 自己的 `exec` 注入路径。

## task-421 正文订正：对齐 task-419 逐条裁剪语义

- 执行人：工部尚书 gongbu-t421（首辅分派 task-421）。基线 `HEAD == origin/main == bb93b38815e102cef3add1448b01606973b0324c`（`git rev-parse HEAD` 与 `git rev-parse origin/main` 实测一致）。只改文档：本文件与 `docs/compat-evidence/2026-12-03.md`；未改 `docs/roadmap.md`（L179/L180/L181 仍 `- [ ]`）、`src/**`、`spec/**`、`assets/**`、`.github/**`、`docs/compat-claims/*`。未声称 L179 闭合或 M9 完成。
- 触发：task-419（`ef00d60`）只追加 `## task-419`（+44/−0），正文仍写 task-419 之前的「整档重建」语义；大理寺卿核验 task-419 时发现 §4.6/§6.1 与实测矛盾。本次按 HEAD `src/celerite/runtime_manifest.cr` 订正正文。
- 当前行为（HEAD 依据）：结构层（JSON 解析失败、顶层非对象、顶层/条目未知键或类型错、条目缺键或非对象、`format`/`schema_version`/`install_root`/`ruby_abi`/`platform`/`lockfile_digest` 不匹配）整档丢弃重建并打 `manifest_rebuilt: <reason>`（`runtime_manifest.cr:609-632`，解析失败见 `from_json`/`reject_unknown_keys`/`parse_gem` `:487-513`、`:704-756`）；条目层（**已解析条目**的 `gem_dir`/`spec_path` 缺失、路径逃逸、`extension_dir`/`build_complete` 不一致、校验和不符）只丢该条并打 `manifest_pruned: <full_name>: <reason>`（`runtime_manifest.cr:577-605`、`:634-655`；`installer.cr:642`）；两者互斥（`installer.cr:645` 仅在 rebuilt 非 nil 时输出）。

### 逐处订正（原句 → 新句 → 依据）

1. 结论段（task-419 前原句）：「既有文件损坏或与当前环境不符时丢弃并从空集合重建，同时向 stderr 写一行 `manifest_rebuilt: <reason>`」
   → 新句：「既有文件**结构性**损坏或与当前环境不符时丢弃并从空集合重建，并向 stderr 写一行 `manifest_rebuilt: <reason>`；单条**已解析成功**的 gem 条目其产物或产物元数据缺失/不符只裁剪该条，并向 stderr 写一行 `manifest_pruned: <full_name>: <reason>`（task-419）；单条 `gems[]` 缺键/类型错/未知键/非对象归整档重建」
   依据：`src/celerite/runtime_manifest.cr:577-605`（`validate_entries`）、`:634-655`（`validate_gem`）、`:704-756`（`parse_gem`/`fetch_key`/`reject_unknown_keys` 抛 `ParseError`）；`src/celerite/installer.cr:642-645`。
2. §4.1 引用的安装器行号（原句）：「`src/celerite/installer.cr:561`，实现 `:612`」→「`src/celerite/installer.cr:562`，实现 `:618`」。依据：HEAD `installer.cr:562`（调用）、`:618`（定义）。
3. §4.2（task-419 前原句）：「`RuntimeManifest.publish(root, ruby_abi, platform, generator, incoming)`（`src/celerite/runtime_manifest.cr:263`）在锁内读旧文件、`upsert_gems(previous, [incoming])`（`:235`）——同 `full_name` 覆盖、不同追加——再按 `full_name` 升序排序后整体重写。」
   → 新句：「`RuntimeManifest.publish(root, ruby_abi, platform, generator, incoming, lockfile_digest = nil, timeout = LOCK_TIMEOUT) : PublishResult`（`src/celerite/runtime_manifest.cr:317`）在锁内读旧文件，先由 `validate_entries`（`:577`）分流整档重建与逐条裁剪，再把保留条目与 `upsert_gems(previous, [incoming])`（`:282`）合并——同 `full_name` 覆盖、不同追加——按 `full_name` 升序排序后整体重写。」
   依据：HEAD `runtime_manifest.cr:317-354`、`:282`、`:577`。
4. §4.6（task-419 前原句）：「只有「可解析 + `format` + `schema_version` + `same_path?(install_root)` + `ruby_abi` + `platform`（调用方给出非 nil `lockfile_digest` 时还要求 digest 相等）」才合并；不要求旧条目对应的 gem 产物仍存在。任一不满足 → 丢弃旧文件内容，从空集合写本次条目，并返回原因。」
   → 新句：拆成整档层与条目层。整档层判「可解析 + `format` + `schema_version` + `same_path?(install_root)` + `ruby_abi` + `platform`（调用方给出非 nil `lockfile_digest` 时还要求 digest 相等）」，不满足才丢弃重建；条目层对每条既有 `gems[]` 跑 `validate_gem` 与可选 checksum，坏条进 `pruned`、其余保留；**不再要求所有旧条目产物存在**，单条缺失只裁剪该条，不触发整档重建；两层互斥。
   依据：`runtime_manifest.cr:577-605`、`:609-632`、`:634-655`、`:229-234`。
5. §4.7（task-419 前原句）：「`publish` 返回非 nil 原因时，`Installer#write_runtime_manifest` 写一行 `manifest_rebuilt: <reason>` 到 `@manifest_log`（默认 `STDERR`，`:635`；构造器第 6 个参数，`:65`，供测试注入 `IO::Memory`）。」
   → 新句：「`publish` 返回 `PublishResult`；`Installer#write_runtime_manifest`（`src/celerite/installer.cr:618`）对 `pruned` 每条写一行 `manifest_pruned: <full_name>: <reason>`（`:642`），仅 `rebuilt_reason` 非 nil 时写一行 `manifest_rebuilt: <reason>`（`:645`），两者互斥；均写 `@manifest_log`（默认 `STDERR`；构造器第 6 个参数，`:67`）。」
   依据：`installer.cr:618-646`、`:67`。
6. §4.11/§4.12（原句）：「`validate(...)` 返回 `{Bool, String}`（`:471`）」→ 行号改 `:547`，并补「发布路径用 `validate_entries`（`:577`）；规则 1–6（及 JSON 解析失败）整档重建，规则 7–11 只裁剪该条」。依据：HEAD `runtime_manifest.cr:527`、`:547`、`:577`。
7. §6.1（task-419 前原句）：「下一次发布前的合并资格检查（§4.6）不校验产物存在性，所以**不会**因旧条目消失而触发重建——旧条目会保留到该 `full_name` 被重新发布或文件被判定不可合并为止。」
   → 新句：「下一次发布前的条目层校验（§4.6）会逐条检查产物：产物已消失的条目被裁剪并从清单移除，stderr 记 `manifest_pruned: <full_name>: <gem_dir missing|...>`，其余条目保留，**不会**整档重建；被裁剪条目只有在该 `full_name` 再次发布时才重新出现。」
   依据：`runtime_manifest.cr:577-605`、`:634-655`；`installer.cr:642`。
8. §6.11（原句）：「既有文件损坏/环境不符时整份丢弃」→「既有文件**结构性**损坏/环境不符时整份丢弃（条目级裁剪只丢坏条，不影响其余条目）」。依据：`runtime_manifest.cr:609-632` 与 `:634-655`。

### 实测对照（引用 task-419，`ef00d60`）

3 gem `alpha/beta/gamma` + 删 `gems/beta-1.0.0` + 装 `delta`：`gems[] == ["alpha-1.0.0", "delta-1.0.0", "gamma-1.0.0"]`，stderr `manifest_pruned: beta-1.0.0: gem_dir missing: gems/beta-1.0.0`，不含 `manifest_rebuilt`；截断 JSON → `manifest_rebuilt: invalid runtime manifest JSON`，只留本次发布条目。原文见 `docs/compat-evidence/2026-12-03.md` 的 `## task-419` 与 `## task-421`。

### 自查与未覆盖

- `grep -n "不要求旧条目\|不校验产物"` 仅命中本小节的「task-419 前原句」引述，正文零命中。
- `docs/compat-claims/M8-batch-bridge.md` 未改：全文无 runtime manifest 相关失实断言；其 `:103` 的「未校验产物」指 plan-cache 缓存边界，与 manifest 无关。
- 未重排 §2、§4.3–4.5、§6.9 等未触及段落在 task-419 后偏移的历史行号；本轮只校正被订正句所引 HEAD 行号。

## task-423 二次订正：条目级裁剪触发条件与 `lockfile_digest` 语义

- 执行人：工部尚书 gongbu-t423（首辅分派 task-423）。基线 `HEAD == origin/main == f78a77e19ea8cd34aaa1d1764b102e01d31ca69f`（`git rev-parse HEAD` 实测一致）。只改文档：本文件与 `docs/compat-evidence/2026-12-03.md`；未改 `docs/roadmap.md`（L179/L180/L181 仍 `- [ ]`）、`src/**`、`spec/**`、`assets/**`、`docs/compat-claims/**`、`.github/**`；未声称 L179 闭合或 M9 完成。
- 触发：大理寺卿核验 task-421（`4eb4ac8`）发现两处文档与代码不符：条目级触发条件混入「单条字段级解析失败」，`lockfile_digest` 写成「调用方给非 nil 值才要求相等」。

### 逐处订正（原句 → 新句 → 代码依据）

1. **结论段（`:3`）**
   - 原句：「单条 gem 产物缺失、字段级解析失败或校验和不符只裁剪该条」
   - 新句：「单条**已解析成功**的 gem 条目其产物或产物元数据缺失/不符（`gem_dir`/`spec_path` 缺失、`extension_dir`/`build_complete` 不一致、校验和不符）只裁剪该条；单条 `gems[]` 缺键、类型错、未知键或非对象在严格 `from_json` 阶段即失败，归整档重建」
   - 依据：`runtime_manifest.cr:487-513`（`from_json`）、`:704-756`（`parse_gem`/`fetch_key`/`reject_unknown_keys` 抛 `ParseError`）、`:577-605`（`validate_entries` 只遍历已解析条目）、`:634-655`（`validate_gem`）。

2. **§4.6（`:80`）**
   - 原句：「调用方给出非 nil `lockfile_digest` 时还要求 digest 相等」；条目层含「字段级解析失败」。
   - 新句：「`lockfile_digest` 无条件相等比较；调用方传 nil 而文件带非 null digest 时同样触发 `lockfile digest mismatch` 整档重建，nil 不是通配」；条目层收敛为「已解析条目的产物/产物元数据缺失或校验和不符」：`gem_dir missing`、`spec_path missing`、路径逃逸、`extension_dir`/`build_complete` 不一致、`checksum mismatch`；缺键/类型错/未知键/非对象归整档。
   - 依据：`runtime_manifest.cr:627-629`（`unless current.lockfile_digest == lockfile_digest` → `lockfile digest mismatch`）、`:585-605`、`:634-655`、`:704-756`。

3. **§4.12 规则 6（`:92`）**
   - 原句：「传入 `lockfile_digest` 非 nil 且与文件不一致」
   - 新句：「`lockfile_digest` 与文件记录不相等（无条件比较；传入 nil 而文件带非 null digest 同样失败，nil 不是通配）」
   - 依据：`runtime_manifest.cr:627-629`。

4. **§6.2（`:124`）**
   - 原句（要点）：「调用方以非 nil 值校验该文件会得到 `lockfile digest mismatch`」
   - 新句：「`validate` 对 `lockfile_digest` 无条件比较；调用方传 nil 而文件带非 null digest 时同样得到 `lockfile digest mismatch` 整档重建，nil 不是通配符」；并写明当前生产调用方传 nil：`Installer` 发布路径未传 digest，`src/celerite/cli/commands_install.cr:2241-2242` 的 `validate_file(..., nil)`。task-419 `:252` 已把 `lockfile_digest` 不符列为整档触发条件。
   - 依据：`runtime_manifest.cr:627-629`；`src/celerite/cli/commands_install.cr:2241-2242`。

5. **`## task-421` 当前行为（`:329`）与新句（`:334`）**
   - 原句（`:329`）：「条目层（`gem_dir`/`spec_path` 缺失、字段级解析失败、逃逸、扩展产物不全、校验和不符）」；原句（`:334`）：「单条 gem 产物缺失、字段级解析失败或校验和不符只裁剪该条」
   - 新句（`:329`）：结构层补「条目缺键或非对象」；条目层改为「**已解析条目**的 `gem_dir`/`spec_path` 缺失、路径逃逸、`extension_dir`/`build_complete` 不一致、校验和不符」。新句（`:334`）：「单条**已解析成功**的 gem 条目其产物或产物元数据缺失/不符只裁剪该条；单条 `gems[]` 缺键/类型错/未知键/非对象归整档重建」
   - 依据：`runtime_manifest.cr:609-632`（结构层）、`:704-756`、`:577-605`、`:634-655`。

### 行号订正（均按 HEAD `f78a77e` 的 `src/celerite/runtime_manifest.cr`）

- §2 `path_for`：`:191` → `:273`（`def self.path_for` 在 `:273`）。
- §2 `FORMAT`/`SCHEMA_VERSION`：`:38-39` → `:39-40`（`:39`/`:40`）。
- §2 `resolve_inside` 区间：`:437-455` → `:660-682`（`resolve_inside` `:660`，`within?` `:684`；task-426 再收窄为 `:660-678`，`:682` 为 `within?` 的注释行）。
- §2 `load`/`validate_file`：`:461`/`:471` → `:517`/`:527`。
- §4.3 `write_atomic`：`:396` → `:455`。
- §4.4 `with_file_lock`：`:320` → `:376`；`LockTimeout` 构造：`:344` → `:400`。
- §4.5 目录锁：`:373` → `:429`（`acquire_directory_lock`）。
- 依据区间：`validate_entries` `:577-605`；`validate_gem` `:634-655`；§6.1 依据 `:634-655`。收窄前的原区间（历史）见 `## task-424`。

### 已知未修

- §2「`from_json` 严格……（`:428`）」：task-428 已定位并订正——HEAD `1486907` 的 `:428` 是空行（`:416-427` 为 `acquire_flock` 主体，`:429` 起为 `acquire_directory_lock`），与 `from_json` 无关；`def self.from_json` 在 `:487`、`end` 在 `:513`，§2 现记 `:487-513`。
- §4.10 `fallback_runtime_gem` 原记 `installer.cr:676`：task-423 时未复核；task-426 在 HEAD `3d264d9` 复核为 `:690`（`ab705de` 时为 `:686`，task-425 使 `installer.cr` 行号 +4）。
- 未重跑 spec/build：纯文档改动；门禁仅 `git diff --check`、`git diff --cached --check`、`crystal tool format --check src spec`。
- 未勾 `docs/roadmap.md:179/180/181`，未声称 L179 闭合或 M9 完成。

## task-424 订正：恢复结论段分隔符、收窄依据区间

- 执行人：工部尚书 gongbu-t424（首辅分派 task-424）。基线 `HEAD == origin/main == ab705dee1e662eb76b09c6d357eef71db3fd77d0`（`git rev-parse HEAD` 实测一致）。只改文档：本文件与 `docs/compat-evidence/2026-12-03.md`；未改 `docs/roadmap.md`（L177/L179/L180/L181 仍 `- [ ]`）、`src/**`、`spec/**`、`assets/**`、`docs/compat-claims/**`、`.github/**`；未声称 L177/L179 闭合或 M9 完成。
- 触发：大理寺卿核验 task-423 / task-422 时发现本文件结论段分隔符丢失导致两句粘连，以及 `## task-423` 两处依据区间行号偏松（`validate_entries` 实际止 `:605`、`validate_gem` 实际止 `:655`）。

### 逐处订正（原 → 新）

1. **结论段（`:3`）**
   - 原（粘连）：「……在严格 `from_json` 阶段即失败，归整档重建`StaticGemspec` 回退（`plan == nil`）的安装也写一条 `metadata_source: "fallback"` 的最小记录。」
   - 新：「……在严格 `from_json` 阶段即失败，归整档重建；`StaticGemspec` 回退（`plan == nil`）的安装也写一条 `metadata_source: "fallback"` 的最小记录。」
   - 说明：仅补一个分号，恢复句读，语义未改。

2. **`## task-423`「行号订正」的依据区间**
   - 原句（历史）：「依据区间收窄：`validate_entries` `:577-607` → `:577-605`；`validate_gem` `:634-658` → `:634-655`；§6.1 依据 `:634-641` → `:634-655`。」
   - 新句：「依据区间：`validate_entries` `:577-605`；`validate_gem` `:634-655`；§6.1 依据 `:634-655`。收窄前的原区间（历史）见 `## task-424`。」
   - 记录：`validate_entries` 原记 `:577-607`、实际止 `:605`，现为 `:577-605`；`validate_gem` 原记 `:634-658`、实际止 `:655`，现为 `:634-655`。偏松原值仅作历史引述。本轮抽查 12 处已核对（逐处见 `## task-426`）；其余未逐一复核。

## task-426 订正：三处旧行号与本轮核对计数（基线 3d264d9）

- 执行人：工部尚书 gongbu-t426（首辅分派 task-426）。基线 `HEAD == origin/main == 3d264d9bcfcbd64bea0b145f84eaaae1e87dafe5`（`git rev-parse HEAD` 实测一致）。只改文档与 spec；未改 `src/**`、`assets/**`、`docs/roadmap.md`（L177/179/180/181 仍 `- [ ]`）、`docs/compat-claims/**`、`.github/**`。
- 触发：大理寺卿核验 task-425 指出本文件三处行号仍是 task-424 之前的值，且 `## task-424` 的「其余正文引用均为实际区间」过宽。
- 逐处订正（原 → 新 → 依据，HEAD `3d264d9` 实测）：
  1. `from_json`：`:480-513` → `:487-513`。`def self.from_json` 在 `:487`、`end` 在 `:513`；`:480` 是 `to_json` 内 `gems` 字段块的 `end`（`def to_json` `:466-482`）。改 §6.1（`:329`）与 `## task-423` 依据（`:372`）。
  2. `resolve_inside`：`:660-682` → `:660-678`。`def self.resolve_inside` 在 `:660`、`end` 在 `:678`；`:682` 是 `within?` 的注释行（`def self.within?` `:684`，注释 `:680-683`）。改 §2（`:33`）与 §6.9（`:131`）；`## task-423` 行号订正（`:398`）保留原值并注明再收窄。
  3. `installer.cr` `fallback_runtime_gem`：`676` → `690`。HEAD 的 `def` 在 `:690`，`:680` 是上一处调用 `write_runtime_gem(...)` 的 `)`；`ab705de` 时为 `:686`/`:676`，task-425 在 `installer.cr` 增加 `metadata_yaml:` 实参后 +4。改 §4.10（`:84`）；`## task-423` 已知未修（`:408`）改为记录复核结果。
- 核对计数：本轮实际核对 12 处引用——`to_json` `:466-482`、`from_json` `:487`/`:513`、`resolve_inside` `:660`/`:678`、`within?` `:684`（注释 `:680-683`）、`fallback_runtime_gem` `:690`（`ab705de` `:686`）、`validate_entries` 止 `:605`、`validate_gem` 止 `:655`、`structural_reason` 止 `:632`、`load` `:517`、`validate_file` `:527`、`write_atomic` `:455`。其余正文引用（`path_for`、`with_file_lock`、`LockTimeout`、`acquire_directory_lock`、`installer.cr:642`/`:645`、`parse_gem` `:704-756`、`:428` 等）未逐一复核。
- 依据（实跑）：`Select-String -Path src/celerite/runtime_manifest.cr -Pattern "def self\.from_json|def self\.resolve_inside|def self\.within\?"` → `:487`/`:660`/`:684`；`Get-Content src/celerite/installer.cr` 取 `:690` `private def fallback_runtime_gem`；`git show ab705de:src/celerite/installer.cr` 逐行取 `:686`。
- 未验证：Linux/CI 未复跑；`:428` 引用由 task-428 定位（HEAD `1486907` 该行为空行，见 `## task-428`）。

## task-428：订正 §2 `from_json` 的 `:428` 旧引用（基线 1486907）

- 执行人：工部尚书 gongbu-t428（首辅分派 task-428）。基线 `HEAD == origin/main == 1486907105a8a0a8100d4dcb8bb8d9e656251d84`（实测一致）。只改本文件与 `docs/compat-evidence/2026-12-03.md`；未改 `docs/roadmap.md`（L177/179/180/181 仍 `- [ ]`）、`src/**`、`spec/**`、`assets/**`、`docs/compat-claims/**`、`.github/**`；未声称 L177/L179 闭合或 M9 完成。
- 触发：task-426 在「已知未修」登记 §2 的 `:428` 未复核，并在「未验证」写「`:428` 引用仍未定位」。
- 定位（实跑）：`src/celerite/runtime_manifest.cr:428` 在 HEAD `1486907` 为空行（`:416-427` 为 `private def self.acquire_flock` 主体，`:429` 起为 `private def self.acquire_directory_lock`），与 `from_json` 无关。`def self.from_json` 在 `:487`、`end` 在 `:513`；`:494` 调 `reject_unknown_keys`，即严格拒绝未知键。`git show ab705de:src/celerite/runtime_manifest.cr` 的 `from_json` 同为 `:487`（task-426 已交叉核对）。
- 订正（原 → 新）：§2「`from_json` 严格……（`:428`）」→「……（`:487-513`）」；「已知未修」该条改为已订正记录；`## task-426` 的「未验证」改为已定位。
- 依据：`src/celerite/runtime_manifest.cr:428`（空行）、`:487`（`def self.from_json`）、`:513`（`end`）、`:494`（`reject_unknown_keys`）。
- 未验证：Linux/CI 未复跑；纯文档改动，未重跑 spec/build；门禁见本文件与 `docs/compat-evidence/2026-12-03.md` 的 `## task-428`。



## task-432：runtime 适配层按当前 lock 收敛激活范围（基线 cbbedf6）

- 执行人：工部尚书 gongbu-t432（首辅分派 task-432，M9 L179 S2 第一步）。基线 `HEAD == cbbedf6`（`3897491` 后继）。
- 设计落地：`commands_surface.cr:1707` 新纯函数 `runtime_scope_full_names`；`commands_install.cr:2252-2253` 无条件注入 `CELERITE_RUNTIME_SCOPE`（空 lock 发空串）；`assets/runtime/setup.rb:44/111/120/126` 解析 `Set`、`missing` fail-closed（`lock gem not installed: <first>`）、遍历时按 `full_name` 过滤。spec load/`require_paths`/`extension_dir`/`loaded_specs ||=` 未动。
- 验收：`spec/m9_runtime_adapter_spec.cr:304` 四步（foo+bar 锁双 gem → 删 bar 后 lock 无/manifest 有 → bundle exec `bar=absent` → manifest 模式 stdout 逐字节/loaded 集合/安装根 `$LOAD_PATH` 集合与参考一致，不断言序列）。父提交同 example 红：`bar=present` 且 loadpath 含 `gems/bar-0.1.0/lib`，`1 examples, 1 failures`。
- 门禁：format 0 / build 0 / adapter spec `5 examples, 0 failures, 1 pending` / 回归 `60 examples, 0 failures` / claims 304 up to date / 两个 diff-check 0。
- 未勾 `docs/roadmap.md:179`，未声称 L179 闭合或 M9 完成；风险见 `docs/compat-evidence/2026-12-03.md` 的 `## task-432`。

## task-446 L179 裁定（B 不可勾）

- 日期：2026-12-05；执行人：工部尚书 gongbu-t446（首辅分派 task-446，纯文档）。
- 基线：`HEAD == origin/main == 20d6e702be8e81435e703c6312497b3089975586`（`git rev-parse HEAD`；开工 `git fetch origin` + `git pull --ff-only` 后 `Already up to date`，tracked 干净）。
- 裁定：**B（不可勾）**。理由：`docs/roadmap.md:179` 子句「逐步实现 `Bundler.setup`/`require`/`definition` 所需语义」中 `Bundler.definition` 零实现；「避免无条件加载完整 `bundler/setup`」只在 `CELERITE_RUNTIME=manifest` 时成立，默认 `celerite exec` 仍注入 `-rbundler/setup`。
- 本轮**不勾选** `docs/roadmap.md:179`；该文件未改，177/179/180/181 仍为 `- [ ]`。

### 子句判定

| 子句 | 判定 | 依据 |
| --- | --- | --- |
| S1 版本化 runtime manifest | 满足 | `format=celerite-runtime-manifest/1` + `schema_version`；task-416/419/423/440 |
| S2 小型 Ruby 适配层 | 满足 | `assets/runtime/setup.rb` opt-in；task-420/432/437/439 |
| S3 仅激活 gem | 部分 | 激活路径成立，但 `Gem.loaded_specs` 仅 `||=`、未设 `activated`；范围外条目处理有限 |
| S4 设置 load path | 满足 | `require_paths` + `extension_dir`；task-420/439 |
| S5 执行 `Kernel.require` | 满足 | `require_features` 逐项 `Kernel.require`，`LoadError` fail-closed |
| S6 `Bundler.setup`/`require`/`definition` 语义 | 部分 | `setup`/`require` 的窄路径有；`Bundler.definition` 零实现 |
| S7 避免无条件加载完整 `bundler/setup` | 部分 | 仅 `CELERITE_RUNTIME=manifest`；默认 `celerite exec` 仍注入 `-rbundler/setup` |

### 强制披露（18 条）

1. **D1 opt-in**：manifest 运行时仅 `CELERITE_RUNTIME=manifest` 启用；默认仍走 Bundler。
2. **D2 与 Bundler 语义差异**：适配层不等价于 `Bundler.setup`；group/platform/development 等语义未实现。
3. **D3 环境**：仅 Windows x64-mingw-ucrt、Ruby 4.0.6 / RubyGems 4.0.16 实测；其它平台未验证。
4. **D4 原生扩展**：未真实加载 native `.so`；task-439 e2e 用 `.rb` 冒充 `native_demo_ext`。
5. **D5 逐 gem 元数据读取**：适配层仍对每条 `Gem::Specification.load`（`assets/runtime/setup.rb`），与 `docs/roadmap.md:183`「常规 `.gem` 安装只需要一次元数据读取」相反。
6. **D6 `Gem.loaded_specs`**：仅 `||=` 写入，不设 `activated`；「`full_require_paths` 未同步」经实测不成立，不得写成事实。
7. **D7 manifest 字段**：`checksum`/`metadata_source`/`generated_at` 等字段运行期未消费。
8. **D8 fallback 条目**：`metadata_source: "fallback"` 只保证最小记录，不保证完整 spec 字段。
9. **D9 scope**：仅覆盖 `GEM` 源；path/git 等源不在 scope，且经 ENV 传递受大小限制。
10. **D10 lock digest**：只在 `exec` 校验；install/其它入口不校验。
11. **D11 无锁 fail-closed**：仅 manifest 分支；exit 5 直接 `return`，无具名错误类。
12. **D12 `docs/roadmap.md:183`**：未达成（一次元数据读取、Ruby 应用无需完整 Bundler 的目标仍被默认路径阻断）。
13. **D13 M9**：未完成。
14. **D14 版本化**：只覆盖 `format`/`schema_version` 与 manifest 结构，不覆盖 Ruby/Bundler 语义版本协商。
15. **D15 锁**：manifest 锁未做跨进程并发压测。
16. **D16 更新面**：仅 `publish` 更新 manifest；其它入口不更新。
17. **D17 证据缺口**：task-437/439 此前无独立证据小节，本 task-446 已补（见 `docs/compat-evidence/2026-12-03.md` 的 `## task-437`、`## task-439`）。
18. **D18 manifest 分支前置**：要求 `definition`/`rubygems` 可用；`--disable-gems` 未实测。

### 若勾选所需的最小补齐

1. 真实 native `.so`：编译、安装、`require` 端到端加载并断言。
2. 多版本/默认 gem 共存：同名 default gem、多 platform 变体的激活与 `Gem.loaded_specs` 语义。
3. fallback 条目的运行期激活（`metadata_source: "fallback"`）。
4. `Bundler.definition`/groups/platforms 语义的最小实现与差分。
5. 默认 `celerite exec` 路径去除无条件 `-rbundler/setup`。
6. manifest 作为单一事实源：运行期不再逐 gem `Gem::Specification.load`，对齐 `docs/roadmap.md:183`。
7. scope 源边界（`GEM` 之外的 path/git）与 ENV 大小限制的明确行为。
8. 跨平台/ABI 支持与 CI 矩阵。
9. manifest 锁/并发的跨进程压测。

在上述补齐并取得可复现证据前，`docs/roadmap.md:179` 保持 `- [ ]`；本节不构成 L179/L180/L183 达成或 M9 完成的声明。

## task-530 L179 勾选裁定

- 裁定：**A（可勾，条件式）**。L179 的 12 道默认路径闸门在 `16777fe` 上全部满足，无代码补齐项；条件为本批同任务完成 C 收口——`:179` 单段括注、`:184` 改写、`C-cross-008` 就地改写（claim 计数不变）并登记 D-def-9。
- 依据提交：`27ed4b1`（task-523，最小 `Bundler.definition`，D-def-1..8）、`b7948e2`（task-525，默认 `exec` 转 adapter 优先 + reference 逃生门 + 空格/无锁回落）、`16777fe`（task-527，adapter 错误类继承链对齐 Bundler 4.0.24）。
- 独立核验：task-524 对 `27ed4b1` 判 PASS-WITH-CAVEATS；task-526 对 `b7948e2` 判 PASS-WITH-CAVEATS（29/0/0、父红 3/4、三态与空格/无锁实测成立）；task-528 对 `16777fe` 判 PASS-WITH-CAVEATS（E1/E2/E3 复现、四 spec 68/0/0、门禁全绿）。三次核验均未推翻。

### A/B/C 判据映射

t521 把 L179 拆为 A（`Bundler.definition` 语义）、B（默认路径切换 + 逃生门）、C（claims/roadmap 收口），要求三者合入才可勾。task-530 按该语义复核：

| 判据 | 内容 | 落点 | 结论 |
| --- | --- | --- | --- |
| A | `Bundler.definition`/`setup`/`require` 最小语义与差分 | `assets/runtime/setup.rb`、`spec/m9_runtime_adapter_spec.cr` | 成立（D-def-1..9 已声明） |
| B | 默认 `exec` 去无条件 `-rbundler/setup`，保留 reference 逃生门与失败回落 | `commands_install.cr`（auto fallback 与选路） | 成立（`b7948e2`，12 道闸全过才走 adapter） |
| C | claims/roadmap 收口 | 本文件、`docs/roadmap.md:179/:184`、`C-cross-008` | 本任务完成 |

裁定选项（t530 原文用语）：A＝条件式勾选（采纳）；B＝继续留空至 `:183` 达成或 D-def-9 有 spec 覆盖（未采纳）；C＝只登记差异不勾选（未采纳）。

### R1–R12 闸门判定

**R1–R12 编号为按 t521 判据语义重建，原表不在仓库。** 闸门按 `runtime_auto_fallback_reason` 的判定顺序排列；全部满足才加载 adapter，任一不满足回落参考 `-rbundler/setup`。

| 编号 | 闸门 | 代码位置（`src/celerite/cli/commands_install.cr`） | 判定 |
| --- | --- | --- | --- |
| R1 | 无 Gemfile/definition | `:2171-2173` | 满足（回落） |
| R2 | 无 Gemfile.lock | `:2174-2176` | 满足；强制 manifest 时 exit 5（`:2452-2456`） |
| R3 | Gemfile.lock 不可读 | `:2177-2181` | 满足 |
| R4 | 非 GEM 源（PATH/GIT/PLUGIN） | `:2185-2187` | 满足 |
| R5 | manifest 不可读 | `:2190-2193` | 满足 |
| R6 | Gemfile.lock 哈希失败 | `:2194-2197` | 满足 |
| R7 | lockfile digest 不符 | `:2198-2200` | 满足 |
| R8 | manifest 非法（条目/扩展/平台） | `:2204-2207` | 满足 |
| R9 | runtime scope 不可用 | `:2210-2211` | 满足 |
| R10 | manifest 条目缺失或 fallback | `:2212-2219` | 满足 |
| R11 | adapter 缺失 | `:2226-2229` | 满足 |
| R12 | adapter 路径含空格 | `:2220-2230` | 满足；auto 回落、强制 exit 1 |

验证：`spec/m9_runtime_default_path_spec.cr` 的 E1/E2 证明默认路径实际加载 adapter，E3 覆盖 R12，E4 覆盖无锁回落与强制 exit 5；`spec/m9_runtime_adapter_spec.cr` 覆盖 reference 逃生门（RUBYOPT 含 `/bundler/setup`）与强制 manifest 选路。

### 强制披露（与 `docs/roadmap.md:179` 括注同文）

> （task-530 裁定 A，条件为本批 C 收口：默认 `celerite exec` 在 `CELERITE_RUNTIME` 未设时按 auto 优先 adapter，按序过 12 道闸——无 definition、无 lock、lock 不可读、非 GEM 源、manifest 不可读、lock 哈希失败、lockfile digest 不符、manifest 非法、runtime scope 不可用、manifest 条目缺失/为 fallback、adapter 缺失、adapter 路径含空格——任一不满足即回落参考 `-rbundler/setup`；`CELERITE_RUNTIME=reference` 为无条件逃生门，`manifest` 强制 adapter 失败即关；路径含空格时 auto 回退、强制 exit 1，无 lock 时 auto 回退、强制 exit 5；adapter（`assets/runtime/setup.rb`）提供最小 `Bundler.setup`/`require`/`definition`，错误类仅 BundlerError/GemfileError/GemfileNotFound/InvalidOption/GemRequireError 5 个；definition 已登记 D-def-1..9：1 requirement 由锁合成 `= <version>`；2 `resolve`/`to_lock` 抛 GemfileError；3 `no_resolve_needed?` 恒 true；4 仅接受当前锁且无 unlock，否则 InvalidOption；5 `sources` 为 Array 非 SourceList；6 `requested_groups` 仅按 `BUNDLE_WITH`/`BUNDLE_WITHOUT`/`BUNDLE_ONLY`；7 `specs` 不含运行中 bundler；8 gemfile/lockfile 为 String 非 Pathname；9 `default_gemfile` 不上溯、不认 `gems.rb`，`default_lockfile` 忽略 `BUNDLE_LOCKFILE` 且 `gems.rb` 工程返回 `gems.rb.lock` 而参考为 `gems.locked`（代码级核实、无 spec 覆盖；`celerite exec` 恒导出 `BUNDLE_GEMFILE`/`BUNDLE_LOCKFILE`，Gemfile 工程不受影响）；仅支持 GEM 源，PATH/GIT/PLUGIN 源触发回落；实测矩阵仅 Windows x64-mingw-ucrt + Ruby 4.0.6 / Bundler 4.0.24 / Crystal 1.22.1，Linux/macOS/CI 与跨 Ruby/Bundler 版本未验；L179 勾选≠M9 完成，`:183` 验收未达成、L168 未达成、默认路径性能未基准。详见 `docs/roadmap-evidence/M9-l179-runtime-manifest.md` §task-530。）

### `docs/roadmap.md:184` 改后原文

> task-467 状态：Ruby 侧读取已收敛（plain/fallback/native 1/1、4.0.24 插件 0/0、2.7.2 插件 1/0）；L168 未完成；L179 已按 task-530 裁定勾选（默认路径切 adapter，附 D-def-1..9 与强制披露）；L180、L181 已按 task-508/task-519 裁定勾选并附 D1–D9。

### `docs/compat-claims/cross-cutting.md` C-cross-008 改写

改前：

```markdown
## C-cross-008 Ruby 运行时场景走参考的 `bundler/setup`，不是独立轻量 Ruby 运行时

- 状态：已声明差异
- 参考行为（4.0.24）：`Bundler.setup`
- 我方行为：运行时兼容路径加载参考 `bundler/setup`；独立轻量适配器排在 M9
- 判据：`bash script/differential ruby-api`
- 边界：`ruby-api` 证明的是经由该参考边界的行为等价，不声称 Crystal 自带 Ruby API
```

改后（状态枚举保持 `已声明差异`）：

```markdown
## C-cross-008 Ruby 运行时默认优先 manifest 适配层、失败回落参考的 `bundler/setup`，不是独立轻量 Ruby 运行时

- 状态：已声明差异
- 参考行为（4.0.24）：`Bundler.setup`
- 我方行为：`celerite exec` 在 `CELERITE_RUNTIME` 未设或为 `auto` 时，先按安装期 manifest 与 Gemfile.lock 依次校验 12 道闸，全过则加载 `assets/runtime/setup.rb` 适配层（最小 `Bundler.setup`/`require`/`definition`，definition 已声明差异 D-def-1..9）；任一闸不满足回落参考 `bundler/setup`。`CELERITE_RUNTIME=reference` 无条件走参考，`manifest` 强制适配层、失败即关（无 lock exit 5，adapter 路径含空格 exit 1）。仅支持 GEM 源，PATH/GIT/PLUGIN 源回落参考。
- 判据：`bash script/differential ruby-api`
- 边界：适配层不是独立轻量 Ruby 运行时，也不完整实现 Bundler 公共 API；`ruby-api` 证明的是选定场景经适配层或参考边界的行为等价，未覆盖 Linux/macOS/CI、跨 Ruby/Bundler 版本、真实 native `.so` 加载与默认路径性能
```

改动原因：`b7948e2` 后默认路径已切 adapter，旧文案「运行时兼容路径加载参考 `bundler/setup`」与现码不符。

### 门禁

```text
compat-claims: 304 claims, index written (13 files)
compat-claims: 304 claims, index up to date
```

`ruby script/compat-claims-index --check` exit 0；`crystal tool format --check src spec` exit 0；`git diff --check` 空。`docs/compat-claims/README.md` 的 C-cross-008 行随索引重生更新，属预期，计数仍 304。

### `docs/roadmap.md:183` 仍不可达

判定：**未达成**。理由：install 期仍未做到「常规 `.gem` 安装只需要一次元数据读取」（adapter 仍逐 gem `Gem::Specification.load`），且默认 `exec` 新增闸门开销未基准、真实 native `.so` 加载未验；t446 九条最小补齐仅闭第 4/5 条（definition 语义、默认路径去 `-rbundler/setup`），其余归 `:183`/`:168`。

### 未验证项

- Linux/macOS/CI 与干净机。
- 跨 Ruby/Bundler 版本矩阵（实测仅 Ruby 4.0.6 / Bundler 4.0.24 / Crystal 1.22.1 / Windows x64-mingw-ucrt）。
- `gems.rb`/`BUNDLE_LOCKFILE` 探针（D-def-9 仅代码级核实，无 spec）。
- 真实 native `.so` 的编译—安装—`require` 端到端加载。
- manifest 锁与并发的跨进程压测。
- 默认路径（含 12 道闸）性能基准。

### 声明边界

本节不得被引用为「M9 完成」「L168 达成」「默认路径性能无回归已证明」；L179 勾选只表示该条的场景证据成立。

## task-691

D-def-9 spec coverage in `spec/m9_runtime_adapter_spec.cr` (example
"registers D-def-9 definition path differences from Bundler 4.0.24",
inserted after the task-523 no-Gemfile example). One probe prints
`outcome`/`lockfile`/`gemfiles` basenames from `Bundler.definition`
(rescuing `Exception` into `raised:<class>:<message>`). Reference side
runs Bundler 4.0.24 from `.upstream-specs/v4.0.24/bundler/lib`
(`runtime_reference_lib`); adapter side is direct-loaded with
`ruby -r<assets/runtime/setup.rb>` and `CELERITE_RUNTIME_ROOT`/
`CELERITE_RUNTIME_MANIFEST`/`CELERITE_RUNTIME_LOCK_DIGEST` set, like the
preceding task-523 example. All touched ENV keys are restored in an
`ensure` block.

Measured values (child run, Windows x64-mingw-ucrt, Ruby 4.0.6 /
Bundler 4.0.24 / Crystal 1.22.1):

- A (upward search, chdir `<app>/sub/deeper`, no `BUNDLE_GEMFILE`/
  `BUNDLE_LOCKFILE`): reference (`-rbundler/setup`) `returned`,
  lockfile `Gemfile.lock`, gemfiles `Gemfile`; adapter
  `raised:Bundler::GemfileNotFound:Could not locate Gemfile`.
- B (`BUNDLE_LOCKFILE=<app>/custom.lock`, no `BUNDLE_GEMFILE`):
  reference lockfile `custom.lock`, gemfiles `Gemfile`; adapter
  lockfile `Gemfile.lock`, gemfiles `Gemfile` (adapter ignores
  `BUNDLE_LOCKFILE`). Reference used plain `-rbundler`, not
  `-rbundler/setup`, because `custom.lock` does not exist and setup
  would fail while materializing before the probe could read
  `definition.lockfile`.
- C (`Gemfile` renamed to `gems.rb`, `Gemfile.lock` untouched,
  `BUNDLE_GEMFILE=<app>/gems.rb`): reference lockfile `gems.locked`,
  gemfiles `gems.rb`; adapter lockfile `gems.rb.lock`, gemfiles
  `gems.rb`. Reference again used plain `-rbundler` because
  `gems.locked` does not exist.

Source lines (verified in this checkout): reference
`.upstream-specs/v4.0.24/bundler/lib/bundler/shared_helpers.rb:25-35`
(`default_lockfile`: `BUNDLE_LOCKFILE` at lines 26-27, `gems.rb` ->
`gems.locked` at lines 31-32), delegated by
`.upstream-specs/v4.0.24/bundler/lib/bundler.rb:442-448`; adapter
`assets/runtime/setup.rb:618-627` (`default_gemfile` =
`ENV["BUNDLE_GEMFILE"]` or `Dir.pwd/Gemfile`, `default_lockfile` =
`"#{default_gemfile}.lock"`). No adapter change in this task.

Counts: child `crystal spec spec/m9_runtime_adapter_spec.cr` (with
`CELERITE_BRIDGE_SERVER=<repo>/assets/bridge/server.rb`; without it the
six task-435 platform examples error in `locate_server` because the
temporary spec executable cannot locate `assets/bridge/server.rb`
relative to itself -- unrelated to this example):
`23 examples, 0 failures, 0 errors, 0 pending`.
Parent: `git archive 57a8220` unpacked (no pipe) with the new spec
copied in -- archive-only run fails at the task-433 prerequisite gate
(`spec/m9_runtime_adapter_spec.cr:354`, `1 examples, 1 failures`)
because the archive contains no machine-local `bin/` build or
`.upstream-specs` tree; with those prerequisites pointed at the main
checkout artifacts the copied-in D-def-9 example passes on parent code
(`1 examples, 0 failures`), because the D-def-9 behaviour already
exists in the parent adapter and this task only adds spec coverage.
No behavioural parent-red is claimed.

Gates: `crystal tool format --check src spec` exit 0;
`ruby script/compat-claims-index --check` -> `320 claims, index up to
date` exit 0; `git diff --check` empty.

Unverified: via `celerite exec` the CLI always exports
`BUNDLE_GEMFILE`/`BUNDLE_LOCKFILE`, so D-def-9 is observable only on
the direct-load path exercised here; POSIX not run. This section does
not claim L168, `:183`, or M9 completion.
