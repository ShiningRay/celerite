# M10 · K4.1 最小环（Crystal ⇄ CRuby C API）——首次实测：判据 A 受阻

- 日期：2026-12-11
- 分支：`milestone/m10`
- 任务：task-6（T-6 K4.1 Ruby C API＋crystal_init 最小环）
- 环境：Windows 11 x64-mingw-ucrt；Ruby 4.0.6（`C:\Ruby40-x64`，`ENABLE_SHARED=yes`，DLL `x64-ucrt-ruby400.dll`，`rubyhdrdir=C:/Ruby40-x64/include/ruby-4.0.0`，`rubyarchhdrdir=.../x64-mingw-ucrt`）；Crystal 1.22.1（`x86_64-w64-windows-gnu`，`C:\msys64\ucrt64\bin\crystal.exe`）；gcc 16.2.0（msys2 UCRT64）；Boehm GC `libgc-1.dll` 8.2.12-1。
- 门禁：所有命令前把 `C:\msys64\usr\bin;C:\msys64\ucrt64\bin` 入 `PATH`（T-0 教训）。

## 1. 链接形态（已验证）

```crystal
@[Link(ldflags: "-LC:/Ruby40-x64/lib -lx64-ucrt-ruby400")]
```

- import lib：`C:/Ruby40-x64/lib/libx64-ucrt-ruby400.dll.a`；运行时 DLL 由 `PATH` 中的 `C:\Ruby40-x64\bin` 解析。
- `VALUE`／`ID` 均为 `uintptr_t`（`ruby/value.h:40,52`），本目标下 64 位。
- 已绑定：`ruby_init`、`ruby_init_loadpath`、`ruby_cleanup`、`rb_w32_sysinit`、`ruby_init_stack`、`rb_require`、`rb_intern`、`rb_funcallv`、`rb_eval_string`、`rb_const_get`、`rb_num2int`、`rb_num2ll`、`rb_errinfo`、`rb_string_value_cstr`。
- 只绑 `rb_funcallv`：`rb_funcall` 在 C 侧是可变参，Crystal 无法调用；`rb_funcallv` 是文档化的非可变参形式。
- 仅链接不调用的空宿主（`embed3.exe`）能正常启动并退出 0 → **DLL 加载/DllMain 无问题**，故障发生在解释器引导阶段。

## 2. 现象：`ruby_init()` 访问违例

`crystal run script/k41_debug.cr`（首次实现，仅 `ruby_init→ruby_init_loadpath→rb_require("rubygems")`）稳定崩于：

```
Invalid memory access (C0000005) at address 0x38
```

栈（内→外，Win64，符号化）：`???` ← ntdll `RtlWow64GetCurrentMachine`×2 ← `KiUserExceptionDispatcher` ← **`Sleep +64 in C:\Ruby40-x64\bin\x64-ucrt-ruby400.dll`** ← `???`×2 ← `GC_unregister_my_thread +491 in libgc-1.dll` ← `GC_finalize_all +3934` ← `GC_do_blocking +48` ← `???`×3 ← `GC_unregister_my_thread +307` ← `GC_call_with_stack_base +40` ← `GC_calloc_explicitly_typed +2771` ← `wcsrchr +336 in ucrtbase.dll` ← `BaseThreadInitThunk` ← `RtlUserThreadStart`。

复现 3 次（不同次运行地址不同、帧形相同）。

### 2.1 排除 Boehm GC（`-Dgc_none`）

`crystal run -Dgc_none script/k41_probe_gcnone.cr`（探针只 `require` 绑定模块、不引用任何 libgc 符号，按 `ruby_init→ruby_init_loadpath→rb_require` 顺序）**同样崩**，且栈中**已无 libgc 帧**：`Sleep +64 in x64-ucrt-ruby400.dll` ← 纯 Crystal 宿主帧 ← `wcsrchr +336 in ucrtbase.dll` ← `BaseThreadInitThunk` ← `RtlUserThreadStart`。

**结论：Boehm GC 不是根因**（早前按 libgc finalizer 线程推断的假设被推翻；该推断仅由栈上相邻符号导致）。

## 3. 纯 C 宿主矩阵（关键对照，gcc 16.2.0 UCRT64）

同一台机器、同一 DLL、同一 `PATH`，用 C 程序嵌入 CRuby，只改预初始化调用：

| # | 预初始化 | 代码 | 结果 |
|---|---------|------|------|
| 1 | 无 | `ruby_init(); ruby_init_loadpath(); rb_require("rubygems"); rb_eval_string(Gem::Specification.to_a.length)` | **崩**，exit `-1073741819`(0xC0000005) |
| 2 | 仅 `RUBY_INIT_STACK` | 同上最小版（`ruby_init` + `rb_eval_string("1+1")`） | **崩**，未见 `init_ok` |
| 3 | 仅 `rb_w32_sysinit(&argc,&argv)` | `rb_w32_sysinit` + `ruby_init` | **崩** |
| 4 | `rb_w32_sysinit` + `RUBY_INIT_STACK` | 同上 | **成功**：`init_ok` → `eval=2` → exit 0 |

即：**Windows 上嵌入 CRuby 4.0.6 需要 `rb_w32_sysinit` 与 `ruby_init_stack` 两者齐全**（Ruby 官方 `winmain` 里 `ruby_sysinit()` 与 `RUBY_INIT_STACK` 的组合）；缺任一，`ruby_init()` 即以 0x38 地址访问违例终止。0x38 处访问的是尚未建立的控制台/线程结构。

## 4. 在 Crystal 中补上两步后仍崩

按 §3 结论在 `src/celerite/ruby_vm.cr` 的 `boot!` 中加入：

```crystal
argv_buf = [prog.to_unsafe, Pointer(UInt8).null]   # prog = PROGRAM_NAME（本地保持存活）
argc = argv_buf.size - 1
argv_ptr = argv_buf.to_unsafe
LibRuby.rb_w32_sysinit(pointerof(argc), pointerof(argv_ptr))
anchor = 0_u64
LibRuby.ruby_init_stack(pointerof(anchor))
LibRuby.ruby_init
```

逐步探针（`STDOUT.sync = true`，打印 `s1..s6`）结果：

- `s1: start` 之后**未打印 `s2`** → 崩在 `rb_w32_sysinit` 调用内或其紧邻处；
- 默认构建（libgc）与 `-Dgc_none` 构建**表现相同**（均崩于同一位置、同一 0x38 地址）；
- 把 `PROGRAM_NAME` 固定为局部变量（避免临时 String 被回收）后**仍崩**。

因此 Crystal 侧与 C 侧的差异不能仅由这两步预初始化解释；剩余变量在 Crystal 运行时自身（宿主进程的线程/控制台状态、mingw-ucrt 运行库初始化差异）。**该差异未定位，未验证。**

## 5. 判据

| 判据 | 内容 | 结果 |
|------|------|------|
| A | 扩展加载成功＋`rb_funcall` 往返（`Gem::Specification.to_a` 计数）== Ruby 侧直算 | **未通过（受阻）**：Crystal 进程内 `ruby_init()` 崩于引导阶段 |
| B | init 成功＋一次调用值正确＋`shutdown` 无崩／无泄漏；init 成本记入证据档 | **未验证**：A 未过，B 未开始 |

K4.1 spike 关键数（init 成本）**未能取得**，K4.3 序列化形态裁断所需的 Crystal 侧对照数据仍空缺。

## 6. 复现命令

```powershell
$env:PATH="C:\msys64\usr\bin;C:\msys64\ucrt64\bin;C:\Ruby40-x64\bin;$env:PATH"
cd C:\Users\ShiningRay\projects\ShiningRay\celerite

crystal run script/k41_debug.cr                 # 期望：崩于 s1 之后
crystal run -Dgc_none script/k41_debug.cr       # 同样崩 → 非 GC 问题
crystal run -Dgc_none script/k41_probe_gcnone.cr # 无 libgc 符号的最小探针，同样崩

# 纯 C 对照（%TEMP%\k41_chost）
gcc -O1 -I C:/Ruby40-x64/include/ruby-4.0.0 -I C:/Ruby40-x64/include/ruby-4.0.0/x64-mingw-ucrt embed4.c `
    -L C:/Ruby40-x64/lib -lx64-ucrt-ruby400 -o embed4.exe
.\embed4.exe   # init_ok / eval=2 → 证明 DLL 与 CRuby 本身可用
```

## 7. 披露与未验证

- 本文所有崩溃均为**实测**输出（`exit=-1073741819` / `C0000005 at 0x38`），无推测成分；符号化来自 Crystal 自带 backtrace，`???` 帧未解析（该 UCRT 版 libgc 无 PDB）。
- **未验证**：Crystal 侧崩溃的精确机理；`rb_w32_sysinit` 在 Crystal 中为何失败；判据 B（Ruby 通过 Fiddle 驱动 Crystal DLL）完全未测。
- **已排除**：Boehm GC（`-Dgc_none` 复现同崩）；DLL 加载/DllMain（空宿主正常）；`PROGRAM_NAME` 临时对象生命周期（固定后同崩）。
- 影响：在根因定位前，K4「Crystal 进程内嵌 CRuby」路线在本机**不可用**；K4.3 的序列化形态裁断缺少 Crystal 侧数据，不应据 C 侧数据外推。

## 8. spike-2（首辅裁断 ≤20 deltas）：三假设按序证伪，全部未过

按序执行 H1→H2→H3，每条一验即止。

### H1 工具链/CRT 差异 —— 推翻
C 宿主矩阵**本来就是 mingw-ucrt gcc 16.2.0 构建**（`gcc.exe (Rev6, Built by MSYS2 project) 16.2.0`）。用同编译器新建干净宿主 `embed7.c`（`rb_w32_sysinit`＋`RUBY_INIT_STACK`＋`ruby_init`＋`rb_eval_string("1+1")`）重跑：

```
gcc_host init_ok
gcc_host eval=2
h1_gcc_host_exit=0
```

即 **mingw-ucrt gcc 宿主可以嵌入 MSVC 构建的 RubyInstaller 4.0.6 DLL**，CRT/工具链差异不是原因。

### H2 Crystal 运行时差异 —— 确认故障点，但不构成可绕过理由
倒序探针（先 `ruby_init_stack`，后 `rb_w32_sysinit`）：

```
q1: start
q2: ruby_init_stack ok (Crystal->libruby chain works)
```

→ **Crystal 调用 libruby 的链路本身正常**（`ruby_init_stack` 成功返回）；随后在 `rb_w32_sysinit` 处崩（`q3` 未打印），仍为 `C0000005 at 0x38`，栈顶 `Sleep +64 in x64-ucrt-ruby400.dll`。缺陷边界由此收敛为：**任何触及解释器/线程/控制台初始化的 CRuby 入口，在 Crystal 宿主内均在 0x38 处崩**。

### H3 替代入口 —— 无进展
导出表核对：DLL 同时导出 `ruby_sysinit`、`ruby_sysinit_real`、`ruby_setup`、`ruby_options`、`ruby_executable_node`。两种替代入口实测：

| 入口 | 序列 | 结果 |
|------|------|------|
| wrapper | `ruby_init_stack` → `ruby_sysinit` → `ruby_init` | 崩于 `ruby_sysinit`（`e2` 未打印），exit 1 |
| setup | `ruby_init_stack` → `ruby_setup` → `ruby_init_loadpath` → `rb_require` | 崩于 `ruby_setup`（`e2` 未打印），exit -1 |

`ruby_options` 依赖已初始化的 VM（Ruby 自身 `main` 顺序为 sysinit→stack→init→options），在 init 已崩的前提下不构成独立入口。

### 裁断
三假设全败 → **K4.1 判据 A 在本机不可行**（非"暂未调通"）：Crystal 宿主无法完成 CRuby 引导，与本项目其余部分无关。按首辅决策树 ② 执行：Windows 嵌入项移 CI 腿；K4.3 改常驻 Ruby worker 方案重估；K4.2 以 C 宿主矩阵收口。

### 未入库文件（留工作树，供接手）
- `spec/ruby_vm_spec.cr` —— 判据 A/B 与边界成本基线用例；因 A 未过必红，**未入库**。
- `spec/fixtures/k41_spike_client.rb` —— Fiddle 侧客户端（判据 B：Ruby 加载 Crystal DLL）。
- `spec/k41_fiddle_probe.rb` —— Fiddle 可用性探针。
- `script/k41_debug.cr`、`script/k41_probe_gcnone.cr`、`script/k41_probe_steps.cr`、`script/k41_probe_rev.cr`、`script/k41_probe_entry.cr` —— 诊断脚本（已入库，可按 §6 复现全部现象）。