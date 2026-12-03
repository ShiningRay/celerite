# M9 L177 metadata YAML 交接证据（task-398）

## 1. 结论

- `docs/roadmap.md:177` 的实质一步落地：静态安装计划现在携带从 `metadata.gz` 读出的 gemspec YAML，安装路径把它随 `write_installed_spec` 交给桥；桥优先 `Gem::Specification.from_yaml`，缺失/异常时静默回退 `Gem::Package.new(gem_path).spec`。
- 同一次安装里，旧路径在 `installer.cr:202` 先发一次 `read_gem_spec`（Ruby 读一遍 `.gem` 的 metadata）且丢弃结果，随后 `write_installed_spec` 再由 Ruby 读一遍 `.gem`。本任务删掉前一次调用，改由已解析的静态计划提供 YAML。**每装一个 Static `.gem`，Ruby 侧 metadata 读取少一次。**
- `docs/roadmap.md:176-181` 一行未勾。L177 仍缺 checksum、`original_platform`（计划字段）与文件操作统一承载；`generate_bin_stubs`、`generate_plugins`、`build_extension` 仍以 `gem_path` 为入口各自读包，L183「常规 `.gem` 安装只需要一次元数据读取」未达成。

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

Fallback 的触发面沿用 `StaticGemspec` 的 14 个 code（`unknown_key`、`anchor`、`alias`、`unsupported_tag`、`bad_type`、`not_mapping`、`io_error`、`missing_metadata`、`metadata_too_large`、`corrupt_gzip`、`corrupt_tar`、`duplicate_metadata` 等）。已知夹具里没有 `original_platform` 或 anchor，故真实安装全部走 Static；两个 Fallback 用例的 `.gem` 由真实 `json_pure-2.6.0` 的 metadata 派生（追加 `original_platform` / 把 `name:` 改为 `&anchor`）构造，见 `spec/m9_metadata_yaml_bridge_spec.cr`。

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
- `remove_installed`（`src/celerite/installer.cr:191`）仍走 `read_gem_spec`：它要删 binstub，必须先拿到 `executables`；这条不属安装主路径，未改。
- L177 未承载的字段：checksum（`src/celerite/downloader.cr:160-181` 算出即弃，本任务禁改）、`original_platform`（`ROOT_KEYS` 白名单外）、文件操作；L183「一次元数据读取」仍差这些与上面三处 Ruby 读包。
- `docs/roadmap.md` 的 `:176`-`:181` 全部保持 `- [ ]`，本任务不勾任何一行。

## 9. 未验证项

- 未测真实 RubyGems 版本漂移下的 `from_yaml` 行为：证据只覆盖 Ruby 4.0.6 / RubyGems 4.0.16。
- 未在 Linux/CI 复跑字节等价脚本；本机为 Windows + `C:\msys64` 工具链。
- 未测性能收益（只证明少一次 Ruby 读包调用，未计时）。
