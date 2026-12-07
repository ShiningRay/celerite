# L65 · cooldown / 预发布 / yank 场景证据（task-594）

- 仓库：`C:\Users\ShiningRay\projects\ShiningRay\celerite`，基线 HEAD `348c1e5`（main）
- 裁定来源：hanlin-t593 只读复核，A-with-conditions（草案 `C:\Temp\t593-L65-reruling.md`，仓库外）
- 结论：L65 按该裁定条件勾选（`docs/roadmap.md:65`），**不表示 M2 验收通过**（`docs/roadmap.md:70` 仍「未完整通过」）
- 本笔为文档/claims 同步 + 一行 spec 注释修正，未改 `src/**`；未重跑 `.tmp-t591` 运行器

## 1. 三提交与判据 spec

| 提交 | 范围 | 判据 | 结果 |
| --- | --- | --- | --- |
| `c2e2104`（task-588） | `src/celerite/cli/commands.cr:3187`：`resolution.prerelease = (update || !update_names.empty?) && rest.includes?("--pre")`；`spec/m7_prerelease_resolution_spec.cr` | `lock --pre gating` 5 例（`spec/m7_prerelease_resolution_spec.cr:226-284`：无 `--update` 的 `--pre` 被忽略、无 `--pre` 的 lock 选稳定、`--pre`+`--update` 选预发布、`lock --pre` 保留锁内稳定版、保留锁内预发布） | 5 examples, 0 failures（`.tmp-t591/spec-new.out`，同批 4 examples 为 yank spec） |
| `83191b8`（task-589） | `src/celerite/resolution.cr:891`、`:900`、`:920-933`、`:1175-1191`（候选 `remote` 贯穿）；`spec/m7_cooldown_resolution_spec.cr` | `source-level cooldown` 5 例（`:216-283`：源级 30 天过滤+summary、config 覆盖、CLI 覆盖、源级 0=off、scoped 源优先于主源） | 见第 3 节；同 commit 的 spec 由 task-589 记录为全绿 |
| `348c1e5`（task-591） | 仅 `spec/m7_yank_resolution_spec.cr` + `spec/fixtures/gem-index-yank-scenario/*`（无 `src` 改动） | 4 例（`/info` 权威、`/info` 剔除回退、锁内 yanked install 无 unlock、`/versions` 剔除但 `/info` 仍含） | 4 examples, 0 failures（`.tmp-t591/spec-new.out`） |

`crystal spec spec/m7_yank_resolution_spec.cr` 为 C-cross-016 的判据；预发布/cooldown 两文件为 D1/D2 的判据。

## 2. 参考 vs celerite 三情形对照

测量方式：同一自造紧凑索引 fixture（`/versions` 含 `- 1.1.0`，`/info/yankme` 含 1.0.0/1.1.0）经 loopback WEBrick 提供；参考侧用 Ruby 4.0.6 + Bundler 4.0.24（`.upstream-specs/v4.0.24/bundler/lib`），celerite 用 `bin/celerite.exe`。运行器与产物在仓库外 `.tmp-t591/`（gitignored），下列 stdout/stderr 为原文摘录；端口逐次不同（参考 `58842`/`61626`，celerite `58863`）。

### (a) `/versions` 标记 yank，`/info` 仍列 1.1.0，带锁

- 双方 `lock` 均 exit 0，锁内均为 `yankme (1.1.0)`（`.tmp-t591/case-a/Gemfile.lock`、`.tmp-t591/cel-a/Gemfile.lock`）。
- 参考 stdout（`.tmp-t591/a_versions_yanked_info_has_1_1_0.stdout`）：

```
Writing lockfile to C:/Users/ShiningRay/projects/ShiningRay/celerite/.tmp-t591/case-a/Gemfile.lock
Fetching gem metadata from http://127.0.0.1:61626/.
Resolving dependencies...
```

- celerite stdout（`.tmp-t591/cel-a.run1.stdout`）同形（仅路径与端口不同）。结论：`/versions` 的 yank 行只影响 full view，解析读 `/info`，两侧一致。

### (b) `/info` 剔除 1.1.0，带锁

- 双方 `lock` 均 exit 0，回退选 `yankme (1.0.0)`（`.tmp-t591/case-b/Gemfile.lock`、`.tmp-t591/cel-b/Gemfile.lock`）。
- 参考 stdout：`.tmp-t591/b_versions_yanked_info_lacks_1_1_0.stdout`（`Writing lockfile ...` + `Fetching gem metadata ...` + `Resolving dependencies...`）；celerite 同形（`.tmp-t591/cel-b.run1.stdout`）。结论：`/info` 是版本可用性的权威视图，两侧一致。

### (c) 锁内 `yankme (1.1.0)`，`/info` 剔除 1.1.0，`install` 不 unlock

参考（`.tmp-t591/c.run1.stdout`、`.tmp-t591/c.run1.stderr`）：

```
Fetching gem metadata from http://127.0.0.1:58842/.
Resolving dependencies...
```

```
Your bundle is locked to yankme (1.1.0) from rubygems repository
http://127.0.0.1:58842/ or installed locally, but that version can no longer be
found in that source. That means either the author of yankme (1.1.0) has removed
it, or you no longer have access to that source. You'll need to update your
bundle to a version other than yankme (1.1.0) that hasn't been removed, or check
your credentials and access rights for rubygems repository
http://127.0.0.1:58842/ or installed locally, in order to install.
```

- 参考 exit 7，锁文件不变（`.tmp-t591/case-c/Gemfile.lock` 仍 `yankme (1.1.0)`）；同目录第二次运行仍重新取 metadata（`.tmp-t591/c.run2.stdout` 首行 `Fetching gem metadata ...`）。

celerite（`.tmp-t591/cel-c.run1.stdout`，stderr 空）：

```
Fetching gem metadata from http://127.0.0.1:58863/.
Resolving dependencies...
Fetching yankme 1.1.0
Installing yankme 1.1.0
Bundle complete! 1 Gemfile dependency, 1 gem now installed.
Bundled gems are installed into `./vendor/bundle`
```

- celerite exit 0；锁保持 `yankme (1.1.0)`（`.tmp-t591/cel-c/Gemfile.lock`）；安装树内有 `.tmp-t591/cel-c/vendor/bundle/ruby/4.0.0/gems/yankme-1.1.0`。
- 第二次运行（`.tmp-t591/cel-c.run2.stdout`）只有：

```
Bundle complete! 1 Gemfile dependency, 1 gem now installed.
Bundled gems are installed into `./vendor/bundle`
```

无 `Fetching gem metadata`/`Resolving`，即 0 次索引请求（fast path）。

判定：这是真实语义分歧（锁信任 + 跳过源可用性复核），登记为 `C-cross-016`（`docs/compat-claims/cross-cutting.md`，状态「已声明差异」）；不属于 `C-M8-1-019`（`docs/compat-claims/M8-batch-bridge.md:154-175`，只声明无变化 install 的零 Ruby 快路径与输出一致）。原 `spec/m7_yank_resolution_spec.cr:19-22` 指向 `M8-batch-bridge.md:225` 的注释已改为指向 `C-cross-016` 与本文件。

## 3. cooldown 三层优先级实测摘要

`spec/m7_cooldown_resolution_spec.cr` 全文 10 例；其中 `source-level cooldown` 5 例（`:216-283`）钉住：

1. Gemfile `source ... cooldown: 30` 把 30 天内的新版排除，锁落到旧版，并在共享 summary 里输出被跳过版本（剩余天数）；
2. `.bundle/config` 的 `BUNDLE_COOLDOWN` 覆盖 Gemfile 源级值；
3. CLI `cooldown_days` 覆盖 config 与源级（`--cooldown` 传入）；
4. 源级 `cooldown: 0` 视为关闭；
5. scoped 源（`with_two_cooldown_indexes`）按候选所属源取值，而非主源。

实现侧对应 `src/celerite/resolution.cr:900`（`@cooldown_days || @definition.config.cooldown_days || source_cooldown(remote)`）与 `:1175-1191`（`index_specs_from_remote` 把 `remote` 传进 `cooldown_excluded?`）。

残差：`:896-898` 仍 `return false if primary_remote.starts_with?("file:")`，按主远程而非候选源全局短路；未测「主源 `file:` + scoped 非 file 源」组合。

## 4. 未验证清单

- 2.7.2 profile 的 cooldown/预发布/yank 行为；
- POSIX 平台；
- CLI 端到端优先级（`outdated`/`install` 全命令面），当前只在 Resolution 层断言；
- `--pre --conservative`、`--patch --pre` 组合；
- 真实 rubygems.org 索引与 CDN；
- `.tmp-t589/reference-results.jsonl`、`.tmp-t589/reference-multisource-results.jsonl` 不存在、未入库；
- 本笔未重跑 `crystal spec`/`script/differential`/`.tmp-t591` 运行器；exit code 取自 task-591 运行器输出（未单独落盘），stdout/stderr 原文见 `.tmp-t591/`；
- engine/ABI 矩阵：`C-M7-1-015`/`C-M7-1-016` 已声明差异，未关闭。

## 5. 复跑

```sh
crystal spec spec/m7_prerelease_resolution_spec.cr spec/m7_cooldown_resolution_spec.cr spec/m7_yank_resolution_spec.cr
bash script/compat-claims-index --check
```

参考侧复现需本机 Bundler 4.0.24 参考库与 loopback WEBrick 夹具（运行器脚本为 `.tmp-t591/run_reference.rb`/`run_celerite.rb`，仓库外）。
