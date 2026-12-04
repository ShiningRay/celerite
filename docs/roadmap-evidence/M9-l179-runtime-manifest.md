# M9 L179 S1：版本化 runtime manifest（task-416）

结论：Crystal 侧已能生成、严格读取并校验 `<install_root>/.celerite-runtime-manifest.json`；Ruby 适配层、fixture 差分与运行时消费者属 S2，未做；`docs/roadmap.md:179` 未勾选，`docs/roadmap.md:183`「常规 .gem 安装只需要一次元数据读取」未达成。

## 1. 范围与基线

- 基线：`HEAD == origin/main == e9d19e1`（`git fetch origin` 后 `git status --porcelain --untracked-files=no` 为空，tracked 树干净）。
- 本 task 只做 L179 的 S1 切片：Crystal 生成 + 校验 manifest，不写 Ruby 适配层，不加 bridge op，不改 CLI 签名链。
- 改动文件：`src/celerite/runtime_manifest.cr`（新）、`src/celerite/installer.cr`、`src/celerite.cr`（+1 require）、`spec/m9_runtime_manifest_spec.cr`（新）、`docs/roadmap-evidence/M9-l179-runtime-manifest.md`（新）、`docs/compat-evidence/2026-12-03.md`（追加 `## task-416`）。
- 未改：`docs/roadmap.md`、`docs/compat-claims/*`、其它 `src/**`/`spec/**`、`script/**`、CI、发布顺序、GC/权限/原子 rename 语义、bridge op 表。

## 2. 格式与字段

- 路径：`RuntimeManifest.path_for(install_root)` = `<install_root>/.celerite-runtime-manifest.json`（`src/celerite/runtime_manifest.cr:194`）。
- `FORMAT = "celerite-runtime-manifest/1"`、`SCHEMA_VERSION = 1`（`:33-34`）。二者只版本化本文件，**独立于** `InstallPlan::SCHEMA_VERSION = 3`：install plan 描述一次元数据解析，manifest 描述一个安装根；注释见文件头 `:3-14`，不得把两个版本号互相推导。
- 顶层字段：

| 字段 | 类型 | 语义 |
| --- | --- | --- |
| `format` | String | 固定 `celerite-runtime-manifest/1` |
| `schema_version` | Int | 固定 `1` |
| `generator` | String | 生产者，如 `celerite 0.1.0` |
| `ruby_abi` | String | 安装目标 ABI，如 `4.0.0` |
| `platform` | String | `Gem::Platform.local.to_s`，如 `x64-mingw-ucrt` |
| `install_root` | String | 绝对安装根；路径字段相对它 |
| `lockfile_digest` | String? | 产生该安装的 lockfile 摘要；S1 恒为 `null`（见 §6） |
| `generated_at` | String | UTC ISO-8601，`%Y-%m-%dT%H:%M:%SZ` |
| `gems` | Array | 已发布 gem 条目（S1 每次发布写一条，见 §6） |

- `gems[]` 字段：`name`、`version`、`platform`、`full_name`、`checksum`（String?）、`original_platform`（String?）、`require_paths`、`extensions`、`executables`、`bindir`、`gem_dir`、`spec_path`、`extension_dir`（String?）、`build_complete`（Bool）、`dependencies`（`[{name, type, requirements}]`）。
- 路径字段一律相对 `install_root`、分隔符统一 `/`；`validate`/`resolve_inside` 展开后必须仍在根内，绝对路径、空路径、`..` 越界、已存在路径的 symlink/junction realpath 逃逸均返回 `{false, "path escape: <field>"}`（`:353-392`）。
- `from_json` 严格：未知顶层键、未知 gem 键、未知 dependency 键、缺字段或类型不符均抛 `RuntimeManifest::ParseError`，不静默忽略（`:233`）。`load`/`validate_file` 把解析失败与 IO 失败转成 `{nil, reason}` / `{false, reason}`，调用方不接异常（`:263`/`:273`）。

## 3. 样例（真实安装产出，路径脱敏）

下例由真实 `assets/bridge/server.rb` + `gem build` 出的 `samplegem-1.0.0.gem` 经 `Installer#install` 写入，`RuntimeManifest.validate` 返回 `{true, ""}`；`install_root` 已替换为示例路径，其余为原值。本地 `gem_file:` 安装未带 checksum，故 `checksum` 为 `null`。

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

## 4. 写/读/校验时机与失效规则

- **写**：只在 `Installer#publish_install` 成功路径的最后一步、`publish_bin_stubs` 之后写（`src/celerite/installer.cr:551`/`:557`，实现 `:597`）。写前所有 gem dir / extensions / plugins / spec / cache / bin stub 已发布，因此 manifest 反映实际布局。
- **失败不写**：manifest 写入位于会抛错的发布步骤之后；任何发布失败（含 extension build、plugins、spec/cache rename、bin stub）在到达写入前抛错，`clean_partial` + restore 清理，manifest 不落地。`write_atomic` 自身失败只留 `<path>.tmp.<pid>` 并在 rescue 删除（`src/celerite/runtime_manifest.cr:201`）。
- **`--no-install`/`bundle cache` 不写**：`stage_gem` 在 `no_install` 下只 `cache_package` 并返回，不产生 `StagedInstall`，自然不进入 `publish_install`；未加旁路开关。
- **读/校验**：S1 只提供 API，无运行时消费者。`RuntimeManifest.load(path)` / `validate_file(...)` 供 S2 适配层或测试调用；`validate(current, install_root, ruby_abi, platform, lockfile_digest, checksums = nil)` 返回 `{Bool, String}`（`:289`）。
- **失效规则**（任一不满足即 `{false, reason}`，不抛）：
  1. `format` 不等于 `celerite-runtime-manifest/1`；
  2. `schema_version` 不等于 `1`；
  3. 传入的 `install_root` 与文件记录不一致（Windows 大小写不敏感）；
  4. `ruby_abi` 不一致；
  5. `platform` 不一致；
  6. 传入 `lockfile_digest` 非 nil 且与文件不一致；
  7. `gem_dir` 不存在或不是目录；
  8. `spec_path` 不存在或不是文件；
  9. `extensions` 非空时 `extension_dir` 缺失/不是目录，或其中缺 `gem.build_complete`，或 `build_complete` 为 false；
  10. 任一相对路径逃逸安装根；
  11. 传入 `checksums` 映射且该 gem 的 `full_name` 对应值与文件 `checksum` 不一致。
- S1 不自动删除失效 manifest：校验失败只报原因，由调用方决定重装或重写；运行时消费者在 S2 才接入。

## 5. S1 已做 / S2 未做

**S1 已做**

- 新 schema + 独立版本号 + 严格解析 + 原子写。
- 安装成功后生成 manifest（单 gem，见 §6），失败路径与 `--no-install` 不生成。
- `validate` 覆盖 §4 列出的全部失效规则，含路径逃逸、缺失产物、`gem.build_complete`、可选 checksum 比对。
- 25 例独立 spec：round-trip、路径包含、无 tmp 残留、同环境 `{true, ""}`、scheme/未知键/缺产物/ABI/platform/digest/逃逸/checksum/损坏 JSON/缺文件等负例，以及成功安装与注入失败两条接线用例。

**S2 未做（不得声称完成）**

- Ruby 适配层：按 manifest 激活 gem、设置 `$LOAD_PATH`、执行 `Kernel.require`；不加载完整 `bundler/setup`。
- `Bundler.setup`/`require`/`Definition` 所需语义的逐步实现。
- 与 Bundler/RubyGems 的 fixture 差分（输出、锁文件、退出码断言）。
- 运行时读取 manifest 的路径（当前无消费者）。
- manifest 的完整根清单/多条合并（见 §6）。

## 6. 已知边界

1. **每次发布只写一条 gem**：manifest 在 `publish_install` 内按当次 `StagedInstall` 生成，`gems` 只有该 gem；多 gem 安装最后一次发布覆盖前一次，最终文件只含最后发布的 gem。完整根清单需后续合并语义，S1 不假装是全量清单。
2. **`lockfile_digest` 恒为 `null`**：发布路径当前没有 lockfile digest，CLI 签名链未改；调用方以非 nil digest 校验该文件会得到 `lockfile digest mismatch`，这是预期行为，不用假值填充。
3. **`plan` 为 nil 时不写**：`StaticGemspec` 回退路径没有 `InstallPlan`，安装可成功但 manifest 不生成；不伪造元数据。
4. **`checksum` 可能为 null**：只有带 checksum 的下载/安装路径才有值；本地 `gem_file:` 安装为 null，校验方需允许 null（`checksums` 未提供时不比对）。
5. **写入失败在 bin stub 之后**：若最后一个 bin stub 已发布而 manifest 写失败，安装报错且无 manifest/tmp，但 bin stub 不会回滚；这是既有发布顺序的残余窗口，S1 未新增回滚逻辑。
6. **并发写无合并/锁**：同一安装根并发安装时最后写入者覆盖，manifest 不合并、不加锁。
7. **重装覆盖旧 manifest**：不保留上一版快照；与 spec/cache 的 restore 语义不同。
8. **安装根移动即失效**：`install_root` 与相对路径均按原根校验；移动后需重写 manifest。
9. **symlink/junction 逃逸只在实现层校验**：`realpath` 逻辑已写（`:353-374`），但本机创建符号链接需管理员权限，spec 未实跑该分支（见 §7）。

## 7. 未验证

- Ruby 适配层、fixture 差分、运行时消费者：未实现（S2）。
- 真实 macOS/Linux 运行：未跑；所有实跑在本机 Windows + Ruby 4.0.6 / RubyGems 4.0.16 完成。
- symlink/junction 逃逸：实现存在，spec 未覆盖（Windows 创建符号链接需管理员权限，本机失败）；POSIX 未跑。
- 多 gem 安装后的 manifest 内容：未做端到端断言（按 §6 预期为最后一个 gem）。
- 并发安装写 manifest：未测。
- manifest 写入失败后的 bin stub 残留窗口：未做故障注入。
- 全量 `crystal spec`：未跑；只跑本 task 指定 spec 与 4 个回归 spec。
- CI：未跑（仓库 CI 处于手动禁用状态）。
- `docs/roadmap.md:183` 的「一次元数据读取」：未达成，也未测量。

## 8. 门禁（raw）

```text
$ crystal tool format --check src spec
FORMAT_EXIT=0

$ shards build
Dependencies are satisfied
Building: celerite
In src\celerite\cli\commands_install.cr:2205:43
Warning: Deprecated File.executable?. Use `File::Info.executable?` instead
In src\celerite\cli\commands_install.cr:2268:20
Warning: Deprecated File.executable?. Use `File::Info.executable?` instead
A total of 2 warnings were found.
BUILD_EXIT=0

$ crystal spec spec/m9_runtime_manifest_spec.cr  # run 1
Finished in 1.18 seconds
25 examples, 0 failures, 0 errors, 0 pending
SPEC1_EXIT=0

$ crystal spec spec/m9_runtime_manifest_spec.cr  # run 2
Finished in 1.16 seconds
25 examples, 0 failures, 0 errors, 0 pending
SPEC2_EXIT=0

$ crystal spec spec/m9_install_failure_cleanup_spec.cr spec/m9_install_worker_spec.cr spec/static_gemspec_spec.cr spec/m9_metadata_yaml_bridge_spec.cr
Finished in 8.91 seconds
53 examples, 0 failures, 0 errors, 0 pending
REG_EXIT=0

$ ruby script/compat-claims-index --check
compat-claims: 304 claims, index up to date
CLAIMS_EXIT=0

$ git diff --check
DIFFCHECK_EXIT=0
```

`shards build` 的 2 条 `File.executable?` deprecation warning 位于 `src/celerite/cli/commands_install.cr:2205`/`:2268`，为既有告警，与本 task 无关。
