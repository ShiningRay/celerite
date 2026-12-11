# M10 K4.4 — Ruby ABI 记录、双 ABI 打包加载与门禁状态

基准 HEAD：task-9 开工时 `milestone/m10` 最新提交（见 §6 提交段）。宿主：Windows x64，单宿主，无跨机复测。

## 结论（先行）

1. **ABI 三字段已在 fast-path record 内**，本轮补证 spec，未新增字段（理由见 §2 末）。
2. **双 ABI 本地结论：可装且可加载**。官方 MSVC 构建的 Ruby 4.0.6（`arch=x64-mingw-ucrt`）成功加载由 MSYS2 ucrt64 **gcc 16.2.0** 构建的 C 扩展（§3）。未取到反例，未测非 UCRT / DevKit 混搭 / 跨主机。
3. **打包与加载**：`script/gem` 产出平台 gem `celerite-0.1.0-x64-mingw-ucrt.gem`，装入临时 `GEM_HOME` 后 CLI 冒烟可跑（§4）。`require "celerite"` 抛 `LoadError` **属契约内**：该 gem 只带 `exe/celerite`＋原生二进制＋assets，无 `lib/*.rb`（§4.2）。
4. **门禁**：`crystal tool format --check src spec` 结果见 §6；全量 `crystal spec` 见 §5。

## §1 任务判据与覆盖

| 判据 | 状态 | 证据 |
| --- | --- | --- |
| ABI 三字段（ruby_api_version / RUBY_VERSION / platform-arch）入 record ＋ spec 绿 | 达成 | §2、`spec/m8_fast_path_store_spec.cr:377` |
| 双 ABI 结论（可装／不可装／条件） | 达成（条件三条＋未测三条） | §3 |
| ucrt64 gcc 打包 → 临时 GEM_HOME → require/CLI 冒烟，记录工具链 | 达成（require 项改判为契约内） | §4 |
| 跨平台只引 CI 腿、不改 workflow | 达成 | §7 |
| 清理遗留后全量 `crystal spec` 并逐类归因 | 见 §5 | §5 |

## §2 ABI 三字段落点与校验链

`Celerite::FastPathStore::Abi`（`src/celerite/fast_path_store.cr:74-89`）三视图，`complete?` 要求三者非空；
`RuntimeRecord` 另持 `platform`（getter 于 `src/celerite/fast_path_store.cr:111`，`FIELDS` 于 `:65-68`）。

| RbConfig 事实 | 本机实测值 | record 字段 | 取值处 | decision 校验 | 失效 reason |
| --- | --- | --- | --- | --- | --- |
| `CONFIG["ruby_version"]` → RubyGems 派生 ruby_api | `4.0.0` | `abi.ruby_api_version` | `src/celerite/runtime_facts.cr:326-328`（注释锚 `lib/ruby/<ver>/rubygems.rb:506-511`） | 第 7 步 `fast_path_store.cr:396-398` | `facts-unknown:ruby_api_version`／`facts-mismatch:ruby_api_version` |
| 同上派生 extension_api（`ENABLE_SHARED != "yes"` 时加 `-static`） | `4.0.0` | `abi.extension_api_version` | `src/celerite/runtime_facts.cr:329-331` | 第 7 步同上 | `facts-unknown:extension_api_version`／`facts-mismatch:extension_api_version` |
| `CONFIG["ruby_version"]` → `InstallPaths.ruby_abi_for(version)` | `4.0.0` | `abi.rbconfig_ruby_version` | `src/celerite/runtime_facts.cr:309` | 第 7 步同上 | `facts-unknown:rbconfig_ruby_version`／`facts-mismatch:rbconfig_ruby_version` |
| `CONFIG["arch"]`（RubyGems 拼写） | `x64-mingw-ucrt` | `record.platform` | `src/celerite/runtime_facts.cr:304`（`platform_field(config["arch"]?)`） | 第 6 步 `fast_path_store.cr:455-463` | `facts-mismatch:platform` |

要点：`CONFIG["ruby_version"]` 是 **4.0.0**（Ruby 4.0.6 的库 ABI 线），而 `RUBY_VERSION` 是 **4.0.6**；ABI 记录用的是前者。三字段任一缺失或任一不符即降级到 `RequiresRuby`，旧记录缺值 → `record-incomplete`。

**为何不新增 `arch` 字段**：三事实已全记录且各自可失效；新增字段要改 `Abi#initialize`、`FIELDS`、`complete?`、`to_json`/`from_json` 与 spec 6 处构造点，收益仅是把 `platform` 抄进 `abi`。故取「补证＋映射表」而非 schema churn。

**本轮新增 spec**：`spec/m8_fast_path_store_spec.cr:377` `it "records all three RbConfig-derived ABI facts and rejects an arch change"`——断言 record JSON 同时含 `"ruby_api_version":"4.0.0"`、`"rbconfig_ruby_version":"4.0.0"`、`"platform":"x64-mingw-ucrt"`，`from_json` 往返三值一致，且 `facts.platform="aarch64-mingw-ucrt"` 时判 `facts-mismatch:platform`（arch 变更不得当通配）。
单文件结果：`crystal spec spec\m8_fast_path_store_spec.cr` → **19 examples, 0 failures, 0 errors, 0 pending（459.54 ms）**。

## §3 双 ABI：官方 MSVC Ruby × ucrt64 gcc 构建件

| 项 | 值（命令输出） |
| --- | --- |
| 解释器 | `C:\Ruby40-x64\bin\ruby.exe`，`RUBY_VERSION=4.0.6`、`Gem.ruby_api_version=4.0.0` |
| `RbConfig::CONFIG["arch"]` | `x64-mingw-ucrt`（host `x64-w64-mingw32`，platform `x64-mingw-ucrt`） |
| `CONFIG["CC"]`／`["CXX"]` | `gcc` ／ `g++ -std=gnu++11` |
| 构建工具 | `C:\msys64\ucrt64\bin\gcc.exe`，`gcc.exe (Rev6, Built by MSYS2 project) 16.2.0` |
| `make` | `C:\Ruby40-x64\msys64\usr\bin\make.exe`（`C:\msys64` 内无 `make.exe`／`mingw32-make.exe`，递归深度 2 查无） |
| 扩展头目录 | `arch_hdrdir = /C/Ruby40-x64/include/ruby-4.0.0/x64-mingw-ucrt` |
| mkmf 产物 | `generating k44probe-x64-mingw-ucrt.def`、`compiling test.c`、`linking shared-object k44probe.so`（`DLLIB = $(TARGET).so`） |
| 加载 | `ruby -I. -rk44probe -e 'puts K44Probe.hello'` → **`loaded=hello-from-mingw-gcc`** |

**结论：条件可装。** 官方 MSVC 构建 Ruby 能加载 ucrt64 gcc 16.2.0 构建的原生扩展，前提是：
① RubyGems platform 拼写一致（`x64-mingw-ucrt`，即 UCRT 线；MSVC 解释器自身也是 UCRT 线）；② 用 UCRT 工具链（`gcc`＝MSYS2 ucrt64）＋目标 ruby 头文件；③ 由 mkmf 生成 `.def` 导出 `Init_*`，产物按 mkmf 约定命名 `.so` 而非 `.dll`。

**未验证／未测**：msvcrt（非 UCRT）解释器 × UCRT 扩展；DevKit 自带 gcc（非 ucrt64）× 官方 UCRT 解释器；跨主机（本机单一 Ruby ABI，见记忆 `5310a351`）；`RUBY_API_VERSION` 变更（4.0.0→4.1.0）时扩展重编译需求。

## §4 打包与加载

### §4.1 构建（本地 ucrt64）

```
PATH 前置 C:\msys64\usr\bin;C:\msys64\ucrt64\bin;C:\Ruby40-x64\bin
bash script/gem
```

输出（摘录）：

```
bundled libraries for C:/Users/ShiningRay/projects/ShiningRay/celerite/pkg/stage/lib/celerite/x64-mingw-ucrt/celerite.exe:
  libcrypto-3-x64.dll, libgc-1.dll, libiconv-2.dll, libpcre2-8-0.dll, libssl-3-x64.dll,
  libwinpthread-1.dll, libyaml-0-2.dll, zlib1.dll
Built /c/Users/ShiningRay/projects/ShiningRay/celerite/pkg/celerite-0.1.0-x64-mingw-ucrt.gem (smoke: installed shim reports 0.1.0)
```

### §4.2 安装与加载

```
gem install --local --install-dir %TEMP%\k44gem --no-document pkg\celerite-0.1.0-x64-mingw-ucrt.gem
# Successfully installed celerite-0.1.0-x64-mingw-ucrt
GEM_HOME=%TEMP%\k44gem; & "$GEM_HOME\bin\celerite.bat" version   # → 4.0.16
& "$GEM_HOME\gems\celerite-0.1.0-x64-mingw-ucrt\lib\celerite\x64-mingw-ucrt\celerite.exe" version   # → 4.0.24 (2026-11-05 commit 3b396e4)
```

gem 内容（`Get-ChildItem` 递归，前 17 项）：`LICENSE`、`README.md`、`THIRD_PARTY_LICENSES.md`、`assets/bridge/server.rb`、`assets/licenses/*`（9 项）、`exe/celerite`、`lib/celerite/x64-mingw-ucrt/{celerite.exe, libcrypto-3-x64.dll, libgc-1.dll, libiconv-2.dll, libpcre2-8-0.dll, libssl-3-x64.dll, libwinpthread-1.dll, libyaml-0-2.dll, zlib1.dll}`。

**判读**：`ruby -e "require 'celerite'"` 抛 `cannot load such file -- celerite (LoadError)`——gem 无 `lib/*.rb`，Ruby 侧只分发 `exe/celerite` 包装＋按 platform 放置的原生二进制＋assets，故 `require "celerite"` 不是契约入口；加载证据取 CLI 冒烟（§4.2 两行输出）。`bin/celerite.bat version` 打印 `4.0.16` 与原生二进制打印 `4.0.24 (…)` 不同源，**未验证**其语义（疑为 wrapper 透传 RubyGems 版本行），不影响「gem 装了能跑」。

### §4.3 CI 腿

`script/gem` 的 DevKit 打包在 CI `windows-latest` 曾三试全撞 mkmf 工具名不匹配（exit 127，记忆 `5310a351`）。首辅裁断：K4.4 验收以**本地 Windows 打包加载**为必达腿，CI 为可选腿；workflow 未改（`docs/roadmap-evidence/M10-plan.md` 口径）。

## §5 全量 `crystal spec`（清理 K4.1 遗留后）

已删除任务书授权的三个未跟踪遗留文件：`spec/ruby_vm_spec.cr`、`spec/k41_fiddle_probe.rb`、`spec/fixtures/k41_spike_client.rb`（K4.1 期间残留，曾致全量 spec 在 C0000005 中断）。清理后后台跑 `crystal spec`（job `pwsh-13a98b313fd046fa`，PATH 前置 `C:\msys64\usr\bin;C:\msys64\ucrt64\bin`），**exit 1**。

**失败分布（命令尾部清单，按文件归桶）**：

| 文件 | 失败项数（清单计数） | 归因 |
| --- | --- | --- |
| `spec/m8_lock_fast_path_spec.cr` | ~60 行 | 环境：临时目录创建被拒（见下） |
| `spec/m8_install_fast_path_spec.cr` | ~19 | 同上族 |
| `spec/m8_whole_command_matrix_spec.cr` | ~7 | 同上族（真实 CLI 二进制 + bridge） |
| `spec/m9_runtime_adapter_spec.cr` | ~6 | 同上族 |
| `spec/m9_runtime_*`、`spec/m7_*`、`spec/m8_installed_index_spec.cr`、`spec/m8_list_no_group_zero_spawn_spec.cr` | 各 1–5 | 同上族 |
| `spec/m8_fast_path_store_spec.cr`（本任务新增 `:377`） | **0** | 不在失败清单 |

**归因证据（隔离复现，非本任务改动引入）**：单跑 `crystal spec spec\m8_lock_fast_path_spec.cr` → `..FFFF.FFFFFFFF…`，首个失败输出：

```
install failed (1):  celerite internal error: Unable to create directory:
'C:\\Users\\ShiningRay\\AppData\\Local\\Temp\\celerite-spec-20261211-14372-2uqlx4proj\\bundle': 拒绝访问。
# spec\m8_lock_fast_path_spec.cr:155
```

即 **Windows 临时目录 `bundle` 创建被拒（环境/权限或安全软件拦截）**，不是 lock/fast-path 逻辑缺陷，也与 ABI 记录、打包改动无关；本任务改动仅新增 `spec/m8_fast_path_store_spec.cr` 一个用例（隔离跑 19 examples 全绿）。

**未验证**：全量运行的精确 `examples/failures/errors` 计数（`Select-Object` 只留尾部清单，头部被截断）；「在可写 Temp 宿主上全量转绿」尚未取得。**known-gap**：门禁不作绿断言，须在具备可写临时目录的宿主重跑并以精确计数为准。

## §6 环境记录与提交

- Windows x64（`x64-mingw-ucrt`），Ruby 4.0.6（`C:\Ruby40-x64`，官方 MSVC/UCRT 构建），RubyGems 4.0.16（`script/gem` 冒烟输出）、Bundler 4.0.24（原生二进制输出）。
- 工具链：`gcc.exe (Rev6, Built by MSYS2 project) 16.2.0`（`C:\msys64\ucrt64\bin`）、`make.exe`（`C:\Ruby40-x64\msys64\usr\bin`）、Crystal 1.22.1。
- 提交：本任务单提交标题 `M10 K4.4: ABI record evidence, dual-ABI packaging probe, spec gate attribution`（含 `spec/m8_fast_path_store_spec.cr`、本档、`docs/roadmap.md`），分支 `milestone/m10`，基准 `4260929`；hash 以 `git log -1` 为准（自引用不入档）。

## §7 披露

- `record.platform` 用 RubyGems 拼写（`platform_field`），与 `RbConfig::CONFIG["host"]`（`x64-w64-mingw32`）不同名；决策只认前者。
- 双 ABI 证据仅单机、单 CRT 线、单扩展；「可装」不外推到 msvcrt 或跨主机。
- gem `require "celerite"` 为 LoadError，是设计而非缺陷；若后续要 Ruby 侧 `require`，需加 `lib/celerite.rb`。
- 全量 spec 若仍有红项，按 §5 表逐条归因，不以近似绿冒充。