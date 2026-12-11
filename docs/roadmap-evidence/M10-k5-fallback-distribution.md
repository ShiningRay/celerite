# M10 K5 核查：纯 Ruby fallback / feature detect / 失败行为 / 分发

- 任务：task-20（roadmap `docs/roadmap.md:197`）
- 基准：`7e1a7e8`（`origin/milestone/m10`，main 合并后）
- 核查日期：2026-12-11
- 结论：feature detect、失败行为、分发三项 PASS（有实测与 spec 锚点）；「纯 Ruby fallback」无内嵌 Crystal 二进制时不存在全功能路径，记为 GAP（K4 未进入，该分支属 K4 产物）。本次补一条 failure-behavior spec 覆盖 resident worker 的 opt-in fallback 与 refusal 计数，并实测绿。

## 一、纯 Ruby fallback

| 事实 | 证据 | 状态 |
| --- | --- | --- |
| gem 自带 Ruby shim 只按平台挑选内嵌二进制，不是纯 Ruby 引擎 | `exe/celerite:19-37` 扫描 `lib/celerite/<platform>` 匹配 `Gem::Platform.local` | PASS（实现如此） |
| 平台不匹配显式 abort，不静默降级 | `exe/celerite:39` `abort "celerite: no shipped binary matches platform #{host}"` | PASS |
| 无 Bundler gem 时 shim 不阻塞，交引擎自有解析 | `exe/celerite:44-51`（`rescue Gem::LoadError` 分支，注释写明回退） | PASS |
| 纯 Ruby 件存在但仅承载适配层 | `assets/bridge/server.rb:25-29` 只 require stdlib（json/ripper/stringio/digest/rbconfig），由 Crystal 进程 spawn | GAP |
| 「无内嵌 Crystal 二进制也能跑完整 CLI」的纯 Ruby 路径 | 不存在：引擎本体是 Crystal 原生二进制；纯 Ruby 全功能 fallback 属 K4 分支产物 | GAP（K4 未进入） |

## 二、feature detect

| 项 | 证据 | 状态 |
| --- | --- | --- |
| Ruby 版本探测与拒绝 | `src/celerite/ruby_runtime.cr:9,17` `validate_version!` 抛 `RubyVersionMismatch`（status 18） | PASS |
| 版本探测用例 | `spec/m7_ruby_runtime_spec.cr:23,98,116`；`spec/m7_ruby_runtime_enforcement_spec.cr:33,46,61` | PASS |
| Bundler profile 默认与非法值 | `spec/m7_profile_version_spec.cr:39-93`（默认 4.0.24；2.7.2/9.9.9/空白均覆盖） | PASS |
| REFERENCE_BUNDLER_LIB 空/不存在 | `spec/m8_bridge_empty_ref_lib_spec.cr:3-47` | PASS |
| profile 对外可见 | `bundle version` 打印 profile：`spec/cli_spec.cr:8`、`spec/m7_version_spec.cr:4-42` | PASS |
| 系统无 ruby 可执行的前置探测 | 无：bridge spawn 时才失败（`resident_worker.cr:232-262` spawn_failed/timeout） | GAP |
| shim 平台 abort 的 spec | 无（需 gem 布局，spec 不能直接覆盖 `exe/celerite`） | GAP |

## 三、失败行为

| 失败面 | 实现 | 断言 |
| --- | --- | --- |
| 请求超时 | `src/celerite/bridge/client.cr:1694-1695` `BridgeError.new("Timeout", "bridge request timed out after #{limit.total_seconds}s")` | `spec/m7_bridge_long_operations_spec.cr:11,52` 逐字断言 |
| 非法协议/非 JSON | `client.cr:1684` 非 JSON → `ProtocolError`；`client.cr:1722-1725` proto/id 校验 | `spec/m8_bridge_proto_spec.cr:93-137` |
| worker 不可用/启动失败/超时 | `resident_worker.cr:204-223`（worker_unavailable）、`:232-262`（spawn_failed/timeout） | 计数在 `Stats :48-110` |
| opt-in fallback 与 refusal | `resident_worker.cr:355-367`：有 fallback 且 `CELERITE_BRIDGE_WORKER_FALLBACK` 开启才执行并计 `Stats.fallback`；有 fallback 未开启则计 `Stats.fallback_refusal` 后原样抛错 | 本提交新增 `spec/m10_k5_worker_fallback_spec.cr` |

新增 spec 覆盖三点：① `fallback_enabled?` 真值表（nil/`""`/`"0"` 关，`"1"`/`"true"` 开）；② opt-in 时 `installed_specs` 走 fallback 且 `fallbacks=1`、`fallback_refusals=0`；③ 未 opt-in 时即使调用方提供 fallback 也抛 `Worker::Error` 且 `fallback_refusals=1`、`fallbacks=0`。两例均把 `RUBY` 指向不存在路径强制 worker 启动失败，不依赖本机 Ruby 安装。

实测（本机，Crystal 1.22.3，2026-12-11）：

```
$ crystal spec spec/m10_k5_worker_fallback_spec.cr
...
3 examples, 0 failures, 0 errors, 0 pending
```

GAP 保留：worker 计数只在 opt-in 路径暴露 `Stats.line`；CLI 是否存在 `--stats` 出口未验证（本任务未查 CLI 参数层，不冒充结论）。

## 四、分发

| 项 | 证据 | 状态 |
| --- | --- | --- |
| gem 自包含各平台二进制与运行库 | `celerite.gemspec:31-48`（文件清单含 `lib/celerite/<platform>/` 的二进制与 `.dylib/.so/.dll`） | PASS |
| 只产出元数据 gem 的情形有说明 | `celerite.gemspec:3-10`（未设 `CELERITE_GEM_PLATFORM` 时不打包平台件） | PASS |
| 不替换用户 RubyGems：一次性 GEM_HOME 冒烟 | `script/gem:5-7`（安装后必须回答 `celerite version`） | PASS |
| 引擎选择可见、不隐藏 | `exe/celerite:41-57` 导出 `CELERITE_BRIDGE_SERVER` / `CELERITE_REFERENCE_BUNDLER_LIB` / `CELERITE_PROFILE_BUNDLER_VERSION`，caller env 优先；`client.cr:282-305` 暴露 `CELERITE_BRIDGE_STATS/TRACE/FAST_PATH_DEBUG` 等；`cli/commands_install.cr:2442-2444` 以 `stderr.puts "celerite-runtime: auto fallback (#{reason})"` 显式披露 fallback | PASS |

## 五、结论与未做

- PASS：feature detect（版本/profile/ref lib）、失败行为（超时/协议/worker；补 spec 后 fallback 与 refusal 均有断言）、分发（自包含打包、一次性 GEM_HOME、引擎选择可见）。
- GAP：纯 Ruby fallback（无内嵌二进制时的全功能路径）不存在，依赖 K4；无 ruby 可执行的前置探测缺失；shim 平台 abort 无 spec；CLI stats 出口未验证。
- roadmap `:197` 维持未勾：该项要求「明确」四要素，本次把四要素落成证据档并补 failure-behavior spec；但不宣称 K5 完成（纯 Ruby fallback 与 K4 相关，且未做 `crystal tool format` 之外的整树回归）。
