# M9 L177 metadata YAML 与 checksum/original_platform 交接证据（task-398 + task-401）

## 1. 结论

- `docs/roadmap.md:177` 的实质一步落地：静态安装计划现在携带从 `metadata.gz` 读出的 gemspec YAML，安装路径把它随 `write_installed_spec` 交给桥；桥优先 `Gem::Specification.from_yaml`，缺失/异常时静默回退 `Gem::Package.new(gem_path).spec`。
- 同一次安装里，旧路径在 `installer.cr:202` 先发一次 `read_gem_spec`（Ruby 读一遍 `.gem` 的 metadata）且丢弃结果，随后 `write_installed_spec` 再由 Ruby 读一遍 `.gem`。本任务删掉前一次调用，改由已解析的静态计划提供 YAML。**每装一个 Static `.gem`，Ruby 侧 metadata 读取少一次。**
- `docs/roadmap.md:176-181` 一行未勾。L177 仍缺文件操作统一承载；`generate_bin_stubs`、`generate_plugins`、`build_extension` 仍以 `gem_path` 为入口各自读包，L183「常规 `.gem` 安装只需要一次元数据读取」未达成。（已被 task-404 取代，见 `docs/roadmap-evidence/M9-l176-closure-audit.md`）
- task-401（基准 `783511c`）补齐计划字段：`checksum`（下载层校验过的 64 位小写 hex）与 `original_platform`（legacy RubyGems 平台）进入 `InstallPlan`，`SCHEMA_VERSION` 由 2 升 3。L177 剩余差异只在文件操作与上述三处 Ruby 读包，见第 10 节。
> 已被 task-467（A）推翻/取代：`docs/roadmap.md:177` 已勾选。旧「L177 剩余差异只在文件操作与三处 Ruby 读包」中，`generate_bin_stubs`/`generate_plugins`/`build_extension` 三处读包已由 task-422/425/427 消除；文件操作按 D7 口径由计划 `payload_entries` 承载（`src/celerite/install_plan.cr:35-43`）。

## 2. 改动前（基线 `e9a5ab7`）

- `src/celerite/installer.cr:202`：`read_spec(gem_file)` 的返回值被丢弃——只为走一次桥的 `read_gem_spec`，随后 `:220-223` 的 `write_installed_spec` 让 Ruby 再 `Gem::Package.new(gem_path).spec` 读一次。
- `src/celerite/static_gemspec.cr:95-111` `from_gem` 调 `GemPackage.read_metadata` 后只取解析结果，丢弃 YAML；`InstallPlan`（`src/celerite/install_plan.cr`）不承载 raw YAML，`SCHEMA_VERSION = 1`。
- `src/celerite/bridge/client.cr:1297` 的 `write_installed_spec` 只有 `gem_path`/`destination`/`gem_dir`/`unpack` 四个键。
- `assets/bridge/server.rb:1219`（改动前）只有 `spec = Gem::Package.new(gem_path).spec` 一条读包路径。

## 3. 改动后（本提交）

1. `src/celerite/install_plan.cr:25` `SCHEMA_VERSION = 2`；`:59` 新增 `getter metadata_yaml : String?`；`:93` 构造参数 `@metadata_yaml : String? = nil`（既有调用点不破）。String 不可变，深度不可变性质不变：没有新增可变容器，`metadata_yaml` 也无需防御性拷贝。
2. `src/celerite/static_gemspec.cr:78-92` `parse(yaml)` 把源 YAML 传给 `Parser#build(metadata_yaml)`（`:167`），`build_plan(root, metadata_yaml)`（`:246`）写入 `InstallPlan.new(... metadata_yaml: ...)`（`:292`）。`from_gem`（`:95-111`）仍在 `GemPackage.read_metadata` 之后走 `parse(yaml)`，所以 `Status::Static` 的计划一定带 YAML；`Fallback` 的 `plan` 为 nil，YAML 一律不可得。
3. `src/celerite/installer.cr:204-205`：`static_plan = StaticGemspec.from_gem(gem_file)`；`metadata_yaml = static_plan.plan.try(&.metadata_yaml) if static_plan.status.static?`。`:191` 的 `read_spec` 保留——`remove_installed` 需要 `executables` 才能删 binstub，属另一条路径，不能删；被删的是 `install_file` 里丢弃返回值的那一次。`:228` 把 `metadata_yaml:` 传给 `write_installed_spec`；Fallback 时为 nil，桥走旧路径。
4. `src/celerite/bridge/client.cr:1297` 增 `metadata_yaml : String? = nil`；`:1304` 仅非 nil 时写入 payload 键 `metadata_yaml`（payload 类型为 `Hash(String, String?)`，未引入新编码）。
5. `assets/bridge/server.rb:1214-1246`：`spec = nil`；有 `payload["metadata_yaml"]` 时先 `begin Gem::Specification.from_yaml(yaml) ... rescue Exception`，并校验返回 `is_a?(Gem::Specification)`；`:1228` 仍为 `spec = Gem::Package.new(gem_path).spec if spec.nil?`。`:1230` `full_gem_path`、`:1233` `installed_by_version`、`:1237-1241` `unpack` 分支、`:1243` `to_ruby_for_cache`、返回 hash 全部保持原逻辑。`rescue Exception` 覆盖 `Psych::SyntaxError`（非 UTF-8 / Marshal 载荷）、`Psych::DisallowedClass`（证书类 YAML）等；回退路径与改动前逐字相同。

## 4. 字节等价证据（一次性脚本 `C:\t\m9_byte_equiv.rb`，不入库）

脚本遍历 `git` 跟踪的全部 49 个 `.gem`（`fixtures/`、`spec/fixtures/`，排除 `.tmp-*`），对每个夹具：
- 旧路径：`Gem::Package.new(path).spec`；
- 新路径：`Gem::Specification.from_yaml(metadata.gz 的 YAML)`；
- 两者都设 `full_gem_path = File.dirname(path)` 与 `installed_by_version = Gem::VERSION`，再比较 `to_ruby_for_cache` 字节。

实跑原文（`ruby C:\t\m9_byte_equiv.rb .`，PATH 前置 `C:\msys64\usr\bin`）：

```text
ruby=4.0.6 rubygems=4.0.16
gems=49 equal=49 mismatch=0 from_yaml_fallbacks=0
probe=malformed-yaml from_yaml_raised=Psych::SyntaxError fallback_bytes_equal=true bytes=1357 sha256=3ecf8baf94fe3ca7a902d9b62a1556a7db076fc639ab129242b3ef362c563dba
probe=non-utf8 from_yaml_raised=Psych::SyntaxError fallback_bytes_equal=true bytes=1357 sha256=3ecf8baf94fe3ca7a902d9b62a1556a7db076fc639ab129242b3ef362c563dba
probe=marshal from_yaml_raised=Psych::SyntaxError fallback_bytes_equal=true bytes=1357 sha256=3ecf8baf94fe3ca7a902d9b62a1556a7db076fc639ab129242b3ef362c563dba
probe=certificate from_yaml_raised=Psych::DisallowedClass fallback_bytes_equal=true bytes=1357 sha256=3ecf8baf94fe3ca7a902d9b62a1556a7db076fc639ab129242b3ef362c563dba
```

- 49 个夹具全部 `from_yaml` 成功、字节全等，没有需要列出的失败夹具。
- 四种恶意/异常载荷（畸形 YAML、非 UTF-8、Marshal 字节、证书类 YAML）都被 `from_yaml` 拒绝，回退后生成的 spec 字节与旧路径相同（同一 sha256）。

## 5. 回退条件

桥按以下顺序决定用哪条读包路径：

1. payload 无 `metadata_yaml` 键（`StaticGemspec` 为 Fallback，或调用方是老 client）→ 直接 `Gem::Package.new(gem_path).spec`。
2. 键存在但 `Gem::Specification.from_yaml` 抛任何异常（`rescue Exception`）→ 回退。
3. 键存在、解析成功但返回值不是 `Gem::Specification` → 视为失败，回退。

Fallback 的触发面沿用 `StaticGemspec` 的 14 个 code（`unknown_key`、`anchor`、`alias`、`unsupported_tag`、`bad_type`、`not_mapping`、`io_error`、`missing_metadata`、`metadata_too_large`、`corrupt_gzip`、`corrupt_tar`、`duplicate_metadata` 等）。task-398 时 `original_platform` 在白名单外，派生夹具走 `unknown_key`；task-401 起它在白名单内，该夹具转为 Static 并携带 `original_platform`，仍然只有 anchor 夹具走 Fallback。两个派生夹具（legacy 平台 / anchor）都由真实 `json_pure-2.6.0` 的 metadata 构造，见 `spec/m9_metadata_yaml_bridge_spec.cr`。

## 6. 测试

- 新增 `spec/m9_metadata_yaml_bridge_spec.cr`，4 例，全断言、无 pending：
  1. Static（`json_pure-2.6.0.gem`）+ 记录型 fake 桥：整个安装只发 1 次 `write_installed_spec`，payload 带 `metadata_yaml` 且内容含 `!ruby/object:Gem::Specification`；**没有 `read_gem_spec` 请求**。
  2. Fallback（`original_platform`）：`StaticGemspec.from_gem` 为 `Fallback`、`plan` 为 nil；安装 payload 无 `metadata_yaml` 键；spec 文件正常落盘。
  3. Fallback（anchor）：同上断言。
  4. 真实桥（`assets/bridge/server.rb`）：有效 YAML 生成的 spec 与无 YAML 的旧路径字节相等；畸形 YAML 与证书类 YAML 都静默回退，字节同样相等。
- 回归：`crystal spec spec/static_gemspec_spec.cr spec/gem_package_spec.cr spec/downloader_spec.cr spec/tar_streaming_spec.cr` → 51 examples, 0 failures。
- 桥相关：`crystal spec spec/bridge` → 6 examples, 0 failures；`crystal spec spec/m8_bridge_proto_spec.cr spec/m8_bridge_extension_msys2_path_spec.cr spec/m7_bridge_long_operations_spec.cr` → 12 examples, 0 failures。
- `spec/static_gemspec_spec.cr:154`、`:330` 的 `schema_version` 断言由 1 改为 2（schema 版本提升的显式后果）。

## 7. 门禁（实跑）

```text
$ crystal tool format --check src spec
（无输出，EXIT 0）

$ shards build
I: Dependencies are satisfied
I: Building: celerite
（EXIT 0；仅既有 2 条 `File.executable?` deprecation warning）

$ crystal spec spec/m9_metadata_yaml_bridge_spec.cr
.... 
Finished in 2.61 seconds
4 examples, 0 failures, 0 errors, 0 pending

$ crystal spec spec/static_gemspec_spec.cr spec/gem_package_spec.cr spec/downloader_spec.cr spec/tar_streaming_spec.cr
...................................................
Finished in 667.13 milliseconds
51 examples, 0 failures, 0 errors, 0 pending

$ crystal spec spec/bridge
......
Finished in 6.53 seconds
6 examples, 0 failures, 0 errors, 0 pending

$ crystal spec spec/m8_bridge_proto_spec.cr spec/m8_bridge_extension_msys2_path_spec.cr spec/m7_bridge_long_operations_spec.cr
............
Finished in 14.97 seconds
12 examples, 0 failures, 0 errors, 0 pending

$ ruby -c assets/bridge/server.rb
Syntax OK
```

## 8. 仍然存在的边界

- `generate_bin_stubs`（`assets/bridge/server.rb:1263`）、`build_extension`（`:1367`）仍用 `Gem::Package.new(...).spec` 读包；`generate_plugins`（`:1302-1316`）用 `Gem::Installer.at(gem_path)`，其 `installer.spec` 仍来自 package。这三处没有消费计划里的 YAML。
- `remove_installed`（`src/celerite/installer.cr:206`）仍走 `read_gem_spec`：它要删 binstub，必须先拿到 `executables`；这条不属安装主路径，未改。
- L177 已由 task-401 承载的字段：checksum（`src/celerite/downloader.cr:111` `fetch_with_checksum` 返回校验 hex，`src/celerite/installer.cr:229-230` 写入计划）、`original_platform`（`ROOT_KEYS` 白名单内，`src/celerite/static_gemspec.cr:349-359` 解析）。
- L177 未承载的字段：文件操作统一承载；L183「一次元数据读取」仍差文件操作与上面三处 Ruby 读包。
- `docs/roadmap.md` 的 `:176`-`:181` 全部保持 `- [ ]`，本任务不勾任何一行。
> 已被 task-467（A）推翻/取代：本节旧读点清单（`server.rb:1263`/`:1367`/`:1302-1316`、`installer.cr:206`）除 `remove_installed`（非安装主路径）外已由 task-422/425/427/430 消除。

## 9. 未验证项

- 未测真实 RubyGems 版本漂移下的 `from_yaml` 行为：证据只覆盖 Ruby 4.0.6 / RubyGems 4.0.16。
- 未在 Linux/CI 复跑字节等价脚本；本机为 Windows + `C:\msys64` 工具链。
- 未测性能收益（只证明少一次 Ruby 读包调用，未计时）。

## 10. task-401 增量：checksum 与 original_platform 进入计划（基准 `783511c`）

- 结论：`InstallPlan` 现携带 `checksum`（已校验的 64 位小写 hex，可能为 nil）与 `original_platform`；`SCHEMA_VERSION` 由 2 升 3。L177 剩余差异只在文件操作统一承载与三处 Ruby 读包，L183 未达成。
> 已被 task-467（A）推翻/取代：L177 的 Ruby 侧重复读取点已归零；子句「解包共用计划」仍为部分闭合（见 §task-467 D3/D7）；`docs/roadmap.md:177` 已勾选。
- 修前：`src/celerite/install_plan.cr:25` `SCHEMA_VERSION = 2`，无 checksum/original_platform getter；`src/celerite/static_gemspec.cr:43-50` 的 `ROOT_KEYS` 无 `original_platform`，legacy 平台走 `unknown_key`；`src/celerite/downloader.cr:160-181` 校验后丢弃 hex；`src/celerite/installer.cr:202` 的 `from_gem(gem_file)` 没有 checksum 通道。
- 修后：
  1. `src/celerite/install_plan.cr:39` `SCHEMA_VERSION = 3`；`:74-75` 两个 getter；`:111` 构造参数默认 nil；`:121` 用 `Celerite::Checksum.normalize_hex` 规范化，非法值置 nil 而不是让安装失败。无新增可变容器，深度不可变性质不变。
  2. `src/celerite/static_gemspec.cr:44` `ROOT_KEYS` 增 `original_platform`；`:101` `from_gem(gem_path, checksum = nil)`；`:349-359` `parse_original_platform`：缺失/空串 → nil，mapping/sequence → `unsupported_tag`，数字形状 → `bad_type`，其余标量原样写入。`YAML::PullParser` 不暴露隐式标量类型（`42` 与 `"42"` 同为 tag=nil/value="42"），故用数字形状判定；引号包裹的纯数字同样拒绝（本就不是合法平台名）。
  3. `src/celerite/downloader.cr:111` 新增 `fetch_with_checksum(...) : {String, String?}`；`:97` 旧 `fetch` 委托并只取 `.first`，对外契约不变。`:150` 缓存命中用 `matching_checksum_hex` 返回实际 hex（不匹配则删除重下）；未提供 checksum 时返回 nil；`file:` 源同路径。校验失败仍抛原文 `ChecksumMismatchError`（status 37，`src/celerite/downloader.cr:15-23`），错误文案逐字不变。
  4. `src/celerite/installer.cr:32` 新增 `last_install_plan` 只读缝；`:229-230` `from_gem(gem_file, checksum: checksum)` 并保存计划；`install`/`reinstall` 入口先清空，已在装/`--no-install`/Fallback 时为 nil。无 `gem_file` 时用下载器返回的已验证 hex；有 `gem_file` 时用调用方 checksum（CLI 先批量下载再安装，无法回传下载器结果；该值仍是 task-389 校验过的 compact-index checksum）。
- 方法选择与理由：选 `fetch_with_checksum` 而非 `last_checksum`。`Downloader` 被并发调用且有 single-flight，共享字段会把另一个 artifact 的 digest 交给调用方；元组随结果返回，无竞态。代价是 `@inflight` 值类型变为 `Channel({String, String?} | Nil)`，旧 `fetch` 行为不变。
- 测试：`spec/static_gemspec_spec.cr` 27 例（新增 4 例：legacy 平台 + checksum 规范化、`from_gem` checksum 透传、数字 `bad_type`、map `unsupported_tag`；原 23 例断言未弱化，含 schema 2→3）；`spec/downloader_spec.cr` 10 例（新增 fresh/cache-hit 返回 hex、nil 无校验）；`spec/m9_metadata_yaml_bridge_spec.cr` 5 例（legacy original_platform 改为断言 Static + 字段 + payload；新增无 `gem_file` 的真实 `file:` 下载安装，断言 `last_install_plan.checksum == 下载校验 hex`，并断言二次安装不泄漏旧计划）。合并 42 例全绿；回归组 51 例全绿。
- 门禁（实跑，PATH 前置 `C:\msys64\usr\bin`）：

  ```text
  $ crystal tool format --check src spec
  （无输出，EXIT 0）

  $ shards build
  I: Dependencies are satisfied
  I: Building: celerite
  （EXIT 0；仅既有 2 条 File.executable? deprecation warning，位于 src/celerite/cli/commands_install.cr:2159、:2222）

  $ crystal spec spec/static_gemspec_spec.cr
  ...........................

  Finished in 33.06 milliseconds
  27 examples, 0 failures, 0 errors, 0 pending

  $ crystal spec spec/downloader_spec.cr spec/gem_package_spec.cr spec/tar_streaming_spec.cr spec/payload_destination_spec.cr spec/m9_metadata_yaml_bridge_spec.cr
  ...................................................

  Finished in 2.68 seconds
  51 examples, 0 failures, 0 errors, 0 pending

  $ ruby script/compat-claims-index --check
  compat-claims: 304 claims, index up to date

  $ git diff --check
  （无输出，EXIT 0）
  ```

- 仍未覆盖的 L177 项：文件操作统一承载；`assets/bridge/server.rb:1263` `generate_bin_stubs`、`:1367` `build_extension`、`:1302-1316` `generate_plugins` 仍各自读包；`src/celerite/installer.cr:206` `remove_installed` 仍走 `read_gem_spec`。`docs/roadmap.md:176-181` 保持 `- [ ]`。
> 已被 task-467（A）推翻/取代：`generate_bin_stubs`/`build_extension`/`generate_plugins` 三处读包已分别由 task-422/427/425 消除；`remove_installed` 不属安装主路径。
- 未验证：单个 `Downloader` 的 single-flight 等待者收到的是 owner 校验的 hex（`@inflight` key 不含 checksum，属既有语义），未测两调用方 checksum 不同的并发场景；`--no-install` 与缓存命中路径未做端到端 CLI 断言；隐式 YAML 标量只挡数字形状，`true`/日期等未逐一拒绝。

## task-422：generate_bin_stubs 复用 metadata_yaml、种入 installer package 的 @spec（基准 4eb4ac8）

- 改法：同 `docs/compat-evidence/2026-12-03.md` `## task-422`；`assets/bridge/server.rb` `op_generate_bin_stubs` 先读 `payload["metadata_yaml"]`，`spec ||= Gem::Package.new(gem_path).spec` 回退保留；把 spec 写进 `installer.instance_variable_get(:@package).instance_variable_set(:@spec, spec)`，修掉原先写 `installer` 自身 `@spec` 的死代码（RubyGems 4.0.16 `installer.rb:253-255` 只读 `@package.spec`）。`src/celerite/bridge/client.cr` `generate_bin_stubs` 增可选 `metadata_yaml`；`src/celerite/installer.cr:442` 传入。
- 实测：新 spec `spec/m9_l177_single_read_spec.cr` 4 例全绿（yaml 路径 `verify 0 / open <= 1`；对照 `verify 1 / open >= 1`；stub 字节相等；双 executable `verify 0`）；父提交 4eb4ac8 同 spec 3 例红（用例1/2/4，`{"open"=>2,"verify"=>2}`）。
- 端到端：thor 计数 S1 前 `{"verify"=>8,"open"=>8}`（含 `op_generate_bin_stubs` 的 `:1263`+`:1279` 两处）→ S1 后 `{"verify"=>3,"open"=>3}`（该 op 0 次）；期望 4/4→3/2 未复现，差异见 compat-evidence 同一节。racc（Fallback）S1 前 10/10 → 后 9/9。
- 边界：`build_extension`（`server.rb:1383`）与 `generate_plugins`（`:1330`）仍读包；L183 未达成；`docs/roadmap.md:177` 仍 `- [ ]`，五子句现状见 compat-evidence 同节。

## task-425：generate_plugins 复用 metadata_yaml、种入 installer package 的 @spec（基准 53d5355）

- 改法：同 `docs/compat-evidence/2026-12-03.md` `## task-425`；`assets/bridge/server.rb` `op_generate_plugins` 与 `op_generate_bin_stubs` 同构——先读 `payload["metadata_yaml"]` 得 `spec`，`spec ||= Gem::Package.new(gem_path).spec` 回退保留，把 `full_gem_path`（`payload["gem_dir"]`）设在 spec 上再 `Gem::Installer.at(...)`，随后 `installer.instance_variable_get(:@package).instance_variable_set(:@spec, spec)`，使 `installer.spec` 不再触发 `Gem::Package#spec` 的 verify。`src/celerite/bridge/client.cr` `generate_plugins` 增可选 `metadata_yaml`；`src/celerite/installer.cr` `publish_install` 传 `staged.plan.try(&.metadata_yaml)`（Fallback 为 nil，行为不变）。
- 实测：`spec/m9_l177_single_read_spec.cr` 扩到 7 例全绿（本任务 3 例）：① 传 yaml 时 `{"open"=>1,"verify"=>0}`；② 对照不传时 `{"open"=>1,"verify"=>1}`；③ 两条路径 `plugins/` 快照逐文件字节相等，唯一文件 `plugin-gem_plugin.rb` 内容为 `require_relative '../gems/plugin-gem-1.0.0/lib/rubygems_plugin.rb'`。op 级站点计数 `op_generate_plugins` **1 → 0**（元数据可用时；Fallback 仍 1）。
- 红绿对照：父提交 `ab705de`（与基准 `53d5355` 的三个源文件逐字节相同）同 spec → `7 examples, 1 failures`，红点为用例① `{"open"=>1,"verify"=>1}`；②③ 在父提交仍绿。
- 边界：本次只消掉一个重复读点。仍未消除：`build_extension`（`server.rb:1383`）、`op_read_gem_spec`（`:1153`，另有用途）、`remove_installed`（`installer.cr` 走 `read_gem_spec`）。`docs/roadmap.md:183` 未达成、`:177` 仍 `- [ ]`（五子句未新闭合，(e) 扩展构建仍读包）；未声称 L177 闭合 / M9 完成。
> 已被 task-467（A）推翻/取代：`build_extension` 读点已由 task-427 消除、`op_generate_plugins` 已 0 读；L177 现已勾选（`docs/roadmap.md:177`），D1–D8 见本文件 §task-467。

## task-427：build_extension 复用 metadata_yaml、消除安装侧最后一个读包点（基准 1a7393b）

- 改法：同 `docs/compat-evidence/2026-12-03.md` `## task-427`；`assets/bridge/server.rb` `op_build_extension`（`:1387`）在原 `gem_path` 读包分支前插入 metadata 优先分支（`Gem::Specification.from_yaml`，异常/类型不符 → nil），`spec ||= Gem::Package.new(gem_path).spec` 回退保留；`src/celerite/bridge/client.cr` `build_extension`（`:1375`）增末位可选 `metadata_yaml : String? = nil`；`src/celerite/installer.cr:517-519` 传 `staged.plan.try(&.metadata_yaml)`（Fallback 为 nil，保持读包）。构建后段（`full_gem_path`、`extension_dir`、钩子、`build_extensions`、`gem.build_complete`）未改。
- 实测：`spec/m9_l177_single_read_spec.cr` 8 → 11 例全绿；`op_build_extension` 站点 `verify 1 → 0`、`open 1 → 0`（元数据可用时）；真实 `bin/celerite.exe install --local` 整包 tally `{"verify"=>2,"open"=>2}`（全部落在 `server.rb:1153 op_read_gem_spec`），扩展真实编译通过，`.so` SHA-256 `e31774ab331c092808c2cc1ba640dba6525b403c1fca7e9dbc830d428a067467`，`gem.build_complete`/`gem_make.out` 存在。
- 红绿对照：父提交 `1a7393b` 的三源文件放回后同 spec → `11 examples, 1 failures`，红点 `metadata_yaml path verified the package: {"open" => 1, "verify" => 1}`；本任务树内 `11 examples, 0 failures`。
- 边界：`op_read_gem_spec`（`:1153`，另有用途）与 `remove_installed` 仍读包；`docs/roadmap.md:183` 未达成、`:177` 仍 `- [ ]`（五子句未新闭合，(c)(e) 之外仍无统一文件操作载体）；未声称 L177 闭合 / M9 完成；未在 POSIX/CI 复跑真实编译，`.so` 字节比较的有效范围限本机同 ABI。
> 已被 task-467（A）推翻/取代：旧「五子句未新闭合」「`:177` 仍 `- [ ]`」不再成立；逐子句判定见本文件 §task-467（解包共用计划仍判「部分」，见 D3）。

## task-430（S4）：bridge 客户端记忆化读包，native_suffix 二次读取消除

- 详细证据见 `docs/compat-evidence/2026-12-03.md` 的 `## task-430`。
- 要点：父 `3897491` 普通 gem 与 extensions gem 各 2 次 `op_read_gem_spec`（verify 2/open 2），本提交各 1 次；真实调用栈证明第二次来自 `src/celerite/cli/commands_install.cr:129 native_suffix`（由 `:873` 触发），首次来自 `src/celerite/resolution.cr:1038 vendor_cache_specs`。
- 改法：`src/celerite/bridge/client.cr:1246 read_gem_spec` 以 path+size+mtime(ms) 做 Client 生命周期内记忆化，Mutex 保护，文件不存在不缓存，返回 `JSON::Any` 视为共享只读。
- 用例：`spec/m9_l177_spec_memo_spec.cr` 4 examples；父提交同 spec `2 failures`（用例① `{"open"=>2,"verify"=>2}`）。
- L177 仍不勾（`docs/roadmap.md:177` 为 `- [ ]`），(a)–(e) 子句未闭合；其他读包点状态见 `## task-427`。
> 已被 task-467（A）推翻/取代：旧「L177 仍不勾、(a)–(e) 未闭合」不再成立；逐子句判定与 D1–D8 见本文件 §task-467。

## task-467：终裁 A（可勾 L177，附 D1–D8 强制披露）

- 裁定：翰林院 task-467 在 `17c0b9b`（含 task-466 的探针心跳正对照）终裁判 **A（可勾）**。`docs/roadmap.md:177` 由 task-468 勾选；M9 未完成，`docs/roadmap.md:183` 未达成。
- t462 判 B 的两条依据及消除：
  1. 「4.0.24 插件 payload 内容口径仍有 2 读」：task-463 改按内容口径归一（仅剥白名单内 16-hex 前缀、raw 行数 == 归一命中数）重测，同一命令 4.0.24 插件 `open=0 verify=0`；plain/binstub 仍 `1/1`，无回归。
  2. 「门禁按 basename 过滤，漏计 downloads 副本，证据不可信」：task-463 归一后 downloads 副本与 vendor 副本同桶计数，盲点消除；task-466 再补 `probe-loaded` 心跳正对照，0/0 不再是无探针假绿。
  3. 2.7.2 插件那一次 payload 读由 task-465 把同一 gem 的两次解包收敛为一次：`open 2 → 1`、`verify 0 → 0`。一次 open 即一次 Ruby `extract_files` 载荷解包读，本身不可消。
- 逐子句判定（`docs/roadmap.md:177`）：

  | 子句 | 判定 | 依据 |
  | --- | --- | --- |
  | 承载 spec 字段、依赖、executables、extensions、checksum、平台 | 满足 | task-398 metadata、task-401 checksum/`original_platform`、task-438 `payload_entries`（`src/celerite/install_plan.cr:35-43`，`SCHEMA_VERSION = 4`） |
  | 文件操作 | 满足（D7 口径） | 计划以 `payload_entries` 描述文件操作；计划本身不含安装动作 |
  | 解包共用计划 | **部分** | binstub/installed-spec/扩展构建已共用计划；2.7.2 插件解包仍由 Ruby `extract_files` 执行（`assets/bridge/server.rb:1307`），只复用 `keep_unpacked` 决定，不做 entry 一致性校验 |
  | binstub、installed-spec、扩展构建共用计划 | 满足 | task-422（binstub）、task-398（installed-spec）、task-427（扩展构建） |
  | 末句（禁止同一 `.gem` 被多个 Ruby 调用重复读取） | 满足 | 4.0.24 插件 0/0、plain/fallback/native 1/1、2.7.2 插件 1/0 |

- D1–D8 强制披露（终裁口径）：
  - D1 口径限制：计数来自 `RUBYOPT -r` 探针记录 `Gem::Package` `open/verify`，只覆盖 Ruby bridge 侧。
  - D2 0/0 非零总读取：4.0.24 插件 gem 字节仍被 `installer.cr:442 StaticGemspec.from_gem` 与 `commands_install.cr:982 FileUtils.cp` 读。
  - D3 2.7.2 载荷解包读不可消：`{open=1, verify=0}` 是一次 Ruby `extract_files`（`server.rb:1307`），且不经 `payload_entries` 一致性校验。
  - D4 plain/fallback/native 仍 `{open=1, verify=1}`，站点 `server.rb:1193`。
  - D5 第三方插件 `source.install`（`server.rb:1745-1783`，`:1782` 委派）未测量，不在 L177 证据范围。
  - D6 0/0 曾在 `6d82f6a` 缺探针心跳正对照，已在 task-466 补齐（引用绿灯须在含 task-466 的提交上）。
  - D7 计划不含安装动作（`install_plan.cr:41-43`）。
  - D8 平台/版本限本机 Windows + Ruby 4.0.6/RubyGems 4.0.16 + 2.7.2 参考宿主，未在 POSIX/CI 复跑。
