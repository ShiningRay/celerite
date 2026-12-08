# M9 `docs/roadmap.md:183` 第④句 POSIX 权限/清理 spec 跨平台证据（task-650）

## 1. 背景与边界

`docs/roadmap.md:183` 第④句要求「安装文件内容/权限、运行结果和失败清理与参考一致」。此前：

- `spec/m9_payload_permissions_spec.cr:77-80` 在 Windows 上把整个 example 标为 `pending!`（Crystal Win32 `chmod` 只映射只读位，POSIX 权限位不可断言）；
- `spec/m9_posix_exec_mode_spec.cr:24-28` 在 Windows 上固定一条 `pending!`（exec 位不存在）；
- 没有任何 CI 腿专门跑这些 M9 spec：`ci.yml` 只在 ubuntu 上跑全量 `crystal spec`（隐式覆盖 Linux），Windows 侧无腿；`m9-bench.yml` 只跑 bench 合约。

本文件记录 task-650 新增的 Linux 容器实测与 GitHub Actions 双平台 CI 证据。取证对象是 5 个 spec 文件，**不是** M9 全量验收，也不覆盖 macOS。

产物提交：

- `d72a0de` `test(m9): run POSIX permission and cleanup specs in CI (task-650)`：新增 `.github/workflows/m9-specs.yml`。
- 本文件为 CI run 完成后的补记提交。任务的「唯一 commit」与「证据文档必须写明 CI run id」在禁止 `amend`/`force push` 的前提下不可同时满足：run id 只能在本提交触发 push 之后产生，故拆为 workflow 提交 + 证据提交两次；未改写已推送历史。

## 2. Linux 本地容器实测（无 `.upstream-specs`）

环境：

- 镜像 `crystal122-ruby33:verify507`，image id `839e3fbff119`（1.37 GB）；
- `Crystal 1.22.1 [23828b0a4] (2026-10-22)`、`ruby 3.3.8 (2025-04-09 revision b200bad6cd) [x86_64-linux-gnu]`、`gem 3.6.7`；
- 镜像内原本没有 Bundler 4.0.24，实测前执行 `gem install bundler -v 4.0.24`（装到 `/var/lib/gems/3.3.0/gems/bundler-4.0.24`）；
- 工作树来自 `git archive 1974384`（基线 HEAD），解包到容器挂载的 `/work`，因此**目录内不存在 `.upstream-specs`**（`Test-Path` 为 False）；
- 设置 `CELERITE_REFERENCE_BUNDLER_LIB=/var/lib/gems/3.3.0/gems/bundler-4.0.24/lib`，使 `m9_posix_exec_mode_spec.cr:44-52` 走已安装参考 Bundler，而不是 `.upstream-specs` 回退；
- `shards build` exit 0，`bin/celerite` 生成后逐文件执行 `crystal spec <file> --no-color`。

| spec | 实测摘要原文 | failures | pending |
| --- | --- | --- | --- |
| `spec/m9_payload_permissions_spec.cr` | `1 examples, 0 failures, 0 errors, 0 pending` | 0 | 0 |
| `spec/m9_install_failure_cleanup_spec.cr` | `13 examples, 0 failures, 0 errors, 0 pending` | 0 | 0 |
| `spec/m9_posix_exec_mode_spec.cr` | `9 examples, 0 failures, 0 errors, 0 pending` | 0 | 0 |
| `spec/m9_local_checksum_spec.cr` | `5 examples, 0 failures, 0 errors, 0 pending` | 0 | 0 |
| `spec/m9_payload_manifest_spec.cr` | `6 examples, 0 failures, 0 errors, 0 pending` | 0 | 0 |
| `spec/m9_install_worker_spec.cr`（未入 CI） | `11 examples, 0 failures, 0 errors, 1 pending` | 0 | 1 |

`m9_install_worker_spec.cr:389` 的 `pending! "invalid Windows file name is not portable" unless flag?(:windows)` 在 POSIX 上必然 pending，属 Windows 专属用例而非缺 ruby/平台分支失效；为满足「CI 所选 spec pending 必须为 0」的验收口径，该文件未加入新工作流。

关键 raw 结论：Linux 上四个必测 spec 与 `m9_payload_manifest_spec.cr` 全部 `1/13/9/5/6 examples, 0 failures, 0 pending`，且不依赖 `.upstream-specs`。

## 3. GitHub Actions 双平台 CI

工作流：`.github/workflows/m9-specs.yml`。

- 触发：`workflow_dispatch` + `push` 到 `main`，paths 限 `spec/m9_*.cr`、`src/**`、`shard.yml`、`.github/workflows/m9-specs.yml`。任务书写的是 `shards.yml`，仓库实际文件名为 `shard.yml`，按实际路径登记，否则该 path 永不命中。
- `permissions: contents: read`；matrix `os: [ubuntu-latest, windows-latest]` × `ruby: ["4.0"]`，`fail-fast: false`；
- 步骤：checkout → `crystal-lang/install-crystal@v1`（latest）→ `ruby/setup-ruby@v1` → `gem install bundler -v 4.0.24` → 记录 `crystal -v`/`ruby -v`/`gem -v`/`bundle -v` → 暴露 `CELERITE_REFERENCE_BUNDLER_LIB`（`gem contents bundler -v 4.0.24 --show-install-dir` 的 `lib`，避免网络 clone `.upstream-specs`）→ `shards build` → `./bin/celerite --version`（Windows 为 `bin/celerite.exe`）→ 每个 spec 单独一步 → `if: failure()` 打印 `bin/` 与 `.tmp*` 列表。无 `continue-on-error`，不跑全量 spec，不跑 bench。

Run：**`48188311551`**（event `push`，headSha `d72a0de9b9baae449ecccbb9c9401b2747ae0941`），overall `success`。

| job | conclusion | 关键步骤 |
| --- | --- | --- |
| `ubuntu-latest / Ruby 4.0` | `success` | 全部 spec 步骤 success；`celerite --version (Windows)` 按条件 skipped |
| `windows-latest / Ruby 4.0` | `success` | 全部 spec 步骤 success；`celerite --version (POSIX)` 按条件 skipped |

CI 实测计数（`gh run view 48188311551 --log` 解码后 grep `examples,`）：

| spec | ubuntu-latest | windows-latest |
| --- | --- | --- |
| `m9_payload_permissions_spec.cr` | `1 examples, 0 failures, 0 errors, 0 pending` | `1 examples, 0 failures, 0 errors, 1 pending` |
| `m9_install_failure_cleanup_spec.cr` | `13 examples, 0 failures, 0 errors, 0 pending` | `13 examples, 0 failures, 0 errors, 0 pending` |
| `m9_posix_exec_mode_spec.cr` | `9 examples, 0 failures, 0 errors, 0 pending` | `1 examples, 0 failures, 0 errors, 1 pending` |
| `m9_local_checksum_spec.cr` | `5 examples, 0 failures, 0 errors, 0 pending` | `5 examples, 0 failures, 0 errors, 0 pending` |
| `m9_payload_manifest_spec.cr` | `6 examples, 0 failures, 0 errors, 0 pending` | `6 examples, 0 failures, 0 errors, 0 pending` |

CI 工具链（日志原文）：`Crystal 1.22.3 [3462c0774] (2026-11-13)`、`Shards 0.20.0 [b2b98ca] (2025-12-19)`、`ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM`（ubuntu 为 `[x86_64-linux]`，Windows 为 `[x64-mingw-ucrt]`）。

## 4. Windows 仍 pending 的条目及原因

| 位置 | 平台原因 | 影响 |
| --- | --- | --- |
| `spec/m9_payload_permissions_spec.cr:78-80` | Crystal Win32 `chmod` 只映射只读位（`crystal/system/win32/file.cr:224-249`，见 pending 文案），0755/0644 在 Windows 上都表现为 0644，POSIX 权限位不可观测 | Windows 腿不断言 tar mode→磁盘权限；同一安装逻辑的 Linux 腿在 run 48188311551 与本地容器均为 0 pending 通过 |
| `spec/m9_posix_exec_mode_spec.cr:24-28` | Windows 无 POSIX executable bit；该文件注释声明 Windows exec 解析由 `m9_differential_exec_resolution_spec.cr` 覆盖（未在本任务复跑） | Windows 腿只登记 pending，不做 POSIX exec 断言 |

上述 pending 由 spec 内平台分支显式登记，未放宽断言、未加 `continue-on-error`。

## 5. 未验证项

- **macOS**：本工作流按任务限定只有 ubuntu/windows 两腿。仓库 `m9-bench.yml:1-6` 记录 macOS hosted runner 曾排队 15 分钟无 runner 分配（run `147717354661`）并取消，故 macOS 上这些 spec 的行为未验证。
- **Crystal 版本差**：本地容器为 1.22.1，CI `latest` 为 1.22.3；仅这两个补丁版本有证据。
- **Ruby 版本差**：本地容器 Ruby 3.3.8，CI Ruby 4.0.10；Windows CI 只跑 Ruby 4.0。
- **未跑全量/未跑 bench**：本工作流只跑上表 5 个文件；`m9_install_worker_spec.cr` 因 POSIX 侧固定 pending 未纳入；未跑 `crystal spec` 全量与 `script/bench_m9.rb`。
- **内容逐字节差分**：「安装文件内容与参考一致」不由这批 spec 单独证明（它们覆盖权限、失败清理、本地校验和、manifest 与 POSIX exec 语义），需结合其他 M9 证据文档阅读。

## 6. 新发现缺陷

本任务实测未发现产品缺陷。`m9_install_worker_spec.cr` 的 POSIX pending 属 spec 的平台专属用例设计，不是产品行为缺陷；未在本任务修改产品代码。

## 7. 结论

本证据只关闭 `docs/roadmap.md:183` 第④句的**一部分**：在 Linux（本地容器 + CI）与 Windows（CI）上，新增专用 CI 腿让 4 个必测 spec + `m9_payload_manifest_spec.cr` 的结果可复现，Linux 全绿 0 pending，Windows 除两条平台能力性 pending 外全绿。它**不等于 M9 验收通过**，不勾选任何 roadmap 行，也未修改 `docs/roadmap.md` 或 `docs/compat-claims/**`。

复现：

```bash
gh run view 48188311551 --json conclusion,jobs
gh run list --workflow m9-specs.yml --limit 3
```
