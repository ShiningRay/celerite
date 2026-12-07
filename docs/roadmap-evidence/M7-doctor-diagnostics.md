# M7 `doctor` 坏扩展包与断链符号链接取证（task-555，2026-12-07）

范围：L106a——`doctor` 对 `definition.specs` 的 `**/*.bundle` 做真实动态库探测，失败项汇总为 `The following gems are missing OS dependencies:` 并以 status 16 退出；遍历 bundle path 报告断链符号链接。唯一 commit：`feat(m7): diagnose broken extension bundles and dangling links in doctor (task-555)`。

## 缺陷核对（父提交 ad4cf0c；`5e4e43a` 为祖先，doctor 代码相同）

- `src/celerite/cli/commands_surface.cr:1462`（父提交坐标 `:1462-1515`）的 `doctor_report` 只做 `Definition.build` / `validate_ruby_runtime!` / `InstallPaths.validate!` / 缺 gem 列表 / `--ssl`；`*.bundle` 仅在 `:1502-1509` 打 `Dynamic library check not supported on this platform.`，`:1510-1512` 注释自认 `check_home_permissions` 未实现。因此坏 `.bundle` 与断链符号链接都被静默放过，退出码恒 0。
- 红树实测（下方「红」）确认：坏 `probe.bundle` → exit 0；断链 → stderr 空。

## 参考锚点（`.upstream-specs/v4.0.24/bundler`）

- `lib/bundler/cli/doctor/diagnose.rb:77-110` 的 `run`：`settings.validate!`（`:79`）→ `check!`（`:80`）→ `--ssl` 时 `diagnose_ssl`（`:81`）→ 遍历 `definition.specs` 收集 `**/*.bundle`（`:83-85`）→ 对每个 bundle 取 `dylibs` 并 `lookup_with_fiddle` 探测（`:86-96`，`broken_links` 收集 `[spec, file, error]`）→ `check_home_permissions`（`:98`，定义 `:115-165`）→ 有坏链时 `raise ProductionError`（`:100-107`）→ 否则权限有效才打 `No issues found with the installed bundle`（`:108-109`）。
- `diagnose.rb:41-53` `dylibs`：Linux `ldd`、macOS `otool -L`，其余平台 `Bundler.ui.warn "Dynamic library check not supported on this platform."` 后返回空表。**Windows 因此从不 `dlopen`**，这是本任务最重要的前提修正。
- `diagnose.rb:55-66` `lookup_with_fiddle`：`Fiddle.dlopen(file); true; rescue Fiddle::DLError; false`。参考探测的是 `dylibs(bundle)` 列出的**依赖库**，不是 `.bundle` 本体。
- `errors.rb:35` `ProductionError < BundlerError`，`status_code 16`；`friendly_errors.rb:35` 用 `Bundler.ui.error error.message, wrap: true`；`ui/shell.rb:47-51` 的 `error` 在 `--quiet`（level `warn`）下仍输出；`ui/shell.rb:167-171` `word_wrap` 按终端宽度折行（非 TTY 80）。
- `diagnose.rb:115-124`：`Find.find(bundle_path)`，`File.symlink?(path) && !File.exist?(path)` → `warn "Broken links exist in the Bundler home. Please report them to the offending gem's upstream repo. These files:"` + `" - #{path}"`，`ok = false`；`:126-165` 另三类（他人所有可读/不可读、不可读）同样 `warn` 后 `ok = false`。

## 我方坐标（子提交）

- `src/celerite/cli/commands_surface.cr:1497`：`--ssl` 分支不变，仍在 dylib 扫描之前。
- `:1505-1519`：按 `locked_specs` 逐个取 `installed_gem_dir`，以 `"#{gem_dir.gsub('\\', "/")}/**/*.bundle"` 做 `Dir.glob`（Crystal 的 `File.join` 在 Windows 产出 `\`，`Dir.glob` 不认），候选非空才开 `Bridge::Client.shared` 调 `doctor_bundle_check`，`ensure bridge.close`（shared 客户端的 `close` 对共享连接是 no-op，`src/celerite/bridge/client.cr:1489-1491`）。
- `:1521-1530`：`dangling_bundle_links(InstallPaths.install_path(definition.config))`；非空时打参考原文案与 `" - #{path}"`，并抑制成功行（`diagnose.rb:126-133` 的 `ok = false` 语义），不抛错、退出码仍 0。
- `:1533-1539`：坏 bundle 非空时拼 `The following gems are missing OS dependencies:` + 排序后的 `"\n * #{name}: #{path}"`，`raise ProductionError.new(message)`；`ProductionError` 早已存在（`src/celerite/errors.cr:269-278`，status 16、`wrap? true`），经 `cli.cr:69-78 friendly_error` 按 `terminal_width` 折行后 stderr 输出并返回 16。
- `:1540`：成功行 `No issues found with the installed bundle` 仅在 `home_links.empty? && !quiet`。
- `:1549-1565 dangling_bundle_links(root)`：`Dir.exists?` 守卫、显式栈 DFS、`File.symlink?` → 目标不存在才收集、符号链接目录不下钻（对齐 `Find.find` 的 `lstat`），路径统一 `/` 并排序。
- `src/celerite/bridge/client.cr:1370-1389 doctor_bundle_check(items : Array(NamedTuple(name: String, path: String))) : Array(NamedTuple(name: String, path: String, error: String?))`：JSON 组包调 bridge，返回 `error` 可空。
- `assets/bridge/server.rb:1226-1238 load_fiddle!`：`require "fiddle"`，`LoadError` 时从 `RbConfig::CONFIG["rubylibprefix"]/gems/*/gems/fiddle-*/lib` 回退把解释器自带的 bundled gem 加入 `$LOAD_PATH` 再 `require`。`assets/bridge/server.rb:1240-1253 op_doctor_bundle_check`：逐项 `Fiddle.dlopen(path)`，`rescue Exception` 记 `"#{e.class}: #{e.message}"`；`:1982` 派发 `when "doctor_bundle_check" then op_doctor_bundle_check(payload)`。
- `spec/m7_doctor_diagnose_spec.cr:24-33 broken_bundle_project`、`:37-49 with_thor_columns`、`:54-74 with_bridge_gem_isolation`、`:132` 坏 bundle exit 16、`:149` `--quiet` 仍 exit 16、`:160` 隔离 `GEM_PATH` 下 fiddle 回退、`:176` 断链告警、`:199` 干净 bundle exit 0 + 成功行。

## 等价性与差异（相对参考）

- 参考 Windows 分支只 warn、`dylibs` 返回空表，**从不执行 `Fiddle.dlopen`**；本实现按任务书要求在所有平台探测 `.bundle` 本体。失败语义与参考目标一致（参考最终的 `lookup_with_fiddle` 失败会进 `broken_links`），方法不同：参考先列依赖库再探测依赖库，本实现直接加载扩展文件；缺依赖的扩展在 `dlopen` 时同样失败（Linux/Windows 加载器都解析导入表），故在参考会执行 `dlopen` 的平台上结果等价；Windows 上参考 `dylibs` 短路、从不探测，坏 bundle 的 exit 16 是 celerite 单侧行为（见「参考对照」）。
- 探测范围：参考 `Bundler.bundle_path` 在 Ruby 4 下是 `<install_path>/ruby/<abi>`；本实现扫 `InstallPaths.install_path` 整个前缀，是参考范围的超集，参考能发现的断链本实现都能发现。
- 参考 `Find.find` 对不存在的根会抛 `Errno::ENOENT`（实测崩溃，exit 1 + error report）；本实现用 `Dir.exists?` 返回空，容忍 bundle path 尚未创建（doctor 在 `bundle install` 前不应崩），属有意差异。
- 坏 bundle 的 ` * name: path` 行在长路径下会按 80 列折行（参考同样折行），测试用 `THOR_COLUMNS=500` 固定宽窗口断言原文案；`--quiet` 不抑制 stderr 错误（参考 `ui.error` 亦然）。

## 夹具

- `fixtures/differential/doctor-broken-bundle/`：`Gemfile`（`source "file:///@INDEX_DIR@"` + `gem "probe", path: "probe"`）、`.bundle/config`（`BUNDLE_PATH: "bundle"`）、`extra/probe/{probe.gemspec,lib/probe.rb,lib/probe.bundle}`（`.bundle` 内容为文本 `not a dynamic library`）、`extra/bundle/dangling`（真实符号链接，目标 `missing-target`，Crystal `File.symlink` 创建，`LinkType=SymbolicLink`）。
- 该夹具**不带 `command` 文件**：参考在本机（Windows）因平台分支不会 dlopen，无法产出 exit 16 的对照，`script/differential` 会跳过它（既有先例 `exec-resolution-app` 等）。参考手动对照见下节。
- 既有夹具调整：`fixtures/differential/doctor-diagnose-windows/` 与 `doctor-quiet/` 删掉 `bundle-preset/ruby/4.0.0/gems/json_pure-2.8.1/lib/fake.bundle`（两处 ` D`）。原因：celerite 现在会真实探测并 exit 16，而参考在 Windows 只 warn，二者对 `.bundle` 的差分对照在本平台不可能成立；这一退出是行为升级的必然结果，记录于此。
- 差分覆盖：`doctor-*` 共 11 个夹具，`doctor-broken-bundle` 无 `command` 文件、不参与差分；其余 10 个场景在 dalisi-t561 核验中实跑 **10 passed / 0 failed / 0 skipped**（4.0.24）。坏 bundle 不在差分覆盖内，仅有 `spec/m7_doctor_diagnose_spec.cr` 的断言。

## 红/绿

红树：`git archive --format=tar 5e4e43a`（`5e4e43a` 是父提交 `ad4cf0c` 的祖先、doctor 代码相同，故红树等价）导出到 `.tmp-t555/red-5e4e43a`，补 `lib/`、新 spec（8 例版本：第 9 例调用 `client.doctor_bundle_check`，父提交无此 op，无法编译，故红树不含该例）与夹具的 `extra/probe/*` + `Gemfile` + `.bundle/config`（Windows 复制符号链接需 msys `cp -a`，本次红树未复制 `extra/bundle/dangling`；断链例在 spec 内自建链接，故不影响红）。

```
$ cd .tmp-t555/red-5e4e43a && crystal spec spec/m7_doctor_diagnose_spec.cr
....FFF.

  1) M7 doctor diagnose reports gems whose extension bundle cannot be loaded
     Failure/Error: code.should eq(16)
       Expected: 16
            got: 0
  2) M7 doctor diagnose keeps the failing exit code for `doctor --quiet`
     Failure/Error: code.should eq(16)
       Expected: 16
            got: 0
  3) M7 doctor diagnose warns about dangling symlinks in the bundle home
     Failure/Error: stderr.should contain("Broken links exist in the Bundler home. Please report them to the offending gem's upstream repo. These files:")
       Expected:   ""  to include: "Broken links exist in the Bundler home. Please report them to the offending gem's upstream repo. These files:"
8 examples, 3 failures, 0 errors, 0 pending
```

红树 doctor 原文（`.tmp-t555/red_probe.cr`，`THOR_COLUMNS=500`）：

```
EXIT=0
STDOUT="Resolving dependencies...\nThe Gemfile's dependencies are satisfied\nNo issues found with the installed bundle\n"
STDERR="Dynamic library check not supported on this platform.\n"
```

子提交绿（同夹具，`.tmp-t555/green_probe.cr`）：

```
EXIT=16
STDOUT="Resolving dependencies...\nThe Gemfile's dependencies are satisfied\n"
STDERR="The following gems are missing OS dependencies:\n * probe: C:/Users/ShiningRay/projects/ShiningRay/celerite/.tmp-t555/green-project/probe/lib/probe.bundle\n"
```

```
$ crystal spec spec/m7_doctor_diagnose_spec.cr
9 examples, 0 failures, 0 errors, 0 pending
```

`--quiet` 例（spec `:149`）断言 exit 16 且 stderr 仍含 ` * probe: `；干净 bundle 例（`:199`）断言 exit 0、stdout 恰一行成功提示、stderr 为空。

## 参考对照（Ruby 4.0.6，Bundler 4.0.24）

同一坏 bundle 夹具，`BUNDLE_PATH=.tmp-t555/ref-check/bundle`，预建 `bundle/ruby/4.0.0/gems/` 并放真实断链 `dangling -> missing-target`：

```
$ ruby -I .upstream-specs/v4.0.24/bundler/lib .upstream-specs/v4.0.24/bundler/exe/bundle doctor
stdout: Resolving dependencies...
        The Gemfile's dependencies are satisfied
stderr: Dynamic library check not supported on this platform.
        Broken links exist in the Bundler home. Please report them to the offending gem's upstream repo. These files are:
         - C:/Users/ShiningRay/projects/ShiningRay/celerite/.tmp-t555/ref-check/bundle/ruby/4.0.0/gems/dangling
EXIT=0
```

- 参考在同一夹具上**不会**输出 `The following gems are missing OS dependencies:`，也不会 exit 16：Windows 上 `dylibs` 短路，`probe.bundle` 未进入 `lookup_with_fiddle`。参考的坏 bundle 汇总与 exit 16 只能在 Linux/macOS 触发（`.upstream-specs` 有源码，未在 Linux 实跑）。
- 若 bundle path 尚未创建（无 `bundle/ruby/4.0.0`），参考 `check_home_permissions` 抛 `Errno::ENOENT ... find.rb:46` 并 exit 1（带 `--- ERROR REPORT TEMPLATE ---`）；本实现返回 0 并打成功行，见「等价性与差异」。
- 断链告警文案与参考逐字一致；参考把路径打印为 `bundle/ruby/4.0.0/gems/dangling`（Gem home），celerite 打印 `install_path` 下的同一条真实路径（本夹具的链接在 `vendor/bundle/ruby/4.0.0/...` 下时同样命中）。
- 参考 4.0.24 在 Windows 的 `dylibs` 只 warn 不 dlopen，坏 bundle 的 `exit 16` 是 celerite 单侧行为，不能称与参考一致；断链行为则逐字一致。

## 边界与未验证

- `check_home_permissions` 另外三类（他人所有可读、他人所有不可读、不可读）在本机单用户环境不可触发，代码未实现，claim 边界保留。
- `--verbose` 分层未对齐、`doctor <域>` 值域未覆盖，属既有边界。
- 参考在 Linux 下 `Fiddle.dlopen` 失败的错误文案（本机为 Windows `Fiddle::DLError: Exec format error`）与 `ldd` 依赖库列举路径未实跑；`dlopen` 本体等价性未在 Linux 验证。
- 多用户权限场景、Windows `LoadLibrary` 报错文案差异（`Exec format error` / `No such file or directory`）未与参考逐字对齐——参考在 Windows 不探测，无对照基线。
- 差分脚本未覆盖 `doctor-broken-bundle`（无 `command`），后续在 Linux 上可补 `command = doctor` 的对照。
