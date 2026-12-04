# M9 L178 安装失败清理与发布次序证据（task-403）

## 0. task-405 更正（2026-12-04）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- task-403 的 `clean_partial` 无版本概念（bin stub 与 plugins 只按 gem `name` 匹配），且 bin stub 在 `generate_plugins` 之前就已发布并覆盖旧文件；因此「0.9.0 已装、1.0.0 升级在 plugins 阶段失败」时，旧版本的 `bin/<exe>`、`bin/<exe>.bat`、`plugins/<name>_plugin.rb` 会被当成本次残留删除。§1「六类不留残留」、§5 bin 行、§10 第 1/2 条所述 `published_bin_stubs`/`published_plugins` 判断与 `remove_installed_bin_stub` 守卫均已被 task-405 取代。
- task-405 修法：bin stubs 改为等 gems/extensions/plugins/spec/cache 全部发布成功后才从临时目录迁入 `@install_root/bin`（`publish_bin_stubs`，迁移中途失败自行回滚）；plugins 在 `generate_plugins` 前快照本 gem 的 `_plugin{,.rb,.so}` 内容，失败时只删快照之外的新文件、按快照恢复被覆盖的旧文件；`clean_partial` 不再触碰 `bin/`。`remove_installed_bin_stub`/`bin_stub_owned_by?` 已删除。
- 证据与实测矩阵见 `docs/compat-evidence/2026-12-03.md` 的 `## task-405`；本节只加更正指针，§2–§10 原文保留为 task-403 历史记录。

## 1. 结论（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- task-403 把 `src/celerite/installer.cr` 的失败清理补全为「gems 目录、extensions 目录、spec、`cache/<full_name>.gem`、本 gem executables 的 bin stub（含 `.bat`）、`plugins/<name>_plugin{,.rb,.so}`」六类不留残留；同名但不属于本 gem 的 bin stub 与其它 gem 的 plugin 不动。（task-405 更正：该清理在升级场景会误删已装旧版本的 bin/plugin，见 §0）
- 发布次序对齐 RubyGems：`generate_plugins → spec → cache(last)`，bin 仍在 spec 前；cache 是最后一次 rename。（task-405 更正：bin 改为 cache 之后最后发布，见 §0）
- 成功路径用户可见结果不变：产物字节、最终布局、`install_file` 返回值、CLI 退出码与文案均未改；`installed?` 仍只看 spec + gems 目录。
- `docs/roadmap.md:176-181` 六行**均未改动、均未勾选**；L178 只落下「失败清理 + 发布次序」这一片，逐文件权限/大小检查、临时目录、原样 rename 的整体验收仍未完成。（已被 task-404 取代，见 `docs/roadmap-evidence/M9-l176-closure-audit.md`）

## 2. 基线与范围（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 基线：`HEAD == origin/main == 6221f23329aff286e8c8c99b93975c632e9989ab`（`6221f23`）；`git fetch` 后 `git rev-list --left-right --count HEAD...origin/main` 为 `0	0`，未执行 rebase；施工前 tracked 树干净（仅历史未跟踪 `.tmp-*`、`docs/roadmap-gantt.*`）。
- 提交：本文件与代码同一提交落地，message 为 `fix(m9): complete install failure cleanup and publish cache last (task-403)`；提交 SHA 见 `git log -1`（本文件写作时尚未提交，故不预填）。
- 范围（4 文件）：`src/celerite/installer.cr`、`spec/m9_install_failure_cleanup_spec.cr`（新增）、`docs/compat-evidence/2026-12-03.md`、本文件。未改 `docs/roadmap.md`、`docs/compat-claims/*`、`.github/*`、`assets/*`、`src/celerite/tar.cr`、`src/celerite/gem_package.cr`、`src/celerite/static_gemspec.cr`、`src/celerite/install_plan.cr`。
- 工具链：`Crystal 1.22.1 [23828b0a40] (2026-10-23)`，Windows 本机；跑 `crystal` 需 PATH 前置 `C:\msys64\usr\bin`。

## 3. 参考写序（RubyGems 4.0.x，本机 `C:\Ruby40-x64\lib\ruby\4.0.0\rubygems`）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- `installer.rb:280-293`：`extract_files → build_extensions → write_build_info_file → generate_bin → generate_plugins → write_spec → write_cache_file`，**cache 最后**。
- `installer_uninstaller_utils.rb:7-22`：插件落盘名 `File.join(plugins_dir, "#{spec.name}_plugin#{File.extname(plugin)}")`，内容为 `require_relative '<相对 plugins 目录的路径>'`；`:24-25` 卸载按 `Gem.plugin_suffix_pattern` 删除，该常量为 `_plugin{,.rb,.so}`。实跑探针确认：gem `foo` + `lib/rubygems_plugin.rb` → `plugins/foo_plugin.rb`。
- `installer.rb` `app_script_text`：bin stub 含 `# The application '<gem>' is installed as part of a gem` 与 `Gem.activate_and_load_bin_path('<gem>', '<exe>', version)`；Windows `.bat` 只有 `@ECHO OFF` / `@ruby.exe "%~dpn0" %*`，无 gem 标记。

## 4. 代码改动（`src/celerite/installer.cr`，`1 file changed, 143 insertions(+), 40 deletions(-)`）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 修前（`6221f23`）：`install_file` 先发布 cache（`:280-282`），再 gems 目录（`:283`）、扩展构建（`:286-302`）、spec（`:304-306`）、bin（`:307-312`），`generate_plugins` 最后（`:317-322`）；`rescue InstallError`（`:325-338`）只删 spec 与 cache；通用 `rescue`（`:339-343`）走 `clean_partial(name, version, platform, full_name)`（`:414-419`），只删 gems/extensions/spec。
- 修后：
  - `:227` `install_file`；`begin` 前声明 `executable_names = [] of String`、`published_bin_stubs = [] of String`、`published_plugins = false`（供 rescue 判断「已发布」与「仅在临时目录」）。
  - `:262` `written = Bridge::WrittenSpec.from_json(@bridge.write_installed_spec(gem_file, spec_destination, gem_dir, metadata_yaml: metadata_yaml).to_json)`；`:267` `executable_names = written.executables`。
  - `:271-277` `generate_bin_stubs(gem_file, bin_dir, final_gem_dir)` 写入临时 bin；失败抛 `Error.new("bin stub generation failed for #{full_name}: …")`。
  - `:287-289` 建目标子目录；`:293-294` 清空并 `File.rename(gem_dir, final_gem_dir)` 发布 gems 目录。
  - `:297-313` 扩展构建；`:310` 失败 `raise InstallError.new(extension_failure_message(...))`。
  - `:320-326` `generate_plugins(gem_file, @install_root, final_gem_dir)`；error 信封 → `Error.new("plugin generation failed for #{full_name}: …")`；成功后 `published_plugins = true`。
  - `:333-341` bin 迁移：`Dir.children(bin_dir)` → 删同名目标文件 → `File.rename` → `published_bin_stubs << child`。
  - `:343-345` spec 落地；`:350-352` cache **最后**落地。
  - `:355-362` `rescue ex : InstallError`：`clean_partial(name, full_name, executables: executable_names, keep_gem_dir: true)` 后重抛。
  - `:363-388` 通用 `rescue ex`：已发布过 bin/plugins 时逐项删除（gems、extensions、spec、cache、`published_bin_stubs` 内每个 stub、`plugins/<name>_plugin{,.rb,.so}`），否则整份 `clean_partial`；`:390` `ensure FileUtils.rm_rf(work)`。
  - `:468-488` `private def clean_partial(name : String, full_name : String, executables : Array(String) = [] of String, keep_gem_dir : Bool = false) : Nil`。
  - `:496-515` `remove_installed_bin_stub(bindir, executable, name)`；`:517-522` `bin_stub_owned_by?(content, name)`：标记为 `Gem.activate_and_load_bin_path('<name>',`、`'<name>",`、`The application '<name>' is installed as part of a gem`（单双引号两式）；内容不匹配则不删，读失败一律不删；`.bat` 只在脚本被删或脚本不存在时一并删。
  - `:98-103` `installed?` 未改（spec + gems 目录）；`:209-225` `remove_installed` 未改。

## 5. 与参考写序的对齐情况（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

| 步骤 | RubyGems | 本实现（修后） | 说明 |
| --- | --- | --- | --- |
| gems 目录 | `extract_files` | `:294` rename | 一致（先落地，插件 `require_relative` 指向最终路径） |
| 扩展构建 | `build_extensions` | `:297-313` | 一致 |
| build_info | `write_build_info_file` | 无 | 本仓不写 build_info，不伪造该产物 |
| bin | `generate_bin` | `:271-277` 生成 + `:333-341` 迁移 | 生成先于 plugins；迁移推迟到 plugins 成功后，仅为失败零残留（task-405 起迁移再推迟到 cache 之后，见 §0） |
| plugins | `generate_plugins` | `:320-326` | 一致 |
| spec | `write_spec` | `:343-345` | 一致（在 plugins 之后） |
| cache | `write_cache_file`（最后） | `:350-352`（最后） | 一致 |

## 6. 失败残留矩阵（实测）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

同一份 `spec/m9_install_failure_cleanup_spec.cr`（6 例）在 `git worktree add --detach C:\Temp\celerite-t403-before 6221f23` 的修前树与当前树各跑一次，`M9C_DUMP_RESIDUE=<file>` 落盘；修前树把同一 spec 复制进去跑，跑完 `git worktree remove --force`。

| 场景 | 修前 `6221f23` | 修后（本提交） |
| --- | --- | --- |
| 插件生成失败（未写出插件） | `gems=false spec=false cache=true bin=true plugins=false` | 五列全 false |
| 插件生成失败（已写出插件后报错） | `gems=false spec=false cache=true bin=true plugins=true` | 五列全 false |
| bin stub 生成失败（发布前） | 五列全 false | 五列全 false |
| 扩展编译失败（`InstallError`） | `gems=true`、其余 false（gems 保留待检查） | 同左 |
| 成功路径 `generate_plugins` 时点 | `spec=true cache=true` | `spec=false cache=false` |

修前树实跑：`6 examples, 4 failures`（失败即上表加粗项与发布序断言）；当前树：`6 examples, 0 failures, 0 errors, 0 pending`。

## 7. spec 覆盖（`spec/m9_install_failure_cleanup_spec.cr`，新增，6 例）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 辅助：`m9c_write_gem`（合成 `.gem`：`metadata.gz` + `data.tar.gz`，含 `bin/tool`、`lib/<name>.rb`、`lib/rubygems_plugin.rb`，扩展例另含 `ext/extconf.rb`）、`m9c_write_bridge`（本地 Ruby fake bridge，回报与真实 bridge 同形的 `{"error" => …, "backtrace" => …}` 信封）、`m9c_with_client`、`m9c_residue`（五列 + 可选 `M9C_DUMP_RESIDUE` 落盘）。
- 例 1：`generate_plugins` 注错 → 五列全 false，`installed?` false。
- 例 2：`CELERITE_TEST_PARTIAL_PLUGINS` 先写 `plugins/<name>_plugin.rb` 再报错 → 五列全 false（覆盖「已落盘插件必须被删」）。
- 例 3：`generate_bin_stubs` 注错（发布前）→ 五列全 false，`installed?` false。
- 例 4：`build_extension` 报错 → 抛 `Celerite::InstallError`，gems 保留、其余 false，`installed?` false。
- 例 5：预置同名不同内容的 `bin/tool`+`tool.bat` 与 `plugins/other_plugin.rb`，`generate_plugins` 注错 → 三者均保留（只删本 gem 拥有的产物）。
- 例 6：成功路径 → cache/spec/plugins/bin 全在、`installed?` true，顺序日志 `generate_plugins spec=false cache=false`。

## 8. 门禁（实跑，2026-12-04；PATH 前置 `C:\msys64\usr\bin`，命令经 `bash -c` 执行以获得干净输出）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

```text
$ crystal tool format --check src spec
（无输出，EXIT 0）

$ shards build
I: Dependencies are satisfied
I: Building: celerite
（EXIT 0；仅既有 2 条 File.executable? deprecation warning，位于 src/celerite/cli/commands_install.cr:2159、:2222）

$ crystal spec spec/m9_install_failure_cleanup_spec.cr
......

Finished in 3.77 seconds
6 examples, 0 failures, 0 errors, 0 pending

$ crystal spec spec/m7_install_failure_spec.cr
.....

Finished in 8.76 seconds
5 examples, 0 failures, 0 errors, 0 pending

$ crystal spec spec/tar_streaming_spec.cr spec/payload_destination_spec.cr spec/m9_payload_permissions_spec.cr spec/static_gemspec_spec.cr spec/m9_metadata_yaml_bridge_spec.cr
..............................*................................

Pending:
  task-402 payload permissions aligns extracted payload permissions with the tar mode on POSIX

Finished in 2.77 seconds
63 examples, 0 failures, 0 errors, 1 pending

$ ruby script/compat-claims-index --check
compat-claims: 304 claims, index up to date

$ git diff --check
（无输出，EXIT 0）
```

## 9. 成功路径未变的证据（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- bin stub 内容与目标 gem 路径无关：`assets/bridge/server.rb:1277-1295` 的 `op_generate_bin_stubs` 只把 `payload["gem_dir"]` 用于 `spec.full_gem_path`，stub 字节来自 RubyGems `app_script_text`；把生成时传入的路径从 cache 包改为最终 gems 目录不改变字节。
- 成功后最终布局不变：`gems/<full_name>`、`specifications/<full_name>.gemspec`、`cache/<full_name>.gem`、`bin/<exe>`（含 `.bat`）、`plugins/<name>_plugin.rb`；例 6 逐项断言存在且 `installed?` 为 true。
- 退出码与文案未改：`install_file` 仍返回 `true`；扩展失败仍抛 `Celerite::InstallError`，`spec/m7_install_failure_spec.cr` 5 例全绿，含 exit 5 与「Gem files will remain installed … for inspection.」原文断言。
- `installed?`（`:98-103`）与 `remove_installed`（`:209-225`）未改。

## 10. 边界与未验证（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 插件已发布、spec/cache 落地前的**本地** rename 失败路径（目标路径被目录占位等）**已由 task-407 覆盖**：bin 改为最后发布后，该路径收敛为 `publish_bin_stubs` 的迁移中途失败；`spec/m9_install_upgrade_failure_preserves_old_spec.cr` 的 task-407 用例（4 executable，末位 `bin/zeta.bat` 预置为目录）实测抛 `File::AccessDeniedError`，断言 `bin/` 全量快照（含 0.9.0 旧文件字节）与失败前逐键相等、无 gems/spec/cache 残留、plugin 快照恢复；负控为同夹具无冲突时 4 stub + 4 `.bat` 全部发布。证据见 `docs/compat-evidence/2026-12-03.md` 的 `## task-407`。（原表述「未造端到端用例」此前已被 task-405 取代一次：标记已删除、bin 改为最后发布，见 §0）
- `remove_installed_bin_stub` 的「读内容失败则跳过」分支（权限拒绝）未实测。（该方法已被 task-405 删除；plugin 快照的「读失败则不动」分支同样未实测，见 §0）
- 插件删除只实测 `.rb`（fake bridge 只写 `.rb`），`.so` 与无后缀分支未实测。
- 未在原生 POSIX 主机/CI 复跑；未跑全量 `crystal spec`；本结论只覆盖上述 6 + 5 + 63 例与七道门禁。
- `clean_partial` 会删除 `cache/<full_name>.gem`：若此前已有成功安装的 cache 而本次重装失败，cache 会被清掉（spec 也随失败删除，`installed?` 为 false，语义自洽）；未构造「先成功、后失败、再安装」的三段用例。
- 声明：`docs/roadmap.md:176-181` 一行未勾，`git diff --exit-code -- docs/roadmap.md` 为空。（已被 task-404 取代，见 `docs/roadmap-evidence/M9-l176-closure-audit.md`）

## 11. task-406 追加：`.gem` payload 大小上限（2026-12-04）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 结论：`src/celerite/installer.cr#extract_payload` 在逐文件写盘前检查单文件声明大小（`MAX_PAYLOAD_ENTRY_BYTES = 1_i64 << 30`，1 GiB），并在每次普通文件写盘后按**实际写入字节**累计检查总量（`MAX_PAYLOAD_TOTAL_BYTES = 4_i64 << 30`，4 GiB）；任一越限抛 `InstallError`（exit 5）。目录条目不计入总量。
- 参考对比：RubyGems 4.0.16 只通过 `limit_read` 约束 metadata(10 MiB, `rubygems/package.rb:541-548`)、checksums(10 MiB, `:580`)、signatures(1 MiB, `:689`)；`extract_tar_gz`（`:745-754`）以 `IO.copy_stream` 复制 `entry.size` 字节，无逐文件/总量 payload 上限。本切片是 celerite 主动加固（roadmap L178「逐文件大小检查」），比参考更严；已在 `extract_payload` 文档注释与 `docs/compat-evidence/2026-12-03.md` 的 `## task-406` 披露。
- 覆盖：`CELERITE_MAX_PAYLOAD_ENTRY_BYTES` / `CELERITE_MAX_PAYLOAD_TOTAL_BYTES`（十进制字节）可覆盖；空/负数/不可解析值回落编译默认，不抛错。
- 边界：比较为严格 `>`，恰好等于上限通过；超出一字节失败。入口前检查避免为超限条目创建父目录；失败由既有 `install_file` 清理兜底（`rescue InstallError` + `ensure FileUtils.rm_rf(work)`），安装根不留 gems/spec/cache 残留。
- 证据：`spec/m9_payload_size_limit_spec.cr` 7 例；门禁与边界/退出码实测见 `docs/compat-evidence/2026-12-03.md` 的 `## task-406`。L178 仍未整体勾选。

## 12. task-407 追加：publish 回滚回归用例（2026-12-04）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- §10 的「本地 rename 失败路径未造端到端用例」一条已由 task-407 关闭（该行已就地改写并保留两次取代指针）：`spec/m9_install_upgrade_failure_preserves_old_spec.cr` 新增 2 例，复用该文件既有 fake bridge 与合成 `.gem` 辅助（未新建文件，理由见 `## task-407` 的落点选择）。
- 用例 A：4 executable 的 1.0.0 gem + 预置 0.9.0 三份旧 bin 文件 + 末位目标 `bin/zeta.bat` 预置为目录 → `publish_bin_stubs`（`src/celerite/installer.cr:533-557`）第 8 次 rename 抛 `File::AccessDeniedError`；断言 `bin/` 递归全量快照（`<size>:<sha256>` + 目录项）与失败前逐键相等、旧 plugin 字节恢复、gems/spec/cache 无 1.0.0 残留、`installed?` 仍 0.9.0。用例 B 为负控（同夹具无冲突 → 4 stub + 4 `.bat` 全部发布），证明 A 的失败不是夹具自坏。
- 仍未覆盖：plugins 的 `.so`/无后缀分支、plugin 快照读失败分支、首个 rename 即失败的退化分支、POSIX 主机复跑。`docs/roadmap.md` 一行未改、未勾。

## 13. task-408 追加：畸形 tar size fail-closed 与 drain 不遮盖原始异常（2026-12-04）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 结论：`src/celerite/tar.cr` 两处收紧，均在 `ca4fd09` 上实测复现后修复。① `parse_size`（`:228-253`）改为 `Bytes` 输入、fail-closed：只接受八进制数字 + NUL/空格 padding；base-256（首字节高位置位）→ `Tar::Error "unsupported base-256 size field: <repr>"`，非法字符/`-1`/零数字 → `Tar::Error "invalid octal size field: <repr>"`，不再有 `|| 0_i64` 回落。② 流式 `each_entry_common`（`:143-165`）从 `ensure reader.drain` 改为显式 `begin/rescue ex`：块抛错时先 best-effort drain/padding（二次失败吞掉），再 `raise ex`，故 payload 越限的 `InstallError` 不再被 `Tar::Error` 覆盖；正常退出路径仍让 drain 的 `Tar::Error` 上抛。
- 退出码：超限条目 + 剩余数据不足的夹具在旧代码走 `Tar::Error` → CLI exit 1；修复后最终异常 `Celerite::InstallError`（`status_code` 5）→ CLI **exit 5**。超限且剩余数据足够的既有路径仍 exit 5；正常退出但条目截断仍 `Tar::Error`/exit 1。
- 调试消息（实测，`String#inspect` 转义）：`invalid octal size field: "xxxxxxxxxxx\u0000"`、`invalid octal size field: "-1\u0000…"`、`unsupported base-256 size field: "\x80\u0000…\u0001"`。
- 测试：新增 `spec/tar_size_field_spec.cr` 8 例（两条读取路径的畸形字段负例、合法 octal/空格 padding 正例、遮盖回归、正常退出截断仍 `Tar::Error`、端到端 install `status_code == 5`、CLI exit 5）。红/绿：在 `5e8d4ec` 的干净 worktree 跑新 spec = `8 examples, 6 failures`（遮盖两例 `Expected #<Celerite::Tar::Error:truncated tar entry (expected 4096 unread bytes, got 1024)> ... to be a Celerite::InstallError`，CLI 例 `Expected: 5 got: 1`）；修复后 `8 examples, 0 failures`。`spec/tar_streaming_spec.cr` 13 例、10 文件回归 91 例（1 pending）全绿。证据与完整门禁见 `docs/compat-evidence/2026-12-03.md` 的 `## task-408`。
- 计数口径：task-406 的「81 例」在主工作树实测成立；`5e8d4ec` 干净 worktree 同命令为 80 例，差 1 例来自 `spec/gem_package_spec.cr:87` 对 `pkg/celerite-0.1.0-x64-mingw-ucrt.gem` 存在性的条件样例。`payload_limit`/`extract_payload` 实测起点 `src/celerite/installer.cr:662`/`:678`，task-406 节引用无漂移。
- 仍未覆盖/仍容忍：正常退出路径 drain 截断仍抛 `Tar::Error`；块抛错 + drain 也截断时流位置未对齐；未跑 1 GiB 真实 payload、原生 POSIX/CI、全量 `crystal spec`；base-256 由「当 0 接受」改为硬拒（GNU base-256 tarball 现在安装失败，RubyGems 自产 octal gem 不受影响）。L178 仍未整体勾选，`docs/roadmap.md` 一行未改。

## 14. task-409 追加：下载/校验/解包的有界 Fiber worker（2026-12-04）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 结论：`src/celerite/installer.cr` 的 `install_file` 拆成 `stage_install`（`:324`，下载后校验 + 解包到 `<install_root>/.celerite-install-*`）与 `publish_install`（`:389`，原发布段逐行搬移，顺序不变），新增 `StagedInstall`（`:279-311`）与 `stage_gem`（`:195`，保留「已装且非 force 返回 nil」「`@no_install` 只 cache」）；新增 `src/celerite/install_worker.cr`（`InstallWorker#run`，bound 个 worker Fiber + 按提交索引的结果槽，`results` 为提交序可发布前缀、`produced` 为池实际产出的全部结果，首例失败取消余项）；`src/celerite/cli/commands_install.cr:771-878` 的安装主循环统一走该池，`jobs = config["jobs"]`（nil 或 <1 → 1）。发布（gem dir → 扩展构建 `:434-435` → plugins → spec → cache → bin）仍在调用 Fiber 上按提交顺序单线程执行，stdout 由既有 `install_events` 缓冲按提交序 flush，故 N>1 不重排、worker 前缀仍恒 `0`（`:1104-1107` 的陈旧注释已就地更正）。
- 并发前置修复：`src/celerite/downloader.cr:89-158` 的单飞行由「一个共享 Channel 只 send 一次」改为「每个等待者一个 Channel + owner 完成后在 mutex 内广播 outcome」，N 个 Fiber 并发请求同一 gem 得到同一结果且只下载一次（修复前第二个等待者永久阻塞）。
- 等价性实测：同一临时目录、同一 `vendor/cache`（`install --local`，3 个合成 gem）分别以默认 jobs（→1）与 `BUNDLE_JOBS=4`（`config["jobs"]=4`）安装，退出码均 0，stdout/stderr 逐字节相同，`bundle/ruby/4.0.0` 下 18 个文件的 `path → sha256` 全等（`TREES_EQUAL=True`）。失败注入（`CELERITE_MAX_PAYLOAD_ENTRY_BYTES=100` + beta payload 超限）两种 bound 均 `code=5`、stderr 相同、安装树为空。残留断言在 task-409 当时用默认 `Dir.glob("**/.celerite-install-*")`，对点目录恒空（假绿）；task-411 改 `match: File::MatchOptions::All` 后复跑确认无 `.celerite-install-*` 残留，并加负对照用例把该假绿钉住。
- 明确不做：解包后的发布阶段仍串行；扩展构建与 `build.<gem>`/target-rbconfig 传递不变；`gem_file` 直装路径、PATH/GIT/Plugin 源安装不变。
- 测试：新增 `spec/m9_install_worker_spec.cr` 9 例（池 contract 4、上界解析 1、单飞行 1、CLI parity 1、失败注入 1、残留检测负对照 1）；`spec/downloader_spec.cr` 10 例未改且全绿；11 文件回归 102 例 0 失败 1 pending（task-402 POSIX-only）。完整门禁原文与未验证项见 `docs/compat-evidence/2026-12-03.md` 的 `## task-409`。
- 边界：未跑原生 POSIX/CI、全量 `crystal spec`、真实网络并发、N=2/8、纯 Ruby + 原生 gem 混合 + N>1；共享 `Downloader` 的 `@redirect_count` 仍非 Fiber 局部（只影响重定向上限判定）。L178 仍未整体勾选，`docs/roadmap.md` 一行未改、未勾。

## 15. task-410 追加：pristine 删 bin stub 前先判所有权（2026-12-04）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 缺陷：`src/celerite/installer.cr:257-273`（修前）的 `remove_installed` 无条件删 `bin/<exe>` 与 `bin/<exe>.bat`。两个 gem 可声明同名 executable，后装者覆盖 stub；此时 `bundle pristine` 的重装前清理会删掉别人的 launcher，属真实数据破坏。
- 修法：新增 `bin_stub_owned_by?`（`src/celerite/installer.cr:295-301`）：文件不存在 → `true`；内容含 `activate_and_load_bin_path('<gem>', '<exe>'` 或 `activate_bin_path('<gem>', '<exe>'` → `true`；否则 `false`。`remove_installed` 在 `:274` 加 `next unless bin_stub_owned_by?(...)`，stub 与 `.bat` 同判（`.bat` 无 marker）；gems/extensions/spec 仍无条件按 `full_name` 删；`install`/`stage_install`/`publish_install`/`clean_partial`/`StagedInstall` 未改。
- 实测 marker（RubyGems 4.0.16，547 字节 stub，SHA-256 `40a90f9f5c498c340cf4fc0f4957f9691a43eaf817d7e49b95fe59023643e0a2`）：两条激活调用里带 gem 名与 exe 名；版本只在运行时由 `_x.y.z_` 参数覆盖，stub 内无版本字面量，故版本不参与判定。`.bat`（34 字节，SHA-256 `6a5130867fc9a2bccf55479c86385baea9498ba0c7a5f3496c6dfe6555bf4696`）不含 marker，随无后缀 stub 同判。
- 测试：新增 `spec/m9_remove_installed_ownership_spec.cr` 4 例（正例删除；他 gem 同名 stub+`.bat` 保留且逐字节不变；用户自建同名脚本保留；`gem_file=nil` 不碰 `bin/`）。修前红：`4 examples, 2 failures`；修后绿：`4 examples, 0 failures`。
- 门禁：`crystal tool format --check src spec`、`shards build`、新 spec、4 文件回归 `23 examples, 0 failures`、`ruby script/compat-claims-index --check`（304 claims）、`git diff --check` 全绿。
- 未验证：RubyGems 4.0.24 渲染、旧式 `Gem.bin_path` launcher、符号链接 `bin/`、POSIX/CI 实跑。完整 before/after 与门禁原文见 `docs/compat-evidence/2026-12-03.md` 的 `## task-410`。L178 仍未整体勾选，`docs/roadmap.md` 一行未改、未勾。

## 16. task-411 追加：worker 失败后丢弃全部已产出 staged 安装，修正常空残留断言（2026-12-04）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 缺陷（R1，产品）：task-409 的 `InstallWorker#run` 只回传「可发布前缀」，`src/celerite/cli/commands_install.cr:855` 也只 discard 该前缀。第一个失败之后仍在飞并成功 staged 的项不在前缀里，其 `<install_root>/.celerite-install-*` 工作目录无人清理。池级复核（bound=3，idx0 成功、idx1 抛错、idx2 在飞成功）：修前 `results=1 produced=2 discarded=1 OLD_LEFTOVER=1`；修后 `discarded=2 NEW_LEFTOVER=0`。
- 修法：`Outcome` 增加 `produced`（池实际产出的全部结果，按提交序；`src/celerite/install_worker.cr:20-28`），收尾先 `slots.each(&.close)`（`:94`）再按索引收集，`produced << value` 恒收集、`prefix << value if prefix_open`（`:97-109`）；失败分支改为 `outcome.produced.each { ... discard }`（`commands_install.cr:855`）；成功路径把尚未 publish 的 staged 收进 `staged_left`（`:864`），用 `ensure` 兜底 discard（`:891`），publish 成功后从集合移除（`:880`）。
- 缺陷（R2，测试假绿）：task-409 的残留断言 `Dir.glob("**/.celerite-install-*")` 在 Crystal 1.22.1 下默认 `match_hidden: false`，看不见点目录，断言恒空。修前探针：`plain=[] hidden=[...] all=[...]`。改为 `Dir.glob(..., match: File::MatchOptions::All)`，并新增负对照用例（造 `.celerite-install-123-456`，断言默认 glob 为空、`match: All` 找到 1 条）。
- CLI 级实测：3 gem、`BUNDLE_JOBS=4`、第 2 个 gem payload 超限 → `code=5`，stderr 与 task-409 相同，`residue_plain=0 residue_all=0`。该夹具里第 3 个 gem 在失败落定前未产出 staged 结果（取消后 worker 跳过），故修前/修后 CLI 级都无残留；泄漏由池级探针与新增 spec 用例复现。
- 测试：`spec/m9_install_worker_spec.cr` 9 例（新增「bound=3 第 2 项失败后第 3 项在飞成功 → `results == [0]`、`produced == [0, 2]`」与残留检测负对照）。
- 门禁：`crystal tool format --check src spec`、`shards build`（仅 2 条既有 `File.executable?` 弃用警告）、`spec/m9_install_worker_spec.cr` 9 例 0 失败、`spec/downloader_spec.cr` 10 例 0 失败、11 文件回归 102 例 0 失败 1 pending（task-402 POSIX-only）、`ruby script/compat-claims-index --check`（304 claims）、`git diff --check` 全绿。
- 不做：不把被跳过项重新排队、不改发布顺序、不改 `downloader.cr` 与 `installer.cr` 的既有语义。完整 before/after 见 `docs/compat-evidence/2026-12-03.md` 的 `## task-411`。L178 仍未整体勾选，`docs/roadmap.md` 一行未改、未勾。

## 17. task-412 追加：stub 缺失时不再误删他 gem 的 `.bat`（2026-12-04）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 缺陷：`src/celerite/installer.cr:295-301`（修前）的 `bin_stub_owned_by?` 在无后缀 stub 不存在时返回 `true`，`remove_installed` 随即无条件删同名 `.bat`。另一个 gem 拥有该 executable（或 stub 被外部删失）而 `.bat` 仍在时，pristine 会误删 foreign `.bat`；dalisi-qing-39 对 task-410 的 `e36daf0` 判 FAIL 并实测复现（`probetool.bat` sha `6a5130867fc9a2bccf55479c86385baea9498ba0c7a5f3496c6dfe6555bf4696` 被删）。
- 修法：`bin_stub_owned_by? : Bool` 改为三态 `private enum BinStubOwnership`（`Owned`/`Foreign`/`Missing`，`installer.cr:293-302`）+ `bin_stub_ownership`（`:308-318`）；`remove_installed` 仅在 `Owned` 时删 stub 与 `.bat`（`:276-279`），`Missing`/`Foreign` 都不删 `.bat`，gems/extensions/spec 仍无条件删。
- 测试：`spec/m9_remove_installed_ownership_spec.cr` 由 4 例增至 6 例（既有断言未改）。case5（`:316`）：stub 缺失 + foreign `.bat` → `.bat` 保留、sha 不变；修前实测 `BEFORE=6a513086...` / `AFTER=ABSENT`（`6 examples, 2 failures`），修后 `BEFORE=AFTER=6a513086...`（`6 examples, 0 failures`）。case6（`:347`）：stub 缺失 + 本 gem `.bat` 残留 → 保留（`.bat` 无 marker，孤立 `.bat` 一律不删，注释说明）。
- 门禁：`crystal tool format --check src spec` EXIT 0、`shards build` EXIT 0（仅 2 条既有 `File.executable?` 弃用警告，`commands_install.cr:2205/:2268`）、新 spec `6 examples, 0 failures`、4 文件回归 `25 examples, 0 failures`（task-411 新增 2 例）、`ruby script/compat-claims-index --check`（304 claims）、`git diff --check` EXIT 0。
- 未验证：RubyGems 4.0.24 渲染、旧式 `Gem.bin_path` launcher、符号链接 `bin/`、POSIX/CI 与全量 `crystal spec`。完整 before/after 与门禁原文见 `docs/compat-evidence/2026-12-03.md` 的 `## task-412`。L178 仍未整体勾选，`docs/roadmap.md` 一行未改、未勾。

## 18. task-413 追加：staging work 目录纳入失败守卫，树摘要看见隐藏文件（2026-12-04）（已被 task-413 取代，见 `docs/roadmap-evidence/M9-l178-closure-audit.md`）

- 缺口1（产品）：`src/celerite/installer.cr:376-383`（修前）三条 `Dir.mkdir_p(gem_dir/cache_dir/spec_dir)` 在 `begin` 之前，mkdir 中途异常会跳过 `:403-409` 的 `rescue`，已建出的 `work/` 与部分子目录留在 `<install_root>/.celerite-install-*`。修法：三条 mkdir 移入 `begin` 前部（`:393-395`），`rescue`（`:428-433`）仍 `FileUtils.rm_rf(work)` → `clean_partial(name, full_name, plugin_snapshot: nil, keep_gem_dir: ex.is_a?(InstallError))` → `raise ex`，注释 `:386-392` 写明失败窗口与守卫范围；成功路径语义/发布顺序不变。
- 修前残留窗口触发形态（实测）：`full_name = "alpha:1.0.0"` 含 `:`，在 Windows 下 `Dir.mkdir_p(work/gems/alpha:1.0.0)` 先建出 `work/` 与 `work/gems/`，后段抛 `File::NotFoundError: Unable to create directory: '…alpha:1.0.0': 目录名称无效。`；探针 `WORK_EXISTS=true GEMS_EXISTS=true TOP=[".celerite-install-123-456"]`。同类窗口亦覆盖磁盘满/配额/EIO/ACL 拒绝同级兄弟。
- 缺口1 回归：`spec/m9_install_worker_spec.cr:356-394` 直调 `Installer#stage_install` 触发上述形态；修前（revert `installer.cr`）`1 examples, 1 failures`，原文 `Expected: ["C:\\Users\\ShiningRay\\AppData\\Local\\Temp\\m9w-mkdir-20261204-21760-w77cf3spec\\install\\.celerite-install-21760-270422233"] to be empty`（`:389`）；修后同一例 `1 examples, 0 failures`。
- 缺口2（证据）：`m9w_tree_digest` 原 `Dir.glob(.../**/*)` 默认不匹配点目录，parity 的「18 文件 path→sha256」与「树为空」断言看不见隐藏残留。修法：`m9w_tree_digest` 默认传 `File::MatchOptions::All`（`:136-137`），共享实现 `options ? Dir.glob(pattern, match: options) : Dir.glob(pattern)`（`:147` 起）；保留 `m9w_tree_digest_legacy` 仅作负对照（`:143-144`）；`:129-135` 注释说明 forward-slash 转义与 All 的必要性。
- 负对照实测（`:476-505`）：夹具 `gems/alpha-1.0.0/{lib/alpha.rb,.hidden,.celerite-install-123-456/residue.rb}`；`m9w_tree_digest_legacy.keys.sort == ["gems/alpha-1.0.0/lib/alpha.rb"]`（漏 2），`m9w_tree_digest.keys.sort == ["gems/alpha-1.0.0/.celerite-install-123-456/residue.rb","gems/alpha-1.0.0/.hidden","gems/alpha-1.0.0/lib/alpha.rb"]`（命中 3）。
- parity 数字（M9W_DEBUG=1，jobs=nil / jobs=4）：修前 18/0、18/0、失败夹具 0/0；修后 18/0、18/0、0/0，18→18 未变。原因：现有 parity 夹具无隐藏文件，All 的闭合性由负对照证明而非数字变化体现。
- 门禁：`crystal tool format --check src spec` EXIT 0；`shards build` EXIT 0（仅 2 条既有 `commands_install.cr:2205/:2268` 弃用警告）；`crystal spec spec/m9_install_worker_spec.cr` 连跑 2 次各 `11 examples, 0 failures`；`spec/downloader_spec.cr` `10 examples, 0 failures`；12 文件回归 `108 examples, 0 failures, 1 pending`（`m9_payload_permissions_spec.cr` Windows POSIX 权限 pending）；`ruby script/compat-claims-index --check`（304 claims）EXIT 0；`git diff --check` EXIT 0。
- 未验证：Windows `:` 触发之外的磁盘满/EIO 夹具；POSIX 上 `File::MatchOptions::All` 行为；原生 POSIX/CI 与全量 `crystal spec`。L178 仍未整体勾选，`docs/roadmap.md` 一行未改、未勾。
