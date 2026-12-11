# M10 评估方案与任务排期（task-740/741）

- 落档日：2026-12-10。方案全文：翰林院编修 task-740（七节）；首辅裁断：task-741 分派书，采纳全部七节。
- 行号口径：本文所有 `path:line` 引行号一律用 `git show HEAD:<path>` committed blob 口径，基准 HEAD = `a44cef5`；落档提交 `786bc0f`（task-741），caveat 修复 `0d56d92`（task-743）；本文件以 `0d56d92` 为准；行号不受影响（`docs/roadmap.md:199` 为行内追加、`docs/roadmap-evidence/M10-decision.md` §7 为末尾追加）。
- 状态：M10 仍「部分评估」。`docs/roadmap.md:192-195` 四行保持未勾；不宣称「M10 完成」或「评估后否决」。
- 首辅裁断要点：① 前置处置 (b)+(c)——放宽 `docs/roadmap.md:188`「仅在 M8/M9 后」前置，先做 K4 spike；叠加 K4.0＝installed_specs 内部分解作前置；M8/M9 收口并行不阻塞 K4。② K4 单热点选 `installed_specs`。③ 排期 K4.0→K4.1→K4.2→K4.3→K4.4→(K5∥K6)→K7，关键路径 **100–192 h**，总 K4–K7 **124–232 h**（细化任务表为准，`M10-decision.md:72` 粗估作废；原 96–184 h / 120–224 h（decision:72-77 口径）被细化任务表取代）。④ 本机不可做项（双 ABI、YJIT、跨平台打包）明记→CI 腿，不本机硬做。⑤ `:192-195` 保持未勾。⑥ 重开 task-730「不进入 K4」理由记录（`docs/roadmap.md:199`＋`M10-decision.md` §7 原位追加）。

七问与节对照：①②④→§1；③→§2；⑤→§3；⑥⑦→§4/§5；收益上界重算→§6；未验证清单→§7。

## 1. 评估结论（七问①②④）

### Q1（①）边界是否主瓶颈 → 否（按实测口径）

M4 compat（N=5 中位，wall_external 1564.4 ms）分解：

| 段 | 值 | 占比 | 口径 |
| --- | ---: | ---: | --- |
| candidate-fetch | 788.3 ms | 50.4% | Crystal 侧 PhaseTrace |
| bridge-handshake | 429.0 ms | 27.4% | 实测 |
| gemfile-eval | 80.0 ms | 5.1% | 实测 |
| resolution | 1.4 ms | 0.1% | 实测 |
| install-plan | 0.4 ms | — | 实测 |
| io-write | 0.1 ms | — | 实测 |
| finalize | 0.9 ms | — | 实测 |
| unaccounted | 264.3 ms | 16.9% | 推导（＝process_boundary 109.5＋其余 154.8） |
| process_boundary | 109.5 ms | 7.0% | 推导 |

Σ内部段 1299.2 ms、wall_in_process 1454.8 ms。边界归因＝bridge-handshake 27.4%（实测）＋process_boundary 7.0%（推导）＝34.4%；generously 把 unaccounted 16.9% 全归边界则上界≈44.3%（16.9% 已含 process_boundary 7.0%，不重复计；`M10-measurements.md:288` 口径 unaccounted＝wall−Σ内部段−finalize 已含 process_boundary，`:290`：154.8+109.5=264.3），但 unaccounted 未分解不能坐实。最大单段 candidate-fetch 50.4% 是 Crystal 原生，嵌入 Crystal 进 Ruby 不消除它。

### Q2（②）M5 上界是否覆盖 candidate-fetch → 不覆盖

M5 上界=(spawn+handshake)/wall＝首 RPC 返回时延/wall；分子只覆盖首 RPC 时延，不覆盖 candidate-fetch（handshake 之后、resolution 之前）。故 M5 上界低估嵌入可得收益。重算（同会话 M4 口径）：(bridge-handshake 429.0＋candidate-fetch 788.3)/1564.4＝1217.3/1564.4≈77.8%（实测分子/实测分母）；＋process_boundary 109.5 推导≈84.8%。跨会话 M5 口径 (368.1+788.3)/1303.8≈88.7%（推导，跨会话混算，标未验证）。关键：candidate-fetch 已是 Crystal 原生，嵌入本身不消除；须 K4 同时用 Crystal 原生重实现才变现。

### Q4（④）前置 `docs/roadmap.md:188` 处置 → 建议 (b) 放宽先做 K4 spike，叠加 (c)

建议 (b) 放宽先做 K4 spike，叠加 (c) installed_specs 内部分解作 K4.0 前置；M8/M9 收口并行不阻塞。理由：

- K4 spike 验 `docs/roadmap.md:193` 机理，不依赖产品验收收口；
- 阈值已降为仅参考，0.282<0.3 的「不进入」依据被削弱；
- candidate-fetch 50.4% 使 K4 价值从「整体提速」转向「Ruby 侧热点 installed_specs＋机理验证」；
- `:193` 机理未评估是 task-730 自认缺口。

## 2. K4 选定（③）：installed_specs

`docs/roadmap.md:192` 原文候选「整批 lockfile 解析、版本约束归一化或安装计划」，禁逐 Ruby 对象/逐版本 FFI。

M3 per-op（4.0.24 compat，11 RPC Σ888.7 ms）：

| op | 耗时 | 占比 |
| --- | ---: | ---: |
| installed_specs | 476.8 ms | 0.536（最大） |
| plugin_gemfile_eval | 294.2 ms | 0.331 |
| evaluate_batch | 59.7 ms | 0.067 |
| read_gem_spec×2 | 38.8 ms | 0.044 |
| ruby_environment | 19.0 ms | 0.021 |
| exec_plugin_hook×5 | 0.3 ms | ~0 |

2.7.2 同序（installed_specs 500.2 ms/0.542）。

选 `installed_specs` 理由：① 最大 Ruby 侧 op（占 compat wall 1564 ms 的 ~30%）；② 已批量（一次 RPC 返回 Gem::Specification.to_a 全量），符合 `:192`「禁逐对象 FFI」；③ 映射 `:192`「安装计划」输入；④ `assets/bridge/server.rb:1225` `op_installed_specs` = `Gem::Specification.to_a.map{|s|[s,nil]}` + extra_dir `Dir[*.gemspec].sort` `Gem::Specification.load`，reference 等价 `Bundler.rubygems.loaded_specs`/`Gem::Specification.to_a`，语义清晰可对齐。

落选：`plugin_gemfile_eval` 294.2 ms 次之，但插件/动态 DSL 变异大、对齐弱。

风险（K4.0 前置）：`.gemspec` 是 Ruby-format/Marshal（`assets/bridge/server.rb:1534-1537` Ruby-format 按源码求值＋`:1570`/`:1616` Marshal/stub 口径；`:1616` 言 stub 为 Ruby-format 非 Marshal），Crystal 重实现 installed_specs 非平凡；476.8 ms 大头可能是 Ruby 侧 Marshal/spec 解析而非传输——若嵌入后仍调 Ruby 解析则无收益。K4.0 须先分解 installed_specs 内部（Marshal 解压 vs spec 对象构造 vs 序列化回传）才能定收益。

## 3. K4 spike 设计（⑤：`:193` 八项判据，拆 VALUE/GC 为八项）

1. **Ruby C API**：extconf.rb 或手工编译链接 libruby（rubyhdrdir=`C:/Ruby40-x64/include/ruby-4.0.0`，ENABLE_SHARED=yes，rubyarchhdrdir=`C:/Ruby40-x64/include/ruby-4.0.0/x64-mingw-ucrt`）；require 加载扩展；一次 C API 往返（rb_funcall 调 Ruby 取 Gem::Specification.to_a 计数）值正确。判据：扩展加载成功＋往返值==Ruby 侧直算。
2. **VALUE 生命周期**：rb_global_variable/TypedData_Data_Wrap 持有 Gem::Specification.to_a 返回 VALUE 数组。判据：持有后跨调用仍可遍历，元素 name 正确。
3. **GC 保活**：RB_GC_GUARD/rb_global_variable 保活；GC.start×3 后数组长度与元素 name 不变。判据：GC 后不悬垂。
4. **异常跨边界**：嵌入侧 rb_exc_raise/rb_exc_new 从 C 抛、Ruby 侧 rescue 捕获；Crystal 调用中 Ruby 异常传播不崩进程。判据：抛 Ruby 异常被捕获＋抛 Crystal 异常被 Ruby rescue＋进程 exit 0。
5. **GVL/线程**：rb_thread_call_without_gvl 释放 GVL 跑 Crystal 计算、再持 GVL 回调 Ruby；或单线程内嵌 Crystal runtime 测试过。判据：GVL 释放/持有往返正确＋单线程内嵌通过；多线程不过记为约束。
6. **Crystal runtime 初始化**：crystal_init/Repl 初始化 Crystal runtime，一次 Crystal 调用＋干净 shutdown。判据：init 成功＋一次调用值正确＋shutdown 无泄漏/无崩；记录 init 成本（ms）＝spike 关键数。
7. **Ruby ABI**：记 RbConfig ruby_abi_version/RUBY_VERSION/RUBY_PLATFORM/rubyarchhdrdir。本机 ruby_abi_version 空、单一 ABI（x64-mingw-ucrt）；真实双 ABI 本机不可做→记「本机不可做＋单一 ABI」。
8. **不同编译器/平台打包**：msys2 UCRT64 gcc 16.2.0 构建扩展＋打包＋加载；Linux/macOS/其它编译器＝本机不可做→CI 腿。判据：msys2 gcc 构建＋加载成功＋跨平台记「本机不可做→CI」。

关键前置事实：Crystal 当前不链接 Ruby——`src/celerite/bridge/client.cr` 注释「A bridge client spawns exactly one Ruby subprocess (Process.new)」，`git grep '@[Link]' HEAD -- src/` 无命中；ruby_runtime.cr 系纯 Crystal 校验逻辑。故 K4「嵌入 Crystal 内 Ruby API」是从零引入 C 链接，K4.1 风险最高。

## 4. 任务表（⑦）

| 任务 | 内容 | 估时 | 工具上限 | 停止条件 |
| --- | --- | --- | --- | --- |
| K4.0 | installed_specs 内部分解（K2 残余）：分解 476.8 ms 为 Marshal 解压/spec 对象构造/序列化回传；定 K4 收益是否成立 | 4–8 h | ≤10 | 到限交失败/未验证 |
| K4.1 | Ruby C API＋Crystal runtime init 最小环：extconf/手工编译链接 libruby＋require 加载＋crystal_init 一次调用＋干净 shutdown；记 init 成本 | 12–24 h | ≤30 | 两试无进展改派/收窄 |
| K4.2 | VALUE/GC 保活＋异常跨边界：rb_global_variable/TypedData＋RB_GC_GUARD＋GC.start×3；rb_exc_raise/rb_exc_new 双向 | 12–20 h | ≤30 | 同上 |
| K4.3 | GVL/线程＋installed_specs 批量热点真实现：rb_thread_call_without_gvl；用 C API 重实现 op_installed_specs 对齐 `assets/bridge/server.rb:1225`；三方对比 installed_specs 单 op wall | 12–24 h | ≤60 | 同上 |
| K4.4 | Ruby ABI 记录＋msys2 gcc 打包加载：RbConfig 记录＋双 ABI 结论＋msys2 gcc 16.2.0 构建打包加载；跨平台标本机不可做→CI | 4–12 h | ≤30 | 同上 |
| K5 | `:194` 纯 Ruby fallback/feature detect/失败行为/分发；不默认替换用户 RubyGems、不隐藏引擎选择 | 24–40 h | ≤40 | 同上 |
| K6 | `:195` 三方对比 standalone/内嵌/Bundler+YJIT 端到端 wall/CPU/RSS；YJIT 本机不可用→CI 腿 | 16–24 h | ≤40 | 同上 |
| K7 | 兼容回归 4.0.24/2.7.2 双 profile＋Rails＋`:183` 全判据（替代判据：wall>2.5× 硬失败/>1.15× WARN、resources 2.5×/1.25×，bench_m9.rb+ m9-bench.yml） | 40–80 h | ≤100 | 同上 |

K4 合计 **44–88 h**（细化后略超 `docs/roadmap-evidence/M10-decision.md:72` 粗估 40–80 h，差异 +4–8 h 来自 K4.0 内部分解前置；细化任务表为准，decision:72 粗估作废）。K4–K7 合计 **124–232 h**（44+24+16+40 / 88+40+24+80，decision 求和口径；原 decision:77 口径 120–224 h 被细化合计取代）。

## 5. 排期（⑥⑦）

依赖顺序（有依赖必串行）：K4.0（内部分解，4–8 h）→定 K4 收益成立性→K4.1（C API+runtime init，12–24 h）→K4.2→K4.3（installed_specs 真实现，12–24 h）→K4.4（ABI+打包，4–12 h）＝K4 **44–88 h**→K5（24–40 h）∥K6（16–24 h）依赖 K4 产物可并行→K7（40–80 h）gate K4 pass＋K6 收益。关键路径 K4.0→K4.1→K4.2→K4.3→K4.4→K6→K7＝**100–192 h**（4+12+12+12+4+16+40 / 8+24+20+24+12+24+80）。K1–K3 残余（Linux 腿＋`:168` 收口后重测，8–16 h）可并行 CI 切片。

## 6. 收益上界重算

- M5 上界（task-724）：exec-bridge 0.481、compat 0.282、hit 不适用。M5 只覆盖首 RPC 时延，不覆盖 candidate-fetch。
- 若 K4 同时原生接管 candidate-fetch＋installed_specs，可得收益上界（同会话 M4 口径）：(429.0+788.3)/1564.4≈77.8%（实测分子/实测分母）；＋process_boundary 109.5 推导≈84.8%。跨会话 M5 口径 (368.1+788.3)/1303.8≈88.7%（推导，跨会话混算，标未验证）。
- 但 candidate-fetch 已是 Crystal 原生，嵌入本身不消除；须 K4 重实现才变现。installed_specs 476.8 ms 内部分解（K4.0）定 Ruby 侧热点收益。
- 阈值敏感性（task-724）：0.2 两形态过、0.3 只 exec 过、0.5 都不过；100 ms 绝对条件不区分。阈值已降为仅参考。

## 7. 未验证清单

1. M4 unaccounted 264.3 ms/process_boundary 109.5 ms 系推导值（=wall−Σ内部段−finalize），未直接测得。
2. candidate-fetch 与 resolution 在 solve_batch 路径一次 RPC 不可分，届时并入 resolution。
3. installed_specs 476.8 ms 内部分解未测（Marshal 解压 vs spec 构造 vs 序列化）→K4.0 前置。
4. 逐 op 字节未测得（trace 只有 op+elapsed_ms，`src/celerite/bridge/client.cr:158-160` elapsed_ms 计算＋trace 发射；格式文档 `:128-130`）；字节是 CELERITE_BRIDGE_STATS 整轮合计。
5. YJIT 本机不可用（`ruby --yjit`→"built without YJIT support, install rustc"）→K6 Bundler+YJIT 腿本机不可做→CI 腿。
6. 真实双 Ruby ABI 本机不可做（ruby_abi_version 空、单一 x64-mingw-ucrt）。
7. 跨平台打包本机不可做（Linux/macOS/clang/MSVC）→CI 腿（task-674 windows-latest DevKit make exit 127 教训）。
8. M1 L2/L4 原命令不可运行（L2 缺 runtime 环境、L4 空 Gemfile），补充变体 L2' 0/9 LoadError、L4' 0.7745 s。
9. 单宿主 Windows、N=5 单会话、无负载控制。
10. crystal spec `.tmp-spec-r19` 标「运行中」未验证。
11. `:168③④`/`:183` 产品验收未整体收口（`docs/roadmap.md:184`/`:199`）。
12. Crystal 当前不链接 Ruby（subprocess Process.new，`src/` 无 @[Link]）→K4.1 从零引入 C 链接，风险最高。

## 附：K4.1 spike-2 裁断对 §3 的修订（2026-12-11，task-6）

§3 中「Windows x64-mingw-ucrt 本机嵌入 CRuby」项**改为 CI 腿验证**，本机不再尝试：spike-2 三假设（工具链/CRT、Crystal 运行时、替代入口）全部证伪，Crystal 宿主内任何 CRuby 引导入口均崩于 `C0000005 at 0x38`，机理未定位；本机仅保留 C 宿主矩阵证据（gcc 16.2.0 宿主嵌入 MSVC 构建的 Ruby 4.0.6 成功：`init_ok`/`eval=2`）。K4.3 序列化形态裁断改由「常驻 Ruby worker 进程＋IPC」方案重估，详见 `docs/roadmap-evidence/M10-k41-minimal-loop.md` §8。