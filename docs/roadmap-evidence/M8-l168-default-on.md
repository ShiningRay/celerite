# M8 L168 默认开启证据（task-622）

基线：`4a79273`（task-621 末次提交），tracked 工作树干净、`origin/main` 同步。

## 结论

- `FastPathStore.enabled?` 与 `EvalCacheStore.enabled?` 由「`ENV[SWITCH] == "1"`」改为「`ENV[SWITCH]? != "0"`」：未设置或任何非 `"0"` 值（含 `"1"`、`"true"`、空串）都开启，只有精确 `"0"` 关闭。
- 默认形态的无变化 install / lock 是否达到 0 Ruby / 0 RPC，以第 8 节 bench 实测为准；若未达到，如实保留 known_gap，不放宽断言。
- 默认开启新增的可观察面只有：求值缓存的读写与 prune、install 写插件证书、命中时跳过 Ruby/bridge；不跳过任何既有校验（读取条目逐项重验、install 要求 certificate + plan digest + 空插件树、lock 要求 record/entry/certificate 全匹配）。

## 1. 开关语义

| 值 | 旧语义 | 新语义 |
| --- | --- | --- |
| 未设置 | 关闭 | **开启** |
| `"1"` | 开启 | 开启（兼容旧 opt-in） |
| `"0"` | 关闭 | **关闭** |
| `"true"` / `""` / 其它 | 关闭 | **开启** |

`LockFastPath.enabled? = FastPathStore.enabled? && EvalCacheStore.enabled?`（`src/celerite/lock_fast_path.cr:105`）：两者任一显式 `"0"` 即整体关闭。

## 2. 改动面（`git diff --numstat`）

```
12	10	docs/compat-claims/M8-batch-bridge.md
1	1	docs/compat-claims/README.md
18	20	script/bench_m9.rb
18	13	spec/m8_eval_cache_store_spec.cr
2	2	spec/m8_eval_single_entry_spec.cr
6	6	spec/m8_fast_path_store_spec.cr
119	2	spec/m8_install_fast_path_spec.cr
82	24	spec/m8_lock_fast_path_spec.cr
8	0	spec/spec_helper.cr
7	2	src/celerite/bridge/client.cr
3	1	src/celerite/eval_cache_store.cr
3	1	src/celerite/fast_path_store.cr
4	4	src/celerite/lock_fast_path.cr
```

源码改动只有两个 `enabled?`、一处注释、`bridge/client.cr` 的 `IGNORED_ENVIRONMENT` 守卫（见 4.1），以及 `lock_fast_path.cr` 的注释。

## 3. 调用点核对

`git grep -n "FastPathStore.enabled?\|EvalCacheStore.enabled?\|LockFastPath.enabled?\|InstallFastPath.enabled?" src spec` 结果（`InstallFastPath.enabled?` 不存在）：

| 位置 | 语义 | 默认开启后的效果 | 结论 |
| --- | --- | --- | --- |
| `src/celerite/lock_fast_path.cr:105` | 两 store 与 | 无变化 lock 默认可命中 | 目标行为 |
| `src/celerite/install_fast_path.cr:188` | `attempt` 首行门控 | 无变化 install 默认可命中 | 目标行为 |
| `src/celerite/install_fast_path.cr:317` | `remember_after_install` 门控 | install 默认写 record/certificate | 目标行为；写入前仍做全部只读校验 |
| `src/celerite/cli/commands_install.cr:328` | `trusted_result = LockFastPath.enabled? ? LockFastPath.trusted_attempt(...) : {nil, nil}` | 默认走 `trusted_attempt`；该函数内部有完整校验，失败返回 nil 后续沿用原流程 | 无新分支，只多一次只读尝试 |
| `src/celerite/cli/commands_install.cr:1308` | `LockFastPath.debug? && LockFastPath.enabled?` | 默认仅在 `CELERITE_FAST_PATH_DEBUG=1` 时打印诊断 | 无行为变化 |
| `src/celerite/bridge/client.cr:200` | `EvalCacheStore.prune if enabled?` | 默认每次 finish 按 128 条 / 8 MiB 上限 prune | 新增写盘面，见 4.2 |
| `src/celerite/bridge/client.cr:329` | `load_persisted` 首行 `return nil unless enabled?` | 默认读取持久化求值条目 | 条目仍逐项重验，坏条目删除并按 miss |
| `src/celerite/bridge/client.cr:466` | `persist` 首行 `return unless enabled?` | 默认写入求值条目（仅 Deterministic、无凭证 URI、无 warning） | 新增写盘面，见 4.2 |
| `src/celerite/plugin_gemfile_cache.cr:38` | `enabled? = EvalCacheStore.enabled? && FastPathStore.enabled?` | install 默认写插件证书（空插件树 + 无 warning 才写） | 新增写盘面，见 4.2 |
| `spec/m8_fast_path_store_spec.cr:266,273` | 测试断言 | 已反转为默认开启 / `"0"` 关闭 | 见第 5 节 |

无调用点在默认开启后产生「跳过校验」或「写入从未写过的记录」以外的语义变化；写入面本身即设计目标的一部分，已在下节逐条披露。

## 4. 披露

### 4.1 本任务新增的守卫（必须披露）

- `src/celerite/bridge/client.cr`：`IGNORED_ENVIRONMENT` 增加 `CELERITE_EVAL_CACHE`。原因：默认开启后同一逻辑设置可表现为 unset / `"1"` / `"true"` / `""`，而 `environment_signature` 只做字符串拼接哈希；写侧显式 `"1"`、读侧未设置会得到不同指纹，导致必然 `entry` miss（task-622 实测复现）。两侧读取入口都已由 `EvalCacheStore.enabled?` 门控，忽略该变量不会让关闭侧读到缓存。该守卫是默认切换可用的必要条件，不改变既有 `=0` 逃生舱。
- `spec/spec_helper.cr`：suite 级把 `CELERITE_FAST_PATH` / `CELERITE_EVAL_CACHE` 置 `"0"`。原因：`with_project` 不改 HOME、`run_cli` 是进程内调用，默认开启会让与本任务无关的命令 spec 写真实 `~/.celerite/cache` 并 prune，且同内容项目可能跨例命中。默认语义由专项 spec（删除变量 + 隔离 HOME/CACHE_DIR）验证。这是夹具选择，不是产品行为。

### 4.2 可观察面（默认开启新增）

- `~/.celerite/cache/eval/<namespace>/v2/`：求值条目默认写入，`prune` 上限 128 条 / 8 MiB；`namespace` 只隔离凭证类 `BUNDLE_*`，非凭证环境变量改变结果只影响命中率，不影响正确性（见 D8）。
- `~/.celerite/cache/fast-path/v2/`：install/lock 记录与插件证书默认写入；`atomic_write`（临时文件 + fsync + rename）。
- 命中时跳过 Ruby/bridge；未命中或任意校验失败时静默回退到原路径，stderr 不新增输出（诊断需 `CELERITE_FAST_PATH_DEBUG=1`）。

### 4.3 D1–D11（hanlin-t620 门禁审计）

- **D1 部分满足（放行）**：lock 侧不校验插件证书，但要求插件树严格为空；install 侧要求 certificate 且 plan digest 匹配。默认开启后该边界对所有 lock 生效，风险面扩大但约束未变。
- **D2/D3/D4/D6/D7/D9 满足**：按 hanlin-t620 审计结论；本任务未改变其论据。
- **D5 部分满足（放行）**：ABI 七字段逐项比较，未知值一律 miss。
- **D8 部分满足（放行）**：ENV 命名空间只隔离凭证类变量；新增任何影响结果的 ENV 必须同步加入拒绝表（`IGNORED_ENVIRONMENT` / `environment_signature`）。本任务对 `CELERITE_EVAL_CACHE` 的处理即一次具体执行。
- **D10 部分满足（放行）**：缓存以 OS 用户为信任边界，原子写，但无跨用户隔离；共享 HOME 的多用户机器上，同用户进程互信。
- **D11 部分满足（放行）**：默认静默回退，诊断需 `CELERITE_FAST_PATH_DEBUG=1`，不改变退出码与 stdout。
- **D12 原文不存在**：按 11 项处理（lead 派单明确）。

## 5. spec 修改

反转（旧断言「未设置/非 1 → Ruby」不再成立）：

- `spec/m8_lock_fast_path_spec.cr:286-334`：替换为「未设置 → 命中 0/0；`CELERITE_FAST_PATH=0` → procs >= 1 且输出逐字一致」「非 `"0"` 值（`"true"`）仍命中」「`CELERITE_EVAL_CACHE=0` → 不命中」。
- `spec/m8_install_fast_path_spec.cr:1231-1242`：替换为默认命中 + `CELERITE_FAST_PATH=0` 回退 + `CELERITE_EVAL_CACHE=0` 回退 + 损坏 entry 回退 + 锁字节篡改回退。
- `spec/m8_fast_path_store_spec.cr:264-277`：默认开启（enabled?/default_path/store/目录存在），`"0"` 才 dark。
- `spec/m8_eval_cache_store_spec.cr:128-151`：默认写入 + `"0"` 不写入 + `"true"`/`""` 等价开启。
- `spec/m8_eval_single_entry_spec.cr`：off 侧显式 `cache: "0"`；per-command 至多一次求值用例显式 `cache: "0"`（跨命令复用是另一特性）。
- `spec/m8_install_fast_path_spec.cr:293-301`：`ifp_compatible` 参考侧显式 `CELERITE_FAST_PATH=0`。

负例：`CELERITE_FAST_PATH=0`、`CELERITE_EVAL_CACHE=0`、损坏 entry、锁字节篡改；另保留既有 ABI/ENV/运行时不匹配负例。删除 vendor/cache 篡改用例：坏 `.gem` 会让 Ruby 参考侧同样 exit 1，无法构造参考输出，改由锁字节篡改用例承担 tamper 负例（如实披露，不假绿）。

## 6. 门禁

```
$ shards build
EXIT=0（仅 commands_install.cr:2504/2601 两条既有 File.executable? 弃用告警）

$ crystal tool format --check src spec
EXIT=0

$ ruby script/compat-claims-index --check
compat-claims: 320 claims, index up to date
EXIT=0

$ git diff --check
EXIT=0
```

## 7. focused spec 结果

命令（工作区内 `TMP/TMPDIR/TEMP/HOME/USERPROFILE` 指向 `.tmp-t622-spec/fs`，避免 DSH 沙箱拒绝子进程写系统 `%TEMP%`）：

```
crystal spec spec/m8_fast_path_store_spec.cr spec/m8_eval_cache_store_spec.cr \
  spec/m8_eval_single_entry_spec.cr spec/m8_lock_fast_path_spec.cr \
  spec/m8_install_fast_path_spec.cr --no-color
```

结果原文：

```
138 examples, 3 failures, 0 errors, 0 pending
Finished in 8:54 minutes
```

3 条失败全部是父提交 `4a79273` 的既有基线，非本任务引入：

1. `spec/m8_install_fast_path_spec.cr:1455`（`:1480` 断言）`changed` 多出 `bundle/ruby/4.0.0/.celerite-runtime-manifest.json`；
2. `spec/m8_install_fast_path_spec.cr:1507`（`:1532` 断言）同上；
3. `spec/m8_install_fast_path_spec.cr:1787`（`:1807` 断言）checksum tamper `status: 37`。

基线证据：`.tmp-t612-install-spec2.log`（task-621，62 examples, 3 failures）与 `.tmp-t612-head3.log` 的失败集合与上述一致。本任务新增/反转的全部用例均通过（138 个总数含新增 6 条）。

## 8. bench 实测

命令（只跑一次）：

```
ruby script/bench_m9.rb --runs 3 --artifact-dir .tmp-t622
```

宿主：Ruby 4.0.6 +PRISM `[x64-mingw-ucrt]`，Crystal 1.22.1，Windows x64；报告 `.tmp-t622/bench_m9_20261208T123445Z.json`（`host.git_head = 88f81cd`，未提交的工作树仅本证据文件）。

总体：

```
assertions: 45 passed / 0 known_gap / 1 failed / 0 unexpected_pass; unmeasured: 0; overall: FAIL
S3  celerite default exec   3  0.6786  FAIL 3/4
    FAIL S3.default_exec_loads_bundler: loaded=false bundler=1 ...
```

| 场景 | n | median_s | 判定 | 断言 |
| --- | --- | --- | --- | --- |
| S5 无变化 install | 3 | 0.2175 | PASS | 3/3 |
| S5d 默认路径无变化 install | 3 | 0.2273 | **PASS** | **2/2** |
| S5f 显式快路径无变化 install | 3 | 0.2235 | PASS | 5/5 |
| S5l 默认路径无变化 lock | 3 | 0.0877 | **PASS** | **4/4** |
| S5lf 显式快路径无变化 lock | 3 | 0.0899 | PASS | 5/5 |

detail 原文（JSON 报告）：

- `S5d.zero_rpc` = `[{"procs" => 0, "rpc" => 0}, {"procs" => 0, "rpc" => 0}, {"procs" => 0, "rpc" => 0}]`
- `S5d.zero_ruby_processes` = `[0, 0, 0]`
- `S5l.zero_rpc` = `[{"first" => {"procs" => 1, "rpc" => 1}, "second" => {"procs" => 0, "rpc" => 0}}, … ×3]`（`first` 是播种/建记录，`second` 才是被测的无变化 lock）
- `S5l.zero_ruby_processes` = `[0, 0, 0]`
- `S5l.exit_zero` = `[[0, 0], [0, 0], [0, 0]]`
- `S5l.lock_bytes_unchanged` = 三次均为 `["f1437f38…d36b", "f1437f38…d36b"]`（前后 SHA-256 相同）
- `S5f.fast_path_hit` = 三次均 `install hit (digest=…)` + `install record (digest=… nonce=…)`
- `S5lf.fast_path_hit` = 三次 `mint` 为 `lock miss (verdict:certificate-command)`，`measured` 为 `lock hit (digest=…)`
- `S5f.zero_rpc` / `S5lf.zero_rpc` = 三次均 `{"procs" => 0, "rpc" => 0}`；对应 `zero_ruby_processes` = `[0, 0, 0]`

结论：默认形态的 no-change install 与 lock 均从父提交的 `procs=1 rpc=9` / `procs=1 rpc=1` 转为 **`procs=0 rpc=0`**，S5d/S5l 的 known_gap 断言已升级为 pass（bench 的 `known_gaps` 列表同步清空，`unexpected_pass=0`）。唯一失败是既有的 `S3.default_exec_loads_bundler`（bench 的探针未同步 `b7948e2`，与本改动无关，未改其断言）。

## 9. 未验证 / 遗留

- 未跑全量 `crystal spec`（任务约束只跑相关文件）；未跑 differential / Ruby 2.7.2 / POSIX / macOS / Linux / 跨 ABI。
- `README.md` 只有 234 行且无 `CELERITE_FAST_PATH`，任务书所指 `README.md:386` 不存在，未改 README（如实披露）。
- `docs/roadmap.md:168` 未勾选（任务明确留给下一步）。
- hanlin-t620 审计原文未在本仓库检出，第 4.3 节 D2/D3/D4/D6/D7/D9 的「满足」沿用 lead 派单结论。

## 10. task-628 默认路径篡改 vendor/cache 的静默修复（P0）

- 缺陷：暖安装树（无待装 gem）且 `vendor/cache/<gem>.gem` 被同名异字节篡改时，默认 env 的 `celerite install --local` 退出 0，且 `refresh_app_cache` 把 `<install_root>/cache` 内的正确包复制回 `vendor/cache`（实测 SHA-256 `ba7ecb44…` → `6a877929…`）。参考语义与 task-483 的既有校验应为 exit 37，且不得改写篡改字节。
- 根因链：
  1. `src/celerite/install_fast_path.cr:224-228`、`:571-605`：`app_cache_incomplete_reason` 发现 lock CHECKSUMS 与 vendor/cache 实际摘要不符，返回 `app-cache:sha256:<full_name>`，快路径正确 miss。
  2. miss 后进入兼容路径；暖树 `specs` 全部已安装，`Installer#install` 在 `src/celerite/installer.cr:275` 直接返回 false，故 `verified_package_checksum`（`:222-233`）从未执行——校验缺口出现在「无待装 gem」而非快路径。
  3. `src/celerite/cli/commands_install.cr:1219-1221` 的 `refresh_app_cache` 在 vendor/cache 存在且非 frozen 时无条件运行；`:1732-1768` 从 `<install_root>/cache` 复制 gem，覆盖篡改文件后 exit 0。
- 修法：`src/celerite/cli/commands_install.cr` 在 `resolution.resolve!` 后新增 `verify_vendor_cache_checksums!`，遍历 GEM spec 的 lock `CHECKSUMS` sha256 条目，对 `<app_cache>/<full_name>.gem` 现算摘要；不符即抛 `LockfileChecksumMismatchError`（status 37），不改写文件。`disable_checksum_validation` 与无 CHECKSUMS 锁保持原语义；快路径命中条件未改，暖无篡改仍 0/0。
- 父红/子绿：`spec/m9_local_checksum_spec.cr` 新增 2 例（task-628）。父 `b8bbe36`（仅回退 src 修复）`2 examples, 2 failures`，均 `Expected: 37 / got: 0`；子树 `5 examples, 0 failures, 0 errors`。`CELERITE_FAST_PATH=0` 同场景同断言。**诚实披露**：本机父提交上 `CELERITE_FAST_PATH=0` 与 `CELERITE_EVAL_CACHE=0` 同样是 exit 0 + 静默修复，任务书所述「=0 已 exit 37」未复现；修法因此覆盖默认与关闭两条路径。
- bench：`ruby script/bench_m9.rb --runs 1` → `assertions: 82 passed / 0 known_gap / 0 failed / 0 unexpected_pass; overall: PASS`；S5d 5/5、S5l 7/7、S7 8/8 均 PASS（contract 内零 Ruby 进程断言）。
- 门禁：`crystal tool format --check src spec`、`ruby script/compat-claims-index --check`（320 claims）、`git diff --check`、`shards build` 均 exit 0。
- 未验证：全量 `crystal spec`；`spec/m8_install_fast_path_spec.cr` 未整跑（只跑 m9 全 5 例 + bench）；Linux/macOS/第二 ABI 未跑。

## 11. task-644 macOS S6d fast-path 平台证据的验证（macOS runner 不可得）

- 派单与现状：任务书写 HEAD 应为 `6350b72`，实际工作树 HEAD 为 `fac5143`（task-640 的文档提交），其父 `0f5bea5`（task-640）已把「fast-path 计划证据使用目标 Ruby 平台」落地；CI 红证据 run `48155853731` 的 head 是 `45abd7c`，早于该修法。故本轮不重复改 `src/`。
- 复核修法（`git show 0f5bea5 -- src/celerite/install_fast_path.cr`）：`plan_evidence`/`plan_digest` 新增 `platform : String?` 形参（`src/celerite/install_fast_path.cr:624-633`）；mint 传 `facts.platform.value`（约 `:351-352`）；hot 命中与 revalidate 改用 `hit.record.platform`（`:235`、`:285-287`）；native 记录查找改为 `platform = platform || Gem::Platform.local.to_s`（`:665`），与安装侧 `Installer#extension_platform`（`src/celerite/installer.cr:156-167`，桥端 `ruby_environment.platform`，回退 `Gem::Platform.local.to_s`）同源。`RuntimeFacts#platform_field`（`src/celerite/runtime_facts.cr:368-385`）已在 task-613 统一 Darwin arch（`arm64-darwin24` → `arm64-darwin-24`）。
- 新增 spec（本文件此前无该参数覆盖）：`spec/m8_install_fast_path_spec.cr:803`「keys native-extension plan evidence on the platform it is given」构造 `extensions/<platform>/<abi>/<full_name>/gem.build_complete`，断言 5 参 `plan_digest(..., "probe-platform")` 非 nil、`..., "probe-platform-other"` 为 nil。
- 父红/子绿：父 `6350b72` 干净导出到 `.tmp-644-parent` 后同文件同例编译失败 `Error: wrong number of arguments for 'Celerite::InstallFastPath.plan_digest' (given 5, expected 3..4)`（父红，编译期）；`fac5143` + 本改动 `1 examples, 0 failures, 0 errors, 0 pending`（子绿，82.56 ms）。
- 门禁：`crystal tool format --check src spec` exit 0；`ruby script/compat-claims-index --check` → `compat-claims: 320 claims, index up to date`；`git diff --check` exit 0；`shards build` 在本轮未改 `src/` 的 HEAD 上 exit 0（仅既有 `File.executable?` 2 条弃用告警）。
- macOS CI：未验证，不写成通过。
  - run `48161980966`（head `fac5143`）：ubuntu job `147827833992` success；macOS job `147816661793` `cancelled`、`steps=0`、`runner=""`，21:09:38Z 入队 → 21:24:39Z 取消；`gh run rerun 48161980966 --job 147816661793` 后新 job `147827830870` 21:26:03Z 入队 → 21:41:04Z 再次 `cancelled`（steps 空、runner 空）。
  - 换标签试验（首辅授权一次）：临时分支 `task-644-macos14-probe`（397b2a2，仅改 `runs-on: macos-14`）触发 run `48169414688`，macOS job `147843030766` 21:48:57Z 入队即 `cancelled`（steps 空、runner 空），ubuntu job `147843031353` success；随后已删除该分支（本地与远端），`main` 上 `runs-on` 仍为 `macos-latest`。
  - 结论：GitHub-hosted macOS runner 对本仓库两次（含换标签）均不可分配，`S6d.zero_procs_rpc` / `S6d.zero_ruby_processes` 在 `0f5bea5` 之后**仍未由 macOS CI 验证**；`docs/roadmap-evidence/M9-l181-bench.md:904` 的待办未被本轮关闭。
- 未验证：macOS 上的实际 mint/hit 时序与断言；全量 `crystal spec`；`spec/m8_install_fast_path_spec.cr` 整跑仍是 Windows 既有 3 例失败基线（`:1455`、`:1507`、`:1787`，父 `6350b72` 同样红，见 §7）；本轮 ubuntu 腿只跑 bench contract，不覆盖新增 spec。
