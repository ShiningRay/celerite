# K7 M10 验收结案

- 验收基准：`main` = `049bbf34f5262dabe83a91582027d777649720ff`（PR #13 squash，2026-12-12）
- 验收人：左都御史（独立验收，task-12）；复核环境：Windows x64-mingw-ucrt、Crystal 1.22.1、Ruby 4.0.6、Bundler 4.0.24
- 方法：只读核验（roadmap 现行行号、证据档行号、CI run/job、artifact 内容）＋本机独立抽验（退出码/耗时）＋分支祖先关系实测。未运行或未能验证的条目一律标「未验证」，不以推断冒充实测。
- 结论：**M10 判据整体未通过，但 spike 结论成立且已可结案**——`docs/roadmap.md:198` 八项判据中 2 项限定成立、6 项不过/未验证；M10 维持 `:23` 的独立 Crystal + Ruby 适配层，不进入正式实现。K7 验收结案的交付物（本档＋roadmap 注记＋分支清理证据）齐全；分支清理按严格祖先门禁执行，远端零删除。

## 1. 判据矩阵（`docs/roadmap.md:198` 八项 + `:207` 验收线）

`docs/roadmap.md:198` 把 K4.0–K4.4／K5／K6 归为同一勾选框；`:213` 明确 K4.5 是该行判据的汇总项、不单列任务行。逐项裁定如下。

| 判据 | 判据内容摘要（落点） | 裁定 | 证据锚点 |
| --- | --- | --- | --- |
| K4.0 | 单批量热点内部分解，证明收益可被 Crystal 原生接管 | 过（限定：分解成立；收益未变现） | `docs/roadmap-evidence/M10-k40-installed-specs-decomposition.md:38`（installed_specs 476.8 ms 中 458.41 ms＝96.1% 为 `Marshal.dump/load` 往返）、`:44`（同数）；`docs/roadmap.md:213` K4.0 条 |
| K4.1 | Ruby C API 嵌入可行性最小闭环 | 不过（本机不可行，属环境限制而非全局否定） | `docs/roadmap-evidence/M10-k41-minimal-loop.md:142`（Crystal 宿主三假设全否、`C0000005 at 0x38`；C 宿主 `embed4/embed7` 实测 `init_ok`／`eval=2`）；`docs/roadmap.md:213` K4.1 条 |
| K4.2 | VALUE 生命周期、GC 保活、异常跨边界、GVL/线程、Crystal runtime 初始化 | 未验证（仅 C 宿主 init/eval 通过；VALUE/GC/异常/GVL 无实测） | `docs/roadmap-evidence/M10-k41-minimal-loop.md:142`；`docs/roadmap.md:213` K4.2 条；`:198` 行文自述「VALUE/GC/异常/GVL 未实测」 |
| K4.3 | 进程内 bridge 单批量热点的端到端收益 | 不过（进程内方法有局部收益，真实 CLI 层负收益，两边界不可互推） | `docs/roadmap-evidence/M10-k43-worker.md`（installed_specs 冷 571–613 ms→热 26–40 ms）；`docs/roadmap-evidence/M10-k43b-cli.md`（`celerite list` 热 5.5–7.4 s vs 冷 0.55–0.87 s，`%TEMP%` bind `Errno::EACCES`、`fallback=timeout`）；`docs/roadmap.md:197`、`:211`、`:213` |
| K4.4 | Ruby ABI 三字段、双 ABI 可装可加载、`x64-mingw-ucrt` 打包冒烟 | 过（限定：单机单 CRT 单扩展；双 ABI 仅条件三条） | `docs/roadmap-evidence/M10-k44-abi-packaging.md:16-18`（三字段入档／双 ABI 条件三条／打包冒烟）、`:123`（Windows x64/UCRT/Ruby 4.0.6/RubyGems 4.0.16/Bundler 4.0.24）、`:130`（双 ABI 仅单机单 CRT 单扩展）；`docs/roadmap.md:213` K4.4 条 |
| K4.5 | `:198` 所列判据的汇总项（不单列任务行） | 不通过（随 K4.0–K4.4 合判；无独立证据） | `docs/roadmap.md:213` K4.5 条；本表 K4.0–K4.4 行 |
| K5 | 纯 Ruby fallback、feature detect、失败行为、分发方式 | 不过（3 PASS＋4 GAP） | `docs/roadmap-evidence/M10-k5-fallback-distribution.md:6`（结论行）、`:62`（3 PASS 明细）、`:63`（4 GAP 明细：纯 Ruby fallback 无全功能路径、缺 `ruby` 可执行前置探测、shim abort 无 spec、CLI stats 出口未验证）；`docs/roadmap.md:199`、`:201` |
| K6 | 独立进程／内嵌扩展／Bundler+YJIT 三形态端到端 wall/CPU/RSS 对比 | 不过（B 臂不可测；A/C 可测但不同条件，未取得三方同条件端到端集） | `docs/roadmap-evidence/M10-k6-three-way.md:46`（Marshal 458.4 ms/96.1%）、`:54`（installed_specs wall 0.7251×/CPU 0.6836×）、`:55`（plugin_gemfile_eval wall 2.4342×/CPU 2.4667×）；A 臂 run `48815334604`、C 臂 run `48808065501`；`docs/roadmap.md:202`、`:203` |

行级勾选状态（基准 `049bbf3`）：`docs/roadmap.md:197` 已勾（spike 已做）；`:198`、`:199`、`:202` 未勾。

`:207` 验收线（「只有当端到端收益稳定、兼容测试不退化且 ABI/分发成本可接受时才进入正式实现；否则保留独立 Crystal + Ruby 适配层并记录否决原因」）：**未触发进入正式实现**，满足「保留独立 Crystal + Ruby 适配层并记录否决原因」的后半句；否决原因已记录于 `docs/roadmap.md:211`、`:213` 与 `docs/roadmap-evidence/M10-k43b-cli.md`。按 `:213` 口径，M10＝**spike 完成**，不等于 M10 全部完成。

## 2. K7 回归项（roadmap 旧行号 → 现行行号）

lead 任务书引用的是旧编号（`:167/:171/:175/:179/:183/:184`）。在 `049bbf3` 上逐行核对后，现行落点与状态如下；**旧编号不再可作锚点**，本档一律用现行行号。

| 旧行号（任务书） | `049bbf3` 实际内容 | 当前状态与证据 |
| --- | --- | --- |
| `:167` | 空行（M8 验收段落已下移） | M8 验收现于 `docs/roadmap.md:168`：主线门禁全绿（Fast path gates run `48930194134` 12 腿 success；M9 bench gate PASS，见 §3），维持既有裁定 |
| `:171` | `### M9：原生安装计划与轻量 Ruby runtime` 标题 | 节标题，不承载状态；M9 判据见 `:184` |
| `:175` | `任务：`（M9 任务列表标头） | 标头；M9 任务 `:177`–`:182` 均已勾，`:178`–`:182` 各带强制披露 |
| `:179` | M9 第 3 条任务（流式 gzip/tar、路径/权限/大小检查、原子 rename、失败清理） | 已勾（`[x]`）；与本次验收无冲突 |
| `:183` | 空行（M9 验收段落已下移） | M9 验收现于 `docs/roadmap.md:184`：**未整体达成**；`:186` 记录 task-729 自 `eae4de5` 起采用替代判据（六对结构比值＋contract＋coverage 强制），`:187` 记录 bench contract 红腿为基线陈旧、已重生成 |
| `:184` | M9 验收判据（安装计划构建一次、Ruby 侧读取 ≤1 次、原生扩展真实工具链、六对结构比值等） | 未整体达成（部分条款按 T0 改写后限定成立，见 `:185`–`:186`） |
| `:204`／`:205` | `:205` 为「M9 门禁校准」blockquote（旧 `:204` 为空行） | 校准已落地：`--gate` 硬门禁改 contract／fast-path 语义／覆盖／unmeasured ≤2，绝对 wall/resources 降为 report-only；证据见 `docs/roadmap-evidence/M9-gate-calibration.md` 与 run `48846231686`／`48846231718`／`48847547994` |
| `:206`／`:215` | `:215` 为最新「M10 状态」blockquote（旧 `:206` 为空行） | 本档 §1 与 `docs/roadmap.md:217` 的验收注记为其收口 |

补充：`docs/roadmap.md:189` 的零区回指（task-25）与本次验收口径一致，无需改动。

## 3. 全腿 run id 表

| 用途 | run id | 结论 | 取证 |
| --- | --- | --- | --- |
| PR #13 合入门禁（head `177f9cb`） | `48921914203`（CI，9 jobs）＋`48921910604`／`48921914300`（Fast path gates，push／pull_request 各 12 腿） | 全 success（9 jobs + 12 + 12） | `gh run view` 逐 job 结论：differential `150481269837`、yjit `150481271070`、gem-package ubuntu `150481271344`／macos `150481308637`／windows `150481315973`／macos-15-intel `150481320126`、specs 1.22.1 `150481271747`／1.21.1 `150481308902`、upstream-specs `150481308357` |
| 合并后 main 门禁（`049bbf3`） | `48930194134` | 12 腿全 success | Fast path gates on push |
| PR #14 门禁（首轮 head `8487687`） | `48939017727`（CI，9 jobs）＋`48939017724`／`48939013151`（Fast path gates） | 全 success；`gh pr checks 14` 33/33 pass、0 fail、0 pending | 轮询 job `pwsh-c1e0c9a5c1af472c` FINAL pass=33 fail=0；本档修订后 head 的同名门禁须同样全绿，以 PR #14 页为准 |
| 合并后 main CI（`049bbf3`） | `48930194187` | 9/9 jobs success（differential job `150490293588` 复核时已 success） | `gh run view` 逐 job 结论；验收初查时该 job 尚在运行，验收复核（2026-12-12 13:55）确认 conclusion=success |
| m9-bench on main | `48907976840` | 三腿全 success；`gate: PASS (0 violations, 0 skipped rules, 9 warnings)` | job `150415744806`（ubuntu Ruby 4.0／Bundler 2.7.2 dispatch）、`150415745009`（ubuntu Ruby 4.0.6）、`150415745259`（macos-15 Ruby 4.0 dispatch）；artifact `m9-bench-ubuntu-latest-ruby-4.0.6`（2183214 B）等三件；gate 行取自 job `150415745009` 日志原文 |
| K6 A 臂（独立进程） | `48815334604` | dispatch 到 `milestone/k44-ci-legs`，Ruby 4.0.6，`passed=true`／`contract.satisfied=true`；S3/S1=0.802、S5d/S4=0.401、S6d/S6=0.200 | `docs/roadmap-evidence/M10-k6-three-way.md`；`docs/roadmap.md:203` |
| K6 C 臂（Bundler+YJIT） | `48808065501` | yjit 腿成功，同一 Ruby 4.0.6；`installed_specs` 有收益、`plugin_gemfile_eval` 无收益（单次观测） | `docs/roadmap-evidence/M10-k6-three-way.md:54`、`:55`；`docs/roadmap.md:203` |
| M9 门禁校准 A/B/C | `48841324838`（A，head `1926501`，failure；日志 `gate wall: FAIL S5d 0.3026s vs baseline 0.0506s (5.979x > 2.50x)`；旧记 id `48846231686` 两仓均 404，已订正）、`48846231718`（B，head `1926501`；S5d wall 0.0504s vs baseline 0.0506s≈0.996x、`gate wall: PASS all 18 scenarios`，但整 run **failure**：`gate resources: FAIL S5.write_bytes/S6d.write_bytes missing but not declared unmeasured`、`gate: FAIL (2 violations)`，不得写作「B 绿」）、`48847547994`（C，head `faa0489`，failure） | A/B/C 的 S5d wall 比 5.979x／≈1.0x／5.983x，同配置不同 run 计时不可复现 | `gh run view <id>` 与 `gh run view --log-failed` 原文；`docs/roadmap-evidence/M9-gate-calibration.md`；`docs/roadmap.md:205` |
| M9 历史绿腿（旁证） | `48369207961`（Linux push 全 gate，PASS 0 violations/2 skipped）、`48348175515`（macOS 15 dispatch）、`48373937031`（2.7.2 dispatch，evaluate PASS 111/25/0/0）、`48352333553`（基线 112/23/1，S8=[20480]） | 状态见 `docs/roadmap.md:186` | 未重跑，仅引用既有记录 |

bench artifact 独立复核（左都御史，下载自 run `48907976840` 的 `m9-bench-ubuntu-latest-ruby-4.0.6`）：文件 `bench_m9_20261212T004659Z.json`（562152 B），`host.git_head=9747c800ce87fa2366ddb03947b6ac9ba803e653`，`contract.satisfied=true`、`contract.violations=0`、`passed=true`，measured 18 场景全在（S1 S2 S3 S4 S5 S5d S5f S5l S5lf S5p S5s S5x S5a S5abi S6 S6d S7 S8）、unmeasured 空、known_gaps 21、collector_failures 0。gate 的 9 条 warning 为 S1/S3/S4/S5d/S5f/S5a/S6d/S7/S8 wall 相对基线 1.25–2.0× 的 report-only 警告（例：`S5d.wall_s 0.1011 vs baseline 0.0506 (1.997x)`），不阻断。

## 4. 本机独立抽验

环境：worktree `.tmp-wt/accept`（分支 `milestone/k7-acceptance`，HEAD `049bbf3`）；PATH 前置 `C:\msys64\usr\bin;C:\msys64\ucrt64\bin`（否则 `crystal build` 报 `sh -c 'hash pkg-config...'`「系统找不到指定的文件」）。

| 命令 | 退出码 | 耗时 | 结果 |
| --- | --- | --- | --- |
| `bin\celerite.exe version` | 0 | 首跑 120 ms／二跑 52 ms | `4.0.24 (2026-11-05 commit 3b396e4)` |
| `ruby -r rubygems -e "puts Gem::Specification.to_a.size"` | 0 | 1504 ms | `950` |
| `crystal tool format --check src spec` | 0 | 757 ms | 无输出（格式合规） |
| `shards build` | 0 | 27551 ms | `bin/celerite.exe` 18181478 B |
| `crystal spec` | 1 | 77511 ms | `Unhandled exception: Unable to create directory: 'C:\Users\ShiningRay\AppData\Local\Temp\celerite-spec-gem-home-34584': 拒绝访问 (File::AccessDeniedError)`，from `spec\spec_helper.cr:30:3`；见 §5 第 1 条 |
| `git diff --check` | 0 | — | 无空白错误 |

说明：`crystal spec` 的失败发生在本机 Temp 目录创建阶段（`spec_helper.cr:30` 的 `Dir.mkdir_p`），不是测试断言失败；同命令在 CI 的 specs／upstream-specs／differential 腿为绿（§3）。本机重试一次（TEMP/TMP 重定向到仓内临时目录）运行 18 分钟以上无输出、CPU 160 s，已终止，未取得完整结果；故按「未验证」处理，不折算为通过。

与任务书期望值对照：`bin\celerite.exe version` 期望「Crystal 原生 47.4 ms 量级」，本机实测热 52 ms／首跑 120 ms，同量级（证据档 `docs/roadmap-evidence/M10-k43b-cli.md:79` 记录 47.4 ms）；RubyGems 项期望「950 specs、699.6 ms 量级」，本机实测 **950** 个 spec、进程总耗时 1504 ms（含 Ruby 启动与 `-r rubygems` 载入，未单独计时枚举环节；文档口径 0.70 s 见 `M10-k43b-cli.md:84`）。

## 5. known-gap 清单

1. **本机无法跑完全量 `crystal spec`**：`spec/spec_helper.cr:30` 在 `%TEMP%` 下创建 `celerite-spec-gem-home-*` 被拒（`File::AccessDeniedError`），退出码 1。Windows 主机策略所致，与代码无关；CI 绿腿不覆盖本机退出码。
2. **K4.1 本机不可行**：Crystal 宿主三假设全否（`C0000005 at 0x38`），C 宿主仅 `init_ok`/`eval=2`（`M10-k41-minimal-loop.md:142`）。该结论为环境限制，不能外推为「C API 嵌入全局不可行」。
3. **双 ABI 本机不可做**：本机仅 Ruby 4.0.6 一套 ABI；2.7.2 是 Bundler profile，S5d/S5f 在 2.7.2 腿为 fail-closed `known_gap`（docs/roadmap.md:168、`:186`）。
4. **K6 B 臂不可测**：CI 嵌入腿未完成，无占比数据（`docs/roadmap.md:203`；`M10-k6-three-way.md`）。
5. **K5 纯 Ruby fallback 无全功能路径**（`M10-k5-fallback-distribution.md:63`）。
6. **`bin/celerite.bat version` 版本串不同源**：打印 RubyGems 4.0.16，而原生 `bin/celerite.exe` 为 Bundler 4.0.24 口径（`M10-k44-abi-packaging.md:88`），未独立验证。
7. **平台矩阵缺口**：macOS 为 dispatch-only，Linux `read_bytes` 为 `/proc` 下界，S7 cpu/rss 部分 unknown（`docs/roadmap.md:186`）。
8. **证据档行号漂移**：`M10-k6-three-way.md:69` 引 `roadmap:204/200`、`:75` 引 `roadmap:23/200`，在 `049bbf3` 上对应 `:205/:203` 与 `:23/:198`；`M10-k44-abi-packaging.md:88` 的 wrapper 版本串为未验证项。按「不改他人文字」原则，本档只记录漂移，不回改证据档。
9. **C 臂 absolute wall 仅单 run 观测**：run `48808065501` 的 wall 收益（`installed_specs` 0.7251×）为 observed=1 单次，未复测，不作为可复现结论（`M10-k6-three-way.md:54`）。

## 6. 未验证清单

- K4.2 的 VALUE 生命周期、GC 保活、异常跨边界、GVL/线程实测（无任何实测记录）。
- 跨 Ruby 版本／跨平台矩阵（真实 2.7.2 ABI、macOS 实机、Linux 真机运行 Crystal 产物）。
- K6 三形态同宿主、同 Ruby、同场景集的端到端 wall/CPU/RSS 集（现 A／C 为不同 run、不同条件）。
- K5 四项 GAP 的收口。
- 本机全量 `crystal spec` 绿（§5 第 1 条）。
- macOS 与 2.7.2 两条 bench artifact 的内容未逐字段复核（本次仅独立复核 ubuntu 4.0.6 一件）。
- `bin/celerite.bat` 版本一致性。

## 7. 分支清理证据（基准 `origin/main` = `049bbf3`）

判定规则：逐分支执行 `git merge-base --is-ancestor <head> origin/main`，仅当 **退出码 0（已并入）且无未合并提交** 才可删除；`probe/*` 保留；祖先检查失败一律保留。

远端分支（`git ls-remote --heads origin` 当时仅 3 条；`milestone/k7-closure` 在 PR #13 合并后已被远端删除）：

| 分支 | head | ancestor 退出码 | 未合并提交 | PR | 处置 |
| --- | --- | --- | --- | --- | --- |
| `origin/main` | `049bbf3` | 0 | 0 | — | 保留（基线） |
| `origin/milestone/k5-audit` | `2fb8836` | 1 | 8 | 无已合并 PR | 保留（未并入） |
| `origin/milestone/k6-docs` | `08479c7` | 1 | 13 | 无已合并 PR | 保留（未并入） |

本地分支（`git branch -a`）：

| 分支 | head | ancestor 退出码 | 未合并提交 | PR 合并 | 处置 |
| --- | --- | --- | --- | --- | --- |
| `main` | `5550846` | 0 | 0 | PR #7（`5550846`） | 保留 |
| `milestone/k7-acceptance` | `049bbf3` | 0 | 0 | 本次 PR #14 | 保留（本次工作分支） |
| `milestone/k44-ci-legs` | `faa0489` | 1 | 10 | PR #10（squash `5ad51ca`） | 保留（提交未并入，squash 形态） |
| `milestone/k5-audit` | `2fb8836` | 1 | 8 | 无 | 保留 |
| `milestone/k6-docs` | `08479c7` | 1 | 13 | 无 | 保留 |
| `milestone/k7-closure` | `177f9cb` | 1 | 4 | PR #13（squash `049bbf3`） | 保留（squash 形态，未过祖先门禁） |
| `milestone/k7-gate-calib` | `1c493b8` | 1 | 5 | PR #12（squash `9747c80`） | 保留（同上） |
| `milestone/m10` | `b202ef3` | 1 | 17 | PR #11（squash `1926501`） | 保留（同上；主仓 worktree 仍挂此分支） |
| `milestone/m8-m9-closure` | `d72b27a` | 1 | 1 | PR #7（squash `5550846`） | 保留（同上） |
| `milestone/m8-m9-closure-2` | `ea7db18` | 1 | 1 | PR #9（squash `4e901e5`） | 保留（同上） |

worktree（`git worktree list`）：

| worktree | head | 可移除条件 | 处置 |
| --- | --- | --- | --- |
| `.tmp-wt/closure` | `4e901e5`（detached） | ancestor=0、unmerged=0、porcelain 0 脏文件 | **已移除**（`git worktree remove`，exit 0） |
| `.tmp-wt/accept` | `049bbf3` | 本次工作分支 | 保留 |
| `.tmp-wt/k5` | `2fb8836` | 未合并（8 commits） | 保留 |
| `.tmp-wt/k6-docs` | `08479c7` | 未合并（13 commits） | 保留 |
| `.tmp-wt/k7` | `b51db35`（detached） | 未合并（1 commit） | 保留 |
| `.tmp-wt/k7-closure` | `177f9cb` | 未合并（4 commits） | 保留 |
| `.tmp-wt/k7-gate-calib` | `1c493b8` | 未合并（5 commits） | 保留 |
| `.tmp-wt/m10-ci` | `faa0489`（`milestone/k44-ci-legs`） | 5 个脏文件＋未合并 | 保留 |
| `%TEMP%\celerite-pr12b` | `799faa4` | 未合并（4 commits） | 保留 |
| `%TEMP%\celerite-pr12old` | `8d1b24b` | 未合并（1 commit） | 保留 |

结论：远端分支**零删除**（两条远端分支均未过祖先门禁）；本地分支零删除；worktree 仅移除已并入 main 且干净的 `.tmp-wt/closure`。PR #10–#13 的 squash 合并不产生祖先关系，`git merge-base --is-ancestor` 对 head 分支返回 1 —— 这是严格门禁下的预期结果，不是清理遗漏：删除这些分支需按「PR 已合并」另立授权口径，本次未获授权，故保留并在本档留证。

## 8. 裁定

1. M10 判据**整体不通过**：`docs/roadmap.md:198`／`:199`／`:202` 保持未勾；`:197` 已勾（spike 已做）。
2. M10 结论**成立且可结案**：维持 `docs/roadmap.md:23` 的独立 Crystal + Ruby 适配层；否决原因（K4.3b 负收益、K4.1 本机不可行、K6 B 臂不可测、K5 fallback GAP）已入档。M10＝spike 完成，不得写作「M10 完成」或「评估后否决」。
3. K7 验收结案成立：本档＋`docs/roadmap.md` 验收注记＋分支清理证据已齐；分支清理按严格门禁执行，远端零删除、worktree 移除 1 个。
4. 遗留风险：本机 full spec 不可跑、macOS／2.7.2 artifact 未复核、`bin/celerite.bat` 版本串未验证；见 §5、§6。
