# M9 L176 闭合审计（task-404）

## 结论

**L176 按 `docs/roadmap.md:5` 的字面口径勾选。** `docs/roadmap.md:176` 已由 `- [ ]` 改为 `- [x]`，行内文字未改。`[x]` 只表示「已有实现或场景证据」，不表示 M9 或该行全部语义已完整产品化。**L177/L178/L179/L180/L181 未完成；`docs/roadmap.md:183` 未达成；M9 未完成。**
> 已被 task-467（A）推翻/取代：L177 已于 task-468 勾选；`docs/roadmap.md:183` 仍未达成。本节「L177 未完成」仅为 task-404 时点结论。

本审计为 docs-only：只落审计文档、取代指针与 `docs/compat-evidence/2026-12-03.md` 的 task-404 小节；未改 `src/**`、`spec/**`、`script/**`、`.github/**`、`assets/**`、`docs/compat-claims/**`。

## 审计基线

- 工作树：`C:\Users\ShiningRay\projects\ShiningRay\celerite`
- 基线提交：`HEAD == origin/main == 8c8b5f7cfcc7cf66f825838a9c8a895088a5f412`（`8c8b5f7`，task-403）
- `git fetch --prune` 后 `git rev-parse HEAD`、`git rev-parse origin/main` 同值，`git status -sb` 为 `## main...origin/main`，tracked 树干净；工作区仅历史未跟踪 `.tmp-*`、`docs/roadmap-gantt.*`、`script/roadmap-gantt.rb` 等。
- 判据：`docs/roadmap.md:5`（`[x]` 只表示已有实现或场景证据，不表示整个里程碑达到完整产品验收）；`docs/roadmap.md:176`（目标行）；`docs/roadmap.md:183`（M9 验收句，仍未达成）。
- 裁定依据：翰林院编修 hanlin-bianxiu-16，HEAD 8c8b5f7，裁定 A（可勾，附 D1–D6 强制披露）；口径对齐 task-394（勾 L161 附 10 条披露）与 task-384（勾 L165 附边界）。

## S1–S5 五子句对照

| 子句 | `docs/roadmap.md:176` 原文 | 当前实现与证据 | 判定 |
|---|---|---|---|
| S1 流式 SHA-256 | 下载时流式 SHA-256； | `src/celerite/downloader.cr:202-211` `stream_sha256_hex`：`:203` `Digest::SHA256.new`，`:204` `Bytes.new(64 * 1024)`，`:205` `File.open(path, "rb")`，`:206-208` 循环 `file.read`/`digest.update`，`:210` `digest.hexfinal`。调用点：`:169-177`（`verify` 内 `actual = stream_sha256_hex(temp_path)`）、`:193-196` `matching_checksum_hex`。语义证据见 `spec/downloader_spec.cr`（10 个 `it`，本轮未重跑，D6）。 | **已有实现、已验证（范围受 D1 限制）** |
| S2 Crystal 读容器解 metadata.gz | Crystal 读取 `.gem` 容器、解出 `metadata.gz`， | `src/celerite/gem_package.cr:32` `read_metadata`；`:37` 打开 `.gem`；`:53` `inspect_container` 结构扫描；`:67-73` L/x/g 扩展头 fail-closed 为 `corrupt_tar`；`:92-94` metadata size > limit → `metadata_too_large`；`:112-114` 缺 metadata → `missing_metadata`；`:116` `io.rewind`；`:123` `extract_metadata`；`:142` `decode_metadata`（gzip 解压，`:155-157` 超限 `metadata_too_large`）；`:167` 返回 `Status::Static` + yaml；`:193-195` `failure` 返回 `Fallback(code, detail)`；`:17` `record Fallback`。 | **已有实现、已验证（范围受 D4/D5 限制）** |
| S3 静态子集→一次不可变计划 | 对可证明静态的 gemspec YAML 子集生成一次不可变安装计划。 | `src/celerite/static_gemspec.cr:82` `parse`、`:101` `from_gem`；`:19-30` `Status/Fallback`；`:32-34` `MAX_DEPTH=8`/`MAX_ENTRIES=4096`/`MAX_NODES=100_000`；`:43-50` `ROOT_KEYS`；`:73-74`/`:650-652` fail-closed `fallback`/`fail`；`:90-96` rescue ParseFailure/YAML::ParseException/其它 → fallback；`:103-104` package fallback 透传；`:190-247` 拒 alias/anchor，边界检查 `:199-237`，未知事件 `:246`，root/tag 校验 `:250-255`；`:419-420`/`:445-453` 非空 `signing_key` → `unsupported_tag`。`src/celerite/install_plan.cr:38-39` `InstallPlan`、`SCHEMA_VERSION=3`；`:45-55`/`:77-97` 构造入参 `dup`、数组 getter 返回 `.dup`（executables/extensions/require_paths/dependencies/licenses），注释 `:3-16` 声明 copied in/out。接线：`src/celerite/installer.cr:230` `StaticGemspec.from_gem(gem_file, checksum: checksum)`、`:231` `@last_install_plan = static_plan.plan`。 | **已有实现、已验证（计划生成与不可变模型成立；消费受 D2 限制）** |
| S4 显式回退，不静默降级 | 动态 gemspec、非标准 Marshal 或安全敏感边界显式回退 Ruby，不静默降级。 | `src/celerite/gem_package.cr:17`/`:193-195` 结构/解码失败 → `Fallback`；`src/celerite/static_gemspec.cr:73-74`/`:90-96`/`:103-104`/`:650-652` 解析失败与 package fallback → `StaticGemspec` fallback。安装侧：`src/celerite/installer.cr:232` `metadata_yaml = static_plan.plan.try(&.metadata_yaml) if static_plan.status.static?`，`:259-262` 注释声明 Fallback 时 `metadata_yaml` 为 nil、桥照旧读包；`:264-267` 把 `metadata_yaml` 传给 `write_installed_spec`。桥侧：`assets/bridge/server.rb:1220-1228` 有 `payload["metadata_yaml"]` 时 `Gem::Specification.from_yaml(metadata_yaml)`，`rescue Exception` 置 nil，`:1228` `spec = Gem::Package.new(gem_path).spec if spec.nil?`。 | **已有实现、已验证（回退行为成立；信号暴露受 D3 限制）** |
| S5 “一次”语义 | 生成一次不可变安装计划。 | `src/celerite/installer.cr:230-231` 在单次安装流程中生成一次 `StaticGemspec`/`InstallPlan` 并赋给 `@last_install_plan`。L176 的“生成一次”修饰计划生成动作，不修饰同一 `.gem` 的所有物理读取次数；读包次数由 D4 单列。 | **字面成立（受 D4 范围限定）** |

## D1–D6 强制披露

1. **D1「下载时」实为下载完成后校验时。** SHA-256 校验本身是流式有界的（`src/celerite/downloader.cr:202-211`，64 KiB 缓冲），但下载写入仍整包入内存：`src/celerite/downloader.cr:245` `File.write(path, File.read(source))`（file: 源）、`:291` `File.write(path, response.body)`（HTTP）。`:198-201` 注释已自承「only this checksum step is memory-bounded. `download_to` still buffers the whole .gem ... hashing runs after the download.」本轮无 RSS/峰值内存实测。
2. **D2 计划本体几乎无消费者。** `src/celerite/installer.cr:232` 只用 `static_plan.plan.try(&.metadata_yaml)`；executables 仍取桥返回值 `:267` `executable_names = written.executables`；extensions/plugins/bin stub 仍走桥路径。`@last_install_plan`（`src/celerite/installer.cr:33` getter，`:45`/`:136`/`:192`/`:231` 赋值或置 nil）在 `src/` 内无读取调用点；`spec/m9_metadata_yaml_bridge_spec.cr:255`、`:297`、`:305` 有三处断言读取，属测试证据，不是生产消费。
3. **D3 Fallback 在安装层无对外信号。** `src/celerite/installer.cr` 不读取 `static_plan.fallback` 的 code/detail；fallback 原因不落安装日志、不进 stdout/JSON、不影响退出码。`StaticGemspec`/`GemPackage` 内部保留 fallback 记录，但对用户/调用方不可见。
4. **D4 同一 `.gem` 一次安装仍多次读。** Crystal 侧：`src/celerite/gem_package.cr:37`/`:116` 对同一包打开两趟（结构扫描 + rewind 后提取 metadata）；`src/celerite/installer.cr:257` `extract_payload(gem_file, gem_dir)` 再次解 data.tar.gz。桥/Ruby 侧：`assets/bridge/server.rb:1263` `op_generate_bin_stubs` 读包、`:1306`+`:1315` `op_generate_plugins` 读包、`:1367` `op_build_extension` 读包；升级/reinstall 路径 `src/celerite/installer.cr:216` → `:583-584` `read_spec` → `assets/bridge/server.rb:1153` `op_read_gem_spec` 再读包。bin stubs 仅在 gem 有 executables 时触发（`src/celerite/installer.cr:274`），plugins 无条件触发（`:320`），extension 仅在 `written.extensions` 非空时触发（`:297`）。`docs/roadmap.md:183`「常规 `.gem` 安装只需要一次元数据读取」未达成，归 L177/L183。
> 已被 task-467（A）推翻/取代：D4 旧读点清单中 `server.rb:1263` binstub、`:1306`/`:1315` plugins、`:1367` build_extension 三处已分别由 task-422/425/427 消除；`remove_installed` 属非安装主路径，未消。
5. **D5 覆盖收窄（均 fail-closed）。** `src/celerite/gem_package.cr:67-73` 对 tar typeflag `L`/`x`/`g` 直接 `corrupt_tar` fallback；`src/celerite/static_gemspec.cr:190-196` 拒绝 YAML alias/anchor；`:419-420`/`:445-453` `signing_key` 非空或带非 plain 标量 tag 即 `unsupported_tag` fallback。`MAX_DEPTH=8`/`MAX_ENTRIES=4096`/`MAX_NODES=100_000`（`:32-34`）及 root/tag/未知事件检查（`:246`/`:250-255`）同样收窄静态子集。超出子集不报错成功，而是显式回退 Ruby（S4）。
6. **D6 例数漂移，引用绿灯前须重跑。** 历史文档曾记 `spec/static_gemspec_spec.cr` 23 例、`spec/downloader_spec.cr` 9 例；当前文件实计 `static_gemspec_spec.cr` 27 例、`downloader_spec.cr` 10 例、`gem_package_spec.cr` 8 例（`Select-String '^\s*it "'`；其中 `gem_package_spec.cr` 有 1 例依赖被 `.gitignore` 忽略的 `pkg/*.gem`，干净 checkout 行为可能不同）。引用任一历史绿灯前须在目标环境重跑对应 spec。

## 结论句

L176 已按字面口径勾选；L177/L178/L179/L180/L181 未完成；`docs/roadmap.md:183` 未达成；M9 未完成。（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）
> 已被 task-467（A）推翻/取代：L177 已勾选（task-468）；L179/L180/L181 与 `:183` 仍未达成。

## 门禁

实跑原文（2026-12-04，工作树基于 `8c8b5f7`）：

- `git diff --unified=0 -- docs/roadmap.md`：只有 `@@ -176 +176 @@` 一个 hunk；删除行 `- [ ] 下载时流式 SHA-256；…`、新增行 `- [x] 下载时流式 SHA-256；…`，其后文字逐字一致。
- `ruby script/compat-claims-index --check` → `compat-claims: 304 claims, index up to date`，exit 0（ruby 4.0.6）。
- `git diff --check` → 无输出，exit 0。
- `crystal tool format --check src spec` → 无输出，exit 0（Crystal 1.22.1）；`git status --short` 无 `src/**`、`spec/**` 改动。

本轮改动范围：`docs/roadmap.md`、`docs/roadmap-evidence/` 下 6 个旧证据文件与本审计文件、`docs/compat-evidence/2026-12-03.md`；未改 `src/**`、`spec/**`、`script/**`、`.github/**`、`assets/**`、`docs/compat-claims/**`。
