# M7 L106 CLI 面收口证据（task-609）

本文件记录 `docs/roadmap.md:106` 勾选所依据的实测与登记。审计来源：hanlin-t603（子句逐项审计）、dalisi-t608（独立核验）。判据全部在 `f55128c` + 本任务工作树上重跑。

## task-609

### 逐子句状态

| 子句 | 状态 | 证据 |
| --- | --- | --- |
| 内置命令 | 部分满足 → claim 已补登 | 命令表见 `src/celerite/cli/commands.cr:171-240`；`open`/`licenses`/`init`/`cli_help`/`viz`/`inject` 新增 C-M7-3-037～042；`add`/`remove` 由 C-M7-5-012 的「指引」行指向既有 spec 与夹具 |
| flags | 部分满足 → S1–S3 已对齐 | `src/celerite/cli/commands.cr:872-885` 的 `reject_unknown_switches`；差分 `version-unknown-switch`/`plugin-unknown-subcommand`/`install_or_cli_help-unknown-switch` 两 profile 各 3 passed；`crystal spec spec/m7_unknown_switch_alignment_spec.cr` 6 例 |
| help | 满足（行尾归一后） | `celerite --help` 对 `bundle help` 原始字节相等（3969 bytes，`cmp` 无差异）；32 条命令 `help` 行尾归一后逐字一致（hanlin-t603） |
| 错误格式 | 部分满足 | 未知开关 15（`commands.cr:885`）、未知子命令 15（`commands.cr:258`/`:674`、`commands_surface.cr:2917`）、`RemovedError` 9（`commands.cr:3894-3918`）；stderr 行尾 LF 对参考 CRLF 记 C-M7-3-027 |
| doctor 诊断面 | 已声明差异 | C-M7-3-031/036 |
| option 表 | 已声明差异 | C-M7-3-033（无手册页命令只渲染 usage + class options + 描述） |
| console 交互 | 未验证 → 已声明差异 | C-M7-3-021 改判；TTY 不可在夹具管道内自动化，交互会话无自动化证据 |

### 审计锚点（提交 `f55128c` 当前行号）

- `src/celerite/cli/commands.cr:159-238`：`--help` 截获与 `dispatch` 的命令 `case` 表（含 `viz`/`inject` 4.0.24/2.7.2 分派）。
- `src/celerite/cli/commands.cr:884-1065`：`reject_unknown_switches`（`:885` 拼 `Unknown switches "..."`）与各命令开关白名单（`SWITCH_FLAGS_CLASS`/`SWITCH_VALUES_CLASS`、`INIT_SWITCH_*`、`OPEN_SWITCH_*`）。
- `src/celerite/cli/commands.cr:387-400`：命令名扩展与 4.x `install_or_cli_help` 弃用别名（`:404-408` 提示文案）。
- `src/celerite/cli/commands.cr:1231`：`def self.version(worded : Bool, stdout : IO, stderr : IO, rest : Array(String)) : Int32`（审计口径 `:1219` 在 `0411033` 后位移）。
- `src/celerite/cli/commands_surface.cr:2912-2917`：`plugin` 未知子命令的 Thor `tr("-", "_")` 归一与 `Could not find command "__zzz_unknown".`。

### S1–S3 修后实测（`0411033`）

```
$ bash script/differential version-unknown-switch plugin-unknown-subcommand install_or_cli_help-unknown-switch
PASS version-unknown-switch (exit=15)
PASS plugin-unknown-subcommand (exit=15)
PASS install_or_cli_help-unknown-switch (exit=15)
differential (4.0.24): 3 passed, 0 failed, 0 skipped

$ BUNDLER_REF_VERSION=2.7.2 bash script/differential version-unknown-switch plugin-unknown-subcommand install_or_cli_help-unknown-switch
differential (2.7.2): 3 passed, 0 failed, 0 skipped
```

原始字节（4.0.24，`celerite.exe`）：

- `version --zzz-unknown` → exit 15，stderr `Unknown switches "--zzz-unknown"\n`。
- `plugin __zzz_unknown` → exit 15，stderr `Could not find command "__zzz_unknown".\n`。
- `install_or_cli_help --zzz-unknown` → exit 15，stderr `Unknown switches "--zzz-unknown"\n`（4.0.24 别名无方法选项，见 `commands.cr:117-124`）。

### 本轮新增命令差分（4.0.24，13/13 passed）

```
PASS cli-help (exit=0)            PASS licenses-order (exit=0)
PASS cli-help-extra-arg (exit=15) PASS licenses-path-source (exit=0)
PASS cli-help-unknown-switch (15) PASS open-no-arguments (exit=15)
PASS init-fresh (exit=0)          PASS open-extra-arguments (exit=15)
PASS init-exists (exit=1)         PASS removed-viz (exit=9)
PASS init-verbose (exit=1)        PASS removed-inject (exit=9)
PASS unknown-switch-licenses (exit=15)
differential (4.0.24): 13 passed, 0 failed, 0 skipped (documented deferrals)
```

### help 字节证据

```
$ bundle help > ref-help; celerite --help > cel-help
ref exit=0  cel exit=0
help stdout identical (byte-for-byte)
ref bytes: 3969  cel bytes: 3969
```

### `viz`/`inject` 原始字节（4.0.24）

- `viz`：两侧 exit 9，stderr 均 `[REMOVED] The \`viz\` command has been renamed to \`graph\` and moved to a plugin.` + `See https://github.com/rubygems/bundler-graph`；仅行尾差别（参考 CRLF、本仓 LF，C-M7-3-027）。
- `inject`：两侧 exit 9，stderr 均 `[REMOVED] The \`inject\` command has been replaced by the \`add\` command`；行尾差别同上。

### `bundle version` 日期差异核实

- 打包 gem（`C:/Ruby40-x64/.../bundler-4.0.24/lib/bundler/build_metadata.rb:7`）`@built_at = "2026-11-05"`，实测 `bundle version` = `4.0.24 (2026-11-05 commit 3b396e4)`，与 `celerite version` 逐字相同。
- 源码树（`.upstream-specs/v4.0.24/bundler/lib/bundler/build_metadata.rb:7`）`@built_at = nil`，`:21` 回落 `Time.now.utc`，故源码树参考在 `2026-12-08` 打印 `4.0.24 (2026-12-08 commit 3b396e4)`（dalisi-t608）。差异仅在源码树运行形态出现，按 C-M7-3-043 登记为已声明差异。
- 差分归一化 `script/differential:116` 把 `YYYY-MM-DD` 折成 `{DATE}`，`version-plain` 因此通过——这也是该差异必须单列 claim 的原因。

### 前提修正

- 任务书称「当前 311 条 claim」；重生前实测为 312（`README.md` 汇总行），本轮 +7 后为 319（已实现 270 · 已声明差异 42 · 未实现 1 · 未验证 1 · 已取代 5）。
- 任务书按 dalisi-t608 描述参考 `bundle version` 为 `2026-12-08`：该值只在未构建源码树形态出现；打包 gem 与打包安装的 4.0.24 打 `2026-11-05`，与本仓一致。C-M7-3-043 正文按机制写，不改事实。
- `init` 无法判「已实现」：`--gemspec` 选项被接受但未生效、不可写目录检查缺失（C-M7-3-039 记已声明差异）。

### 未验证项

- POSIX（Linux/macOS）未跑：本机只有 Windows，`script/differential` 的等价环境未在 POSIX 复核。
- 2.7.2 profile 的 `install_or_cli_help` 不存在：参考 2.7.2 无该命令，`version-unknown-switch` 等三例在 2.7.2 通过不覆盖该别名；4.x 别名只在 4.0.24 验证。
- 真实网络：`licenses`/`open` 的远程源路径未走真实网络，全部夹具走本地 gem-index。
- 2.7.2 的 `removed-viz`/`removed-inject` 夹具仍 `deferred-2.7.2`（C-M7-3-041/042 的已声明差异）。

### 门禁

- `ruby script/compat-claims-index` → `compat-claims: 319 claims, index written (13 files)`；`--check` → `index up to date`（EXIT 0）。
- `crystal tool format --check src spec` → 0（本任务只改 `docs/**`）。
- `git diff --check` → 空。
