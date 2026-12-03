# M9 L176 流式 SHA-256 证据（task-389 落地，task-390 入账）

## 1. 结论

- task-389 已把 `.gem` 校验从整文件读入内存改为 64 KiB 分块流式 SHA-256：提交 `8de66a5fc38c7a701c2d59e661d88a2283963b5c`（`8de66a5`），父提交 `87735ab9afb8884e335dc6e77dec6c1bf6da7499`（`87735ab`）；`git show --numstat 8de66a5` = `16 1 src/celerite/downloader.cr`、`91 0 spec/downloader_spec.cr`，合共 2 文件 +107/−1。
- 校验语义不变：摘要与 `Digest::SHA256.hexdigest(File.read(path))` 同值（`src/celerite/downloader.cr:168-171` 注释；`spec/downloader_spec.cr:124`、`:131` 断言）；`ChecksumMismatchError` 仍 `status_code 37`（`src/celerite/downloader.cr:15-23`）。
- 大理寺卿 dalisi-qing-21 只读独立核验判 **PASS**：范围恰 2 文件、`git diff 87735ab 8de66a5 -- docs/roadmap.md assets .github script` 为空、`HEAD==origin/main==8de66a5`；独立复跑 `crystal spec spec/downloader_spec.cr` 得 `9 examples, 0 failures, 0 errors, 0 pending`；`crystal tool format --check src spec`、`shards build`、`git diff --check` 均 EXIT 0。
- `docs/roadmap.md:176` 整行**不可勾**，M9 仍 0/6（`docs/roadmap.md:176-181` 全为 `- [ ]`）。本轮只落该行第一句「下载时流式 SHA-256」；同行其余要求未实现，边界见 §6。

## 2. 提交与范围

- 基线：`HEAD=8de66a5fc38c7a701c2d59e661d88a2283963b5c`（`git rev-parse HEAD`）；`origin/main` 同值（`git rev-parse origin/main`）；施工前 `git status --porcelain --untracked-files=no` 为空。
- 提交：`8de66a5`，标题 `perf(downloader): stream SHA-256 instead of reading whole gem (task-389)`，时间 `2026-12-03 11:41:44 +0800`（`git show --format="%H %s" --stat 8de66a5`）。
- 范围：`git show --stat 8de66a5` 恰 2 文件；`git diff 87735ab 8de66a5 -- docs/roadmap.md assets .github script` 输出零行（EXIT 0）。
- 工具链：`Crystal 1.22.1 [23828b0a40] (2026-10-23)`，LLVM 23.1.3，target `x86_64-w64-windows-gnu`；`git 2.55.0.windows.3`；Windows 本机。跑 `crystal` 需 PATH 前置 `C:\msys64\usr\bin`，否则 OpenSSL 的 `pkg-config` 探测报 `Error: error executing command: sh -c ... 系统找不到指定的文件`。

## 3. 代码改动（`src/celerite/downloader.cr`）

- `:160-166` `verify`：`:164` 由 `Digest::SHA256.hexdigest(File.read(path))` 改为 `actual = stream_sha256_hex(path)`；`:161-162` 的归一化与 nil 短路、`:165` 的 `downcase` 比较未改。
- `:168-181` 新增私有 `stream_sha256_hex`：`:168-171` 注释声明 64 KiB 分块、峰值内存有界、摘要与整文件读取同值；`:173` `Digest::SHA256.new`；`:174` `Bytes.new(64 * 1024)`；`:175` `File.open(path, "rb")`；`:176-178` 循环 `while (read = file.read(buffer)) > 0` → `digest.update(buffer[0, read])`；`:180` `digest.hexfinal`。
- `:15-23` `ChecksumMismatchError < Error` 未改：`status_code` 仍返回 `37`（`:16-18`），`wrap?` 仍为 `true`（`:20-22`）。
- `:183-187` `normalize_checksum` 未改：仍委托 `Celerite::Checksum.normalize_hex(raw)`（`:186`）。
- `:209-217` `file:` 源分支未改：仍为 `FileURL.directory` + `File.expand_path` + `File.write(path, File.read(source))`；`fetch` 在 `:142` 对临时文件统一调用 `verify`，故 `file:` 源同样走流式校验。
- `:139` 临时文件名未改：`temp_path = "#{cache_path}.#{Process.pid}.tmp"`。
- 父提交对照（来源：task-390 本轮 `git show 87735ab:src/celerite/downloader.cr`）：第 164 行为 `actual = Digest::SHA256.hexdigest(File.read(path))`，即本次 diff 的删除行。

## 4. spec 覆盖（`spec/downloader_spec.cr`，+91/−0）

- 辅助 `:9-38`：`TASK389_TMP`（`:9`，仓库内 `.tmp-t389`）、空文件摘要常量（`:10`，`e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`）、`task389_index_root`（`:12-18`）、`task389_cleanup`（`:20-23`）、`task389_write_gem`（`:25-38`，64 KiB 块随机写入）。
- `:118-136` 大文件：`:121` 生成 `8 * 1024 * 1024 + 12_345` 字节；`:124` 期望值取 `Digest::SHA256.hexdigest(File.read(source))`；`:127` 以该值调用 `fetch`；`:130` 大小一致；`:131` 下载文件摘要与期望同值；`:132` 字节与源文件一致。
- `:138-159` 篡改：`:142-144` 先写期望内容再改写源文件；`:147-149` `expect_raises(Downloader::ChecksumMismatchError)`；`:150` `status_code == 37`；`:151-153` 消息精确等于 `SHA256 mismatch for tamper_probe-1.0: downloaded artifact does not match the compact index checksum`；`:154-155` `downloads` 下无 `*.gem`、无 `*.tmp` 残留。
- `:161-176` 空文件：`:165` 写 0 字节；`:168` 以空文件摘要常量调用 `fetch`；`:171` 大小 0；`:172` 摘要同值。
- 既有 6 例（`:42`、`:65`、`:79`、`:90`、`:100`、`:110`）未改：`git show --numstat 8de66a5` 对该文件记 `91 0`，为纯新增。

## 5. 独立核验（大理寺卿 dalisi-qing-21，只读）

- 范围核验：`git show --stat 8de66a5` 恰 2 文件；`git diff 87735ab 8de66a5 -- docs/roadmap.md assets .github script` 为空；`HEAD` 与 `origin/main` 均为 `8de66a5`。
- 复跑：`crystal spec spec/downloader_spec.cr` → `9 examples, 0 failures, 0 errors, 0 pending`。
- 门禁：`crystal tool format --check src spec` EXIT 0；`shards build` EXIT 0（仅既有 `src/celerite/cli/commands_install.cr:2159` 与 `:2222` 的 `File.executable?` deprecation）；`git diff --check` EXIT 0。
- 结论：**PASS**。
- 本任务执行者于 2026-12-03 在基线工作树复跑同一 spec，同样得 `9 examples, 0 failures, 0 errors, 0 pending`（EXIT 0，`Finished in 446.79 milliseconds`），与上述独立结论一致。

## 6. 边界与未验证

- 未跑全量 `crystal spec`；本结论只覆盖 `spec/downloader_spec.cr` 的 9 例，不能外推为整套 spec 绿。
- 未实测 RSS/峰值内存。「流式、峰值有界」仅由代码结构（`:173-180` 的单个 64 KiB `Bytes` 缓冲 + 循环）与 `:118-136` 的 8 MiB 用例间接支持，**没有内存测量证据**。
- **L176 远未完成**：`metadata.gz` 的 Crystal 解析未实现（`rg -n "metadata\.gz" src` 无命中）；静态 gemspec YAML 子集判定、不可变安装计划、动态 gemspec/非标准 Marshal 的显式 Ruby 回退均无实现证据。
- `src/celerite/installer.cr` 仍依赖 Ruby bridge：`@bridge.read_gem_spec`（`:434`）、`write_installed_spec`（`:222`）、`generate_bin_stubs`（`:229`）、`generate_plugins`（`:284`）、`build_extension`（`:262`）。
- 因此 `docs/roadmap.md:176` **不可勾**，M9 仍 0/6（`docs/roadmap.md:176-181` 全为 `- [ ]`）。
- 本任务未改 `docs/roadmap.md`、`src`、`spec`、`assets`、`.github`、`script`、`docs/compat-claims/*`；只写 `docs/compat-evidence/2026-12-03.md` 与本文件。

## 7. 门禁（task-390 实跑）

- `git diff --check` EXIT 0（无输出）；`crystal tool format --check src spec` EXIT 0（无输出）；`ruby script/compat-claims-index --check` = `compat-claims: 304 claims, index up to date`，EXIT 0；`git status --porcelain --untracked-files=no` 只含 `docs/compat-evidence/2026-12-03.md` 与 `docs/roadmap-evidence/M9-l176-streaming-sha256.md` 两项。
- 两文档均为 LF、无 CR，EOF 有换行并以「。」结尾。
