# M8 L161 只读闭合审计（task-294）

## 结论

**L161 仍不可勾。** 当前 `825da59b8090362550bfe69d2c28c139fcbad116` 已实现 S1、S2、S3a、S3b；S3c 已有相当部分定向证据，但**不是只差 Rails 冒烟**。仍缺 Rails 正例、Resolution 层的 timeout/超限/UnknownOp 端到端负向、真实候选与请求/响应容量、超时清理和破坏性故障证据。S4 尚未完成，且不能由 task-282 的通用 Rails 矩阵自动替代。

本审计只读源码、claims、协议、历史证据与 GitHub Actions 元数据；未运行 Crystal build/spec、Ruby harness、differential、Rails 或 collector。下文“已验证”仅指账本或现存 spec/run 已记录的证据，不代表 task-294 复跑。

## 审计基线

- 工作树：`C:/temp/celerite-t294`
- HEAD：`825da59b8090362550bfe69d2c28c139fcbad116`
- 起始 `git status --short`：空
- 判据：`docs/roadmap.md:161`、`docs/roadmap.md:168`
- 协议：`docs/roadmap-evidence/M8-batch-protocol.md:233-269`
- S3 设计：`docs/roadmap-evidence/M8-batch-solver-s3-plan.md:280-339`
- 旧主报告仅按标题《M8 closure audit》参考，不引用其行号。

## 逐项判定

| 项 | 当前实现与证据 | 判定 |
|---|---|---|
| S1：纯数据 schema/harness | `C:/temp/celerite-t294/assets/bridge/solve_batch.schema.json`、`C:/temp/celerite-t294/assets/bridge/solve_batch.rb`；C-M8-1-021，`docs/compat-claims/M8-batch-bridge.md:250-256` 记录 Ruby harness 24/0、Crystal 1/0 | **已实现、已验证（历史定向）** |
| S2：Ruby solve_batch op | C-M8-1-024，`docs/compat-claims/M8-batch-bridge.md:310-316`：proto/feature/dispatch、32 MiB 请求、8 MiB 响应、全阶段 timeout、4.0.24 deterministic Rubygems/pure_data；harness 35/0、Crystal 2/0 | **已实现、已验证（桥层）**；未接 Crystal client/CLI 的旧边界已由 S3a/S3b 推进 |
| S3a：Crystal DTO/canonical/严格响应 | `C:/temp/celerite-t294/src/celerite/bridge/solve_batch.cr`；C-M8-1-028，`docs/compat-claims/M8-batch-bridge.md:333-339`：21/0、M8 家族 248/0；base `d9009b1` 反假绿报 `Error: undefined constant Celerite::Bridge::SolveBatch` | **已实现、已验证（协议层）**；真实闭包/Rails 未验 |
| S3b：Resolution 接入与候选闭包 | `C:/temp/celerite-t294/src/celerite/resolution.cr:1216-1838`；C-M8-1-033，`docs/compat-claims/M8-batch-bridge.md:388-396`；实现提交 `d087699`、`112670f`、`8e1fa03`，证据提交 `5a1791c`。BFS root∪locked、一次 solve、不回填后重跑 solver、成功回填 chosen/variants/extras/current_index/edges | **已实现、已验证（定向）** |
| S3c：负向/双 profile/Rails/上限 | 负向与语义失败 spec 已覆盖多项；双 profile 七夹具已跑；Rails、容量、超时清理、断网/并发/破坏性注入未跑 | **部分实现、未闭合** |
| S4：真实 Rails 全矩阵与性能/上限量化 | task-282 最终矩阵装具存在，但 C-M8-1-034 仍“未验证”；run `46018256927` 在 collector seed 阶段因 `Errno::ESRCH` 失败 | **未验证** |

## S3c 是否只差 Rails 冒烟

**不是。** 可分为“已有证据”和“仍缺证据”两层。

### 已有证据

1. **Resolution 负向与语义失败**：`C:/temp/celerite-t294/spec/m8_resolution_solve_batch_spec.cr:8-252` 覆盖一次请求、复用 evaluation、2.7.2/unknown/broken/unlock 零 solve、chosen/variants/extras/edges、locked_base、协议/schema/identity/closure 回落、跨 source 原子回落、`requirements_conflict`/`ruby_incompatible`/`platform_unavailable` 不回落、未知语义类别不二次求值。
2. **客户端边界**：`C:/temp/celerite-t294/spec/m8_solve_batch_client_spec.cr:301-324` 覆盖请求字节上限与凭据 URI；`:393-446` 覆盖 bounded failure、缺边/未知 source/digest/type、响应字段与截断 JSON；`:464-486` 覆盖响应超限、32 MiB preflight、8 MiB transport overflow；`:490` 覆盖 opt-in 安全诊断。
3. **双 profile 定向 differential**：C-M8-1-033 记录 `install-fresh lock-file-pin lock-file-update lock-file-unlock update-conservative platform-variant-fail ruby-api` 在 Bundler 4.0.24 与 2.7.2 下各 7 passed/0/0。
4. **task-277 的 7×2 是远程 fixture differential，不是 Rails。** 证据见 `docs/compat-claims/M8-batch-bridge.md:388-396`；不得把夹具数量写成 Rails 规模验证。

### 仍缺证据

1. **真实 Rails 8.0.2 / 64-gem 最小冒烟**：必须证明 eligible 4.0.24 正例实际调用 `solve_batch`，并比较 lock、exit、RPC 与 bytes；2.7.2 应走兼容回落且 solve 计数为零。空 Gemfile 的真实 server 探针不证明真实依赖闭包。
2. **Resolution 层三类负向端到端**：timeout、请求/响应超限、`UnknownOp` 在桥/client 有单测，但现存 grep 未证明 `Resolution` 对这些失败的回落、统计与输出行为。需要新增 focused spec，不能只引用 client 单测。
3. **真实超时清理**：60 s timeout 常量和 bounded failure 已存在，但未证明子进程、临时文件、共享桥会话与后续请求可继续使用。
4. **候选与传输上限量化**：`docs/roadmap-evidence/M8-batch-solver-s3-plan.md:102-180` 的 100000 总候选、4096 source、10000 name、32 MiB request、8 MiB response 尚未做边界容量/性能测试；真实 Rails 的候选数、请求字节、响应字节也未记录。
5. **破坏性故障**：缺边、错 digest/type 等有协议负例，但断网、并发、半写入、服务端中途退出、超限后同进程恢复等未验证。
6. **平台与第二 ABI**：Linux/macOS、第二 Ruby ABI 未验证。

## S4 与 L166 的关系

- S3c 通过后才进入 S4；S3c 的 Rails 冒烟不等于 S4。
- S4 的最小完整内容是：真实 Rails 全矩阵、双 profile 全量定向回归、cold/hot/noop 性能、候选与请求/响应上限量化。设计依据：`docs/roadmap-evidence/M8-batch-solver-s3-plan.md:280-311`。
- L166 的 task-282 最终矩阵可复用**同一不可变 commit、同一环境、同一 raw artifact 与同一 validator 绿灯**，但只能覆盖通用 cold/hot/noop × YJIT、lock/gemspec parity、CPU/RSS/RPC/IO。
- **当前矩阵不能自动算作 L161 S4 的正例。** `C:/temp/celerite-t294/script/bench_m8.rb:592-606` 的 cold 工作树会复制固定参考锁；hot 执行 `check`、noop 执行 `install`（`:716-724`）。这些路径可能走 evaluation/InstallFastPath，不能证明发生了 solve_batch。S4 必须增加 fresh/unlock/update 的 Rails 求解场景，并记录实际 `solve_batch` op 计数；只记录 `procs/rpc` 不足以证明走到 solver。
- 因此可共享一次 full benchmark 的产物，但 L161 还需一份 solver-specific Rails 正例与双 profile 证据；L166 仍需完整 12 单元矩阵。

## 最小剩余切片与任务书

### task-295-A：S3c 闭合

**目标**：把 S3c 从“部分验证”推进到可验收，不触碰 S4 全矩阵。

**写入范围**：

- `C:/temp/celerite-t294/spec/m8_resolution_solve_batch_spec.cr`
- `C:/temp/celerite-t294/spec/m8_solve_batch_client_spec.cr`
- `C:/temp/celerite-t294/test/solve_batch_harness_test.rb`
- 新增一个 Rails 8.0.2/64-gem fixture 与 differential case，建议名 `rails-8.0.2-64-solve-batch-smoke`
- 仅本任务相关证据文档；不改 roadmap/claims 的完成状态，除非首辅另行授权。

**验收标准**：

1. 新增 Resolution focused cases：timeout、request/response 超限、`UnknownOp`；断言 exit/stdout/stderr、solve/evaluate 次数、回落原子性与后续请求可恢复。
2. 真实 Rails fixture 使用 Bundler 4.0.24 时 solve 正例计数 > 0，lock 与参考逐字一致；2.7.2 时 solve 计数为 0 且兼容结果一致。
3. 记录真实候选数、request bytes、response bytes、wall；对 32/8 MiB、100000/4096/10000 上限做边界用例，超限必须有界失败且不污染后续请求。
4. 旧二进制或测试注入 `try_solve_batch = nil` 的负对照必须证明正例不是假绿。
5. 既有六文件 spec、harness、双 profile 七夹具保持全绿。

**精确命令**（在完整 PATH、隔离 HOME/TMP/CACHE 下执行）：

```bash
crystal tool format --check src spec
shards build
crystal spec spec/m8_resolution_solve_batch_spec.cr spec/m8_solve_batch_client_spec.cr spec/m7_ruby_runtime_enforcement_spec.cr spec/m7_resolve_reason_spec.cr spec/m7_resolver_version_union_intersect_spec.cr spec/m7_resolver_ruby_constraints_spec.cr
ruby test/solve_batch_harness_test.rb
BUNDLER_REF_VERSION=4.0.24 script/differential install-fresh lock-file-pin lock-file-update lock-file-unlock update-conservative platform-variant-fail ruby-api
BUNDLER_REF_VERSION=2.7.2 script/differential install-fresh lock-file-pin lock-file-update lock-file-unlock update-conservative platform-variant-fail ruby-api
CELERITE_BRIDGE_STATS=1 BUNDLER_REF_VERSION=4.0.24 script/differential rails-8.0.2-64-solve-batch-smoke
CELERITE_BRIDGE_STATS=1 BUNDLER_REF_VERSION=2.7.2 script/differential rails-8.0.2-64-solve-batch-smoke
git diff --check
```

**停止条件**：真实 Rails 正例无 solve 计数、lock/exit 不一致、2.7.2 误走 solver、超限无界、timeout 后桥不可恢复、任一负向出现二次求值或非原子回落，立即停止并报失败；不得用空 Gemfile 或 task-277 7×2 夹具代替。

### task-295-B：S4 / L161 最终证据

**前置**：task-295-A 通过。

**目标**：在真实 Rails 上同时满足 S4 的求解、双 profile、性能与上限证据；与 L166 full matrix 共用 raw artifact，但保留 solver-specific 正例。

**验收标准**：

1. 不可变 commit；full matrix 为 celerite/bundle × cold/hot/noop × YJIT off/on，共 12 单元，每单元 warmup 1、n=5。
2. 每单元 lock SHA、normalized gemspec count/manifest parity；collector complete；wall、root/tree CPU、root/tree RSS、root/tree IO 齐全。
3. celerite 的 `procs/rpc/req_bytes/resp_bytes` 齐全，bundle 明确 N/A；YJIT off/on fail-closed。
4. solver-specific fresh/unlock/update 场景实际 solve > 0，并记录候选/请求/响应规模；不得把 no-op/check 的零 solve 当正例。
5. validator 生成 `summary.json`、`summary.tsv`、`validator.json`，零 error；raw samples 与 checksums 可复核。

**精确命令**：

```bash
HEAD_SHA=$(git rev-parse HEAD)
test -z "$(git status --porcelain)"
gh workflow run m8-rails-final.yml --repo ShiningRay/celerite --ref <REMOTE_REF> -f baseline_sha="$HEAD_SHA" -f mode=full
gh run watch <RUN_ID> --repo ShiningRay/celerite --exit-status
gh run download <RUN_ID> --repo ShiningRay/celerite --name "m8-rails-final-<RUN_ID>-1-$HEAD_SHA" -D <ARTIFACT_DIR>
ruby script/bench_m8.rb --validate-only --out <ARTIFACT_DIR> --scratch <SCRATCH_DIR>
```

随后执行 task-295-A 的双 profile 七夹具与 Rails solver-specific case，并将输出归入同一证据包。

**停止条件**：缺任一矩阵单元、collector incomplete、parity 不一致、无 validated summary、无 solver 正例、性能字段缺失或样本无法复核，即判 S4 未验证。

## 串并行建议

- task-295-A 与 L166 的 collector 修复可并行，二者代码与测试范围不重叠。
- task-295-B 必须串行等待 task-295-A；full matrix 与 L166 full matrix 可在同一不可变 commit 上合并执行，但 solver-specific 场景不得省略。
- roadmap/claims 的最后状态更新必须在独立验收之后串行进行。

## 未验证项汇总

- 真实 Rails solve_batch 正例与 2.7.2 回落。
- Resolution 层 timeout/超限/UnknownOp 端到端。
- 60 s 超时清理、断网、并发、半写入与破坏性故障。
- 候选/请求/响应上限的真实容量与性能。
- S4 full matrix、solver-specific 正例、wall/CPU/RSS/RPC/IO 最终值。
- Linux/macOS、第二 Ruby ABI。
