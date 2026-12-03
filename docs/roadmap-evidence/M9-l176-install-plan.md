# M9 L176 安装计划不可变证据（task-395）

## 1. 结论

- task-393（`d118a19`）的 `InstallPlan` 只在构造期 `dup`，getter 直接返回内部数组；调用方可用 `plan.executables << "x"`、`plan.dependencies[0].requirements << ">= 9"` 改到内部状态，且 `copy = plan` 的 struct 拷贝与原件共享数组。大理寺卿 dalisi-qing-24 已实测指出该缺陷。
- task-395 把 `InstallPlan` 与 `Dependency` 改为「入参复制 + 每次 getter 返回副本」。三处缺陷均被堵住，且 `StaticGemspec` 调用点零改动。
- 本任务只改 3 文件：`src/celerite/install_plan.cr`、`spec/static_gemspec_spec.cr`（纯追加 3 例）、本文件；`src/celerite/static_gemspec.cr` 未改。
- `docs/roadmap.md:176` 仍为 `- [ ]`，L176 不可勾：`InstallPlan` 仍未接入安装路径。（已被 task-404 取代，见 `docs/roadmap-evidence/M9-l176-closure-audit.md`）

## 2. 缺陷复现（修复前 `d118a19`）

临时探针 `.tmp-t395/probe.cr`（提交前删除）：

```crystal
require "../src/celerite/install_plan"
plan = Celerite::InstallPlan.new(name: "demo", version: "1.0.0",
  executables: ["bin/demo"],
  dependencies: [Celerite::InstallPlan::Dependency.new("dep", "runtime", [">= 1.0"])])
plan.executables << "injected"
plan.dependencies[0].requirements << ">= 9"
copy = plan
copy.executables << "copied"
puts "executables=#{plan.executables}"
puts "requirements=#{plan.dependencies[0].requirements}"
puts "same_array_object=#{plan.executables.object_id == copy.executables.object_id}"
```

`crystal run .tmp-t395/probe.cr`（PATH 前置 `C:\msys64\usr\bin`）修复前原文：

```text
executables=["bin/demo", "injected", "copied"]
requirements=[">= 1.0", ">= 9"]
same_array_object=true
```

修复后同一探针原文：

```text
executables=["bin/demo"]
requirements=[">= 1.0"]
same_array_object=false
```

## 3. 不可变实现（`src/celerite/install_plan.cr`，104 行）

- 策略：内部仍存 `Array`，**构造时 `dup`、getter 每次返回 `.dup`**。调用方拿到的永远是副本，`<<`、`[]=`、`clear` 只作用于副本，无法影响内部。
- `Dependency` 由 `record` 改为显式 `struct`（`:26-37`）：`initialize` 复制 `requirements`（`:30-32`），`requirements` getter 返回副本（`:34-36`）。`record` 生成的 `copy_with`/`clone` 已随之移除；全仓 `*.cr` 检索 `copy_with|\.clone\b` 无命中，无调用点受影响。
- `InstallPlan` 的五个数组 getter 均返回副本：`executables`（`:55-57`）、`extensions`（`:59-61`）、`require_paths`（`:63-65`）、`dependencies`（`:67-69`）、`licenses`（`:71-73`）。
- 构造期仍复制入参：`:89-92` 复制四个字符串数组，`:93-95` 对每个 `Dependency` 重建（其构造再复制一次 `requirements`）。
- 字段：`schema_version`（`:20`、`:88`）、`name`/`version`/`platform`/`bindir`（`:45-50`）、派生 `full_name`（`:96-100`）、`required_ruby_version`/`required_rubygems_version`（`:51-52`）、`has_native_extensions`（`:53`、`:101`）。类型与构造签名未变。
- 为什么不用 `Tuple`/`StaticArray`：那会改变 getter 的返回类型；既有 spec 直接对返回值做 `Array#dup`、`#map`、`#clear`、与 `Array(String)` 做 `eq`，`StaticGemspec` 也按 `Array(...)` 构造。任务禁止改调用点，故保留 `Array(...)` 返回类型、以复制换不可变。代价是每次读取 O(n) 复制；计划只含少量小数组，可接受。
- `copy = plan` 仍会发生 struct 浅拷贝、两个实例内部引用同一数组；但外部只能经 getter 访问，而 getter 返回副本，故该共享不可达、不可改（spec 第 3 例实测）。
- 值语义保持：`Struct#==` 与 `Struct#hash(hasher)` 仍按全部实例变量（含内部数组内容）比较，与 `record` 版一致。`full_name`、`has_native_extensions`、既有 20 例断言语义均未变。

## 4. 与 `StaticGemspec` 的分工

- `StaticGemspec` 负责「证明静态」：用 `YAML::PullParser` 拒绝 alias/anchor、非白名单键、超深/超量集合、错误类型与标签，成功产出 `Status::Static` + `InstallPlan`，否则 `Status::Fallback` + `code`/`detail`（`src/celerite/static_gemspec.cr:18-30`、`:78-92`）。
- `GemPackage`（`src/celerite/gem_package.cr`）负责只读容器扫描与 `metadata.gz` 解压，提供 `io_error`/`corrupt_tar`/`metadata_too_large`/`duplicate_metadata`/`missing_metadata`/`corrupt_gzip` 六个结构级 code；`StaticGemspec.from_gem` 原样透传（`src/celerite/static_gemspec.cr:94-111`）。
- `InstallPlan` 是纯数据边界：不读文件、不解析 YAML、不产生回退码，只接收已验证字段。构造点唯一：`src/celerite/static_gemspec.cr:277-289`；依赖构造点 `:557-558`。
- 因此不可变性属于数据模型自身保证，不依赖 `StaticGemspec` 的调用纪律；未来其它构造方同样受保护。

## 5. 未接 `installer.cr`

- 安装路径仍走 Ruby bridge：`src/celerite/installer.cr:433-435` 的 `read_spec` 调用 `@bridge.read_gem_spec(gem_file)`（`:434`）。
- `InstallPlan` 在 `src` 内的引用仅 `static_gemspec.cr` 与 `src/celerite.cr` 的 require；`installer.cr`、`install_fast_path.cr`、`gem_package.cr` 均未消费它。
- 故本次只是把数据模型改成真不可变，不改变安装行为，也没有端到端安装收益；L176 仍不可勾。（已被 task-404 取代，见 `docs/roadmap-evidence/M9-l176-closure-audit.md`）

## 6. 已知限制（沿用 task-393 口径）

- `original_platform` 不在 `ROOT_KEYS`（`src/celerite/static_gemspec.cr:43-50`）。RubyGems 会为 legacy 平台（如 `mswin32`）写该键；此类 gemspec 会命中 `unknown_key` 回退（`:252-255`），覆盖收窄但 fail-closed，不会误判为静态。
- `signing_key` 只接受空值：非空或带标签一律 `unsupported_tag` 回退（`src/celerite/static_gemspec.cr:410-422`）；该值不解析、不复制。
- tar 扩展头 `L`/`x`/`g` 在结构扫描直接判 `corrupt_tar` fail-closed（`src/celerite/gem_package.cr:67-73`）；`Tar.each_entry` 本身支持这些头（`src/celerite/tar.cr:44-59`），两遍扫描口径差异被刻意收窄为「不支持即回退」。RubyGems 只写 plain ustar，正常 `.gem` 不受影响。
- 每次 getter 复制意味着 `plan.executables.object_id` 不稳定；这是有意行为，调用方不应缓存数组身份。代码注释已声明（`src/celerite/install_plan.cr:5-13`）。
- 不可变性只覆盖公开 API。`Dependency` 的 `Struct#==`/`hash` 读取内部数组，仍为内容比较；未提供绕过 getter 的写入口。
- task-395 核验 caveat：task-395 把 `InstallPlan::Dependency` 由 `record` 改为显式 `struct` 以实现深度不可变，record 自动生成的 `clone` 随之消失；仓库内当前无调用点（`git grep -nE "copy_with|\.clone\b" -- "*.cr"` 无命中），若后续出现调用方需补回或改用 `dup`。

## 7. 新增 spec（`spec/static_gemspec_spec.cr`，+51/−0）

- `:348-363` `does not let callers mutate executables through the getter`：`returned = plan.executables; returned << "bin/injected"` 后断言 `plan.executables == ["bin/demo"]`；并断言两次读取 `object_id` 不同（副本证据）。
- `:365-379` `does not let callers mutate dependency requirements through the getter`：对 `returned.first.requirements` 追加 `">= 9"`、对 `returned.clear` 后，断言 `plan.dependencies.size == 1`、原 requirements 仍 `[">= 1.0"]`，两次读取 `object_id` 不同。
- `:381-397` `keeps a struct copy from mutating the original through getters`：`copy = plan` 后经 `copy` 的 getter 追加 executables 与 requirements，断言 `plan` 与 `copy` 读取值均为原值（struct 拷贝共享内部数组，但 getter 副本使其不可达）。
- 既有 20 例（`:138-346`）一行未改；新增 3 例后共 23 例。

## 8. 门禁（本任务实跑原文）

- `crystal tool format --check src spec` → 无输出，EXIT 0。
- `crystal spec spec/static_gemspec_spec.cr` → `23 examples, 0 failures, 0 errors, 0 pending`（`Finished in 46.21 milliseconds`），EXIT 0。
- `crystal spec spec/gem_package_spec.cr` → `8 examples, 0 failures, 0 errors, 0 pending`（`Finished in 28.79 milliseconds`），EXIT 0。
- `shards build` → `I: Dependencies are satisfied`、`I: Building: celerite`，EXIT 0；仅 2 条既有 deprecation：`src/celerite/cli/commands_install.cr:2159:43`、`:2222:20` 的 `File.executable?`。
- `git diff --check` → 无输出，EXIT 0。
- `ruby script/compat-claims-index --check` → `compat-claims: 304 claims, index up to date`，EXIT 0。

## 9. 未验证项

- 未跑全量 `crystal spec`；本结论只覆盖上述 2 个 spec 文件。
- 未跑 CI；仅 Windows 本机 `Crystal 1.22.1 [23828b0a40] (2026-10-23)`、target `x86_64-w64-windows-gnu`。
- 未接 `installer.cr`，无端到端安装差分，也未验证 `InstallPlan` 在真实安装流程中的消费方式。
- 未对 getter 复制做基准/内存测量；「开销可接受」只有数组规模的结构性论证。
- `original_platform` 的 legacy 平台回退只有代码路径推断，未用真实 legacy `.gem` 夹具实测 `unknown_key`。
- 未新增 `requirements`/`executables` 的构造入参别名用例之外的并发写测试；不可变性以单线程 API 契约为限。

## 10. 提交信息

- 基线：`HEAD == origin/main == d118a19233a32c65e6919bd277ba23cc0d46e11c`（`git rev-parse`）。
- 本文件与修复同一提交入库，提交标题 `refactor(m9): make install plan deeply immutable (task-395)`；实际 SHA 以 `git log --grep task-395` 为准。
- 范围核验（提交后）：`git show --name-only HEAD` 应恰为上述 3 文件；`git show HEAD -- src/celerite/static_gemspec.cr docs/roadmap.md` 应为空。
