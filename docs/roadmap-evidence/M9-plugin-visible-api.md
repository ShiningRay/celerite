# M9 插件可见对象差分证据（task-546 / L109 最小切片）

## 结论

在真实 Bundler 上下文中执行的插件 hook 里，参考侧与 celerite 侧可见的 Bundler 对象面**逐字一致**（11 行探测、覆盖 10 个对象）。本切片只新增夹具、差分 spec、claims 与本文，**未改产品代码**：可见对象本就来自真实 Bundler 运行时，缺的是契约断言。

判据：`crystal spec spec/m9_plugin_visible_api_spec.cr` → `1 examples, 0 failures, 0 errors, 0 pending`。

## 参考锚点（`.upstream-specs/v4.0.24/bundler`，v4.0.24）

- `lib/bundler/plugin/api.rb:26`：`autoload :Source, File.expand_path("api/source", __dir__)`
- `lib/bundler/plugin/api.rb:33`：`def self.command(command, cls = self)`
- `lib/bundler/plugin/api.rb:43`：`def self.source(source, cls = self)`（`cls.send :include, Bundler::Plugin::API::Source`）
- `lib/bundler/plugin/api.rb:48`：`def self.hook(event, &block)`
- `lib/bundler/plugin/api.rb:55`：`def cache_dir` → `Plugin.cache.join("plugins")`（**实例**方法）
- `lib/bundler/plugin/api.rb:63`：`def tmp(*names)` → `Bundler.tmp(["plugin", *names].join("-"))`（**实例**方法）
- `lib/bundler/plugin/api.rb:67-73`：`def method_missing(name, *args, &blk)` 先 `Bundler.send(...)`（当 `Bundler.respond_to?(name)`），再 `SharedHelpers.send(...)`；`:75-78` 的 `respond_to_missing?` 同口径
- `lib/bundler.rb:345-347`：`def tmp(name = "")` → `Pathname.new(Dir.mktmpdir(["bundler", name]))`，故 `tmp("probe")` 的 basename 形如 `bundler<ts>-<pid>-<rand>plugin-probe`

## 我方锚点

- `assets/bridge/server.rb:147`：`def bridge_activate_bundler`——按 `CELERITE_REFERENCE_BUNDLER_LIB` / profile 版本激活真实 Bundler
- `assets/bridge/server.rb:1660`：`class PluginHookSpec`
- `assets/bridge/server.rb:1673-1761`：`def op_exec_plugin_hook(payload)`——`require "bundler"` + `require "bundler/plugin"`，按索引 `require` 各插件 `plugins.rb`，对 `-all` 事件以 `Bundler::Dsl.evaluate(...).dependencies` 作上下文调用注册块，并在 `StringIO` 中捕获 `$stdout`

即：hook 块在真实 Bundler 运行时里执行，`Bundler` 模块方法与 `SharedHelpers` 转发天然可见，无需我方另建 API 层。任务书写的 `1673-1763` 覆盖到方法结束后的空行与下一段注释；实际方法体到 `:1761` 收尾。

## 夹具 `fixtures/differential/plugin-visible-api/`

```
fixtures/differential/plugin-visible-api/
├── Gemfile
└── extra/
    ├── visible_api_app/                  # 应用侧 path 源 gem（无网络）
    │   ├── visible_api_app.gemspec
    │   └── lib/visible_api_app.rb
    └── visible_api_plugin/               # hook 插件
        ├── visible_api_plugin.gemspec
        ├── lib/visible_api_plugin.rb
        └── plugins.rb
```

`Gemfile`：

```ruby
# Path sources only (no network): the plugin-visible API probe must run offline.
gem "visible_api_app", path: "./visible_api_app"
```

`extra/visible_api_plugin/plugins.rb`（探针本体，节选核心）：

```ruby
def probes
  api = Bundler::Plugin::API.new
  {
    "bundler_version" => Bundler::VERSION,
    "definition_class" => Bundler.definition.class.name,
    "root_basename" => File.basename(Bundler.root.to_s),
    "settings_class" => Bundler.settings.class.name,
    "settings_path" => Bundler.settings[:path].inspect,
    "source_const" => defined?(Bundler::Source),
    "plugin_api_source_const" => defined?(Bundler::Plugin::API::Source),
    "api_cache_dir_basename" => File.basename(api.cache_dir.to_s),
    "api_tmp_basename" => File.basename(api.tmp("probe").to_s),
    "ui_class" => Bundler.ui.class.name,
    "respond_definition" => Bundler.respond_to?(:definition)
  }
end

def write(path)
  lines = probes.map { |key, value| "#{key}=#{value}" }.sort
  File.write(path, lines.join("\n") + "\n")
end

Bundler::Plugin.add_hook("after-install-all") do |_dependencies|
  marker = ENV["VISIBLE_API_MARKER"].to_s
  VisibleApiPlugin::Marker.write(marker) unless marker.empty?
end
```

约束落实：marker 路径取 `ENV["VISIBLE_API_MARKER"]`；`File.write` 截断写（hook 若二次触发仍只有一份探测集）；逐行 `key=value`、行序由 `sort` 固定；**无绝对路径**（root 与 cache_dir/tmp 只取 basename）；hook 不向 stdout/stderr 写任何内容。

## spec 结构 `spec/m9_plugin_visible_api_spec.cr`

- 两侧各一份 staged 副本：`<root>/{ref,cel}/app`，`extra/*` 复制进 app 根；`HOME`/`GEM_HOME`/`TMP`/`BUNDLE_PATH` 指向副本内，`BUNDLE_*`/`CELERITE_*`/`RUBYOPT`/`RUBYLIB` 全部隔离
- 参考侧：`ruby -I <repo>/.upstream-specs/v4.0.24/bundler/lib <repo>/.upstream-specs/v4.0.24/bundler/exe/bundle plugin install visible_api_plugin --path ./visible_api_plugin` 然后 `... install`
- 我方侧：`bin/celerite.exe plugin install visible_api_plugin --path ./visible_api_plugin` 然后 `bin/celerite.exe install`
- 断言：两侧 exit 0；两侧 marker 均存在；参考 marker 归一化后含 `bundler_version=4.0.24`；归一化后两文件**逐行相等**；两侧 stdout 均未回显 `bundler_version=`
- 归一化（`visible_api_normalize_marker`，注释说明理由）：`settings_path` 取 basename（两侧 staged 根不同）；`api_tmp_basename` 若以 `plugin-probe` 收尾则整值替换为 `bundler-TMP-plugin-probe`（`Dir.mktmpdir` 的进程级随机前缀不可比，保留后缀以证明参数被透传）。其余 9 行逐字比较。

## 两侧 marker 全文（实测）

staged 根：`…/.tmp-t546-drive/run/ref/app` 与 `…/run/cel/app`。

参考侧原始：

```
api_cache_dir_basename=plugins
api_tmp_basename=bundler20261207-20700-ghgq55plugin-probe
bundler_version=4.0.24
definition_class=Bundler::Definition
plugin_api_source_const=constant
respond_definition=true
root_basename=app
settings_class=Bundler::Settings
settings_path="C:/Users/ShiningRay/projects/ShiningRay/celerite/.tmp-t546-drive/run/ref/app/bundle"
source_const=constant
ui_class=Bundler::UI::Shell
```

celerite 侧原始：

```
api_cache_dir_basename=plugins
api_tmp_basename=bundler20261207-37680-hzj4tfplugin-probe
bundler_version=4.0.24
definition_class=Bundler::Definition
plugin_api_source_const=constant
respond_definition=true
root_basename=app
settings_class=Bundler::Settings
settings_path="C:/Users/ShiningRay/projects/ShiningRay/celerite/.tmp-t546-drive/run/cel/app/bundle"
source_const=constant
ui_class=Bundler::UI::Shell
```

原始字节差只有两处（`api_tmp_basename` 的进程随机前缀、`settings_path` 的 staged 根），归一化后逐行相等：

```
api_cache_dir_basename=plugins
api_tmp_basename=bundler-TMP-plugin-probe
bundler_version=4.0.24
definition_class=Bundler::Definition
plugin_api_source_const=constant
respond_definition=true
root_basename=app
settings_class=Bundler::Settings
settings_path=bundle
source_const=constant
ui_class=Bundler::UI::Shell
```

两侧跑完的 stdout/stderr：

- 参考 `plugin install`：`Resolving dependencies...` / `Installed plugin visible_api_plugin`，exit 0，stderr 空
- 参考 `install`：`Resolving dependencies...` / `Bundle complete! 1 Gemfile dependency, 1 gem now installed.` / ``Bundled gems are installed into `./bundle` ``，exit 0，stderr 空
- celerite 两条命令同上，逐行一致，exit 0，stderr 空

## 红/绿原文

**红（父提交 `4462828` 的干净 worktree `.tmp-t546-red`，仅放新 spec、不放夹具）**

```
$ crystal spec spec/m9_plugin_visible_api_spec.cr
E

Failures:

  1) plugin-visible Bundler object contract records the same hook-visible Bundler objects as the reference

       Error opening file with mode 'r': 'C:\\Users\\ShiningRay\\projects\\ShiningRay\\celerite\\.tmp-t546-red\\fixtures\\differential\\plugin-visible-api\\Gemfile': 系统找不到指定的路径。 (File::NotFoundError)
         from C:\msys64\ucrt64\share\crystal\src\crystal\system\win32\file.cr:31:7 in 'open'
         from C:\msys64\ucrt64\share\crystal\src\file.cr:176:20 in 'new_internal'
         from C:\msys64\ucrt64\share\crystal\src\file.cr:546:12 in 'copy'
         from C:\msys64\ucrt64\share\crystal\src\file_utils.cr:94:5 in 'cp'
         from .\m9_plugin_visible_api_spec.cr:67:3 in 'visible_api_stage'
         from .\m9_plugin_visible_api_spec.cr:168:9 in 'visible_api_side_run'
         from spec\m9_plugin_visible_api_spec.cr:207:17 in '->'
```

结果 `1 examples, 0 failures, 1 errors, 0 pending`，exit 1。

**红（父提交 + 新夹具 + 新 spec 一起）**：**绿**，`1 examples, 0 failures, 0 errors, 0 pending`（2.96s）。这是必须报告的前提被推翻项，见下节。

**绿（子提交，工作树）**

```
$ crystal spec spec/m9_plugin_visible_api_spec.cr
.

Finished in 3.42 seconds
1 examples, 0 failures, 0 errors, 0 pending
```

**回归（既有 plugin 端到端 spec）**

```
$ crystal spec spec/m7_plugin_hooks_registration_spec.cr
....

Finished in 7.88 seconds
4 examples, 0 failures, 0 errors, 0 pending
```

（首跑 4 例全 error，原因是 Crystal spec 辅助把临时目录建在 `C:\Users\ShiningRay\AppData\Local\Temp` 被本会话沙箱拒绝：`Unable to create directory: '…\\celerite-spec-…proj': 拒绝访问。 (File::AccessDeniedError)`。把 `TMP`/`TEMP`/`TMPDIR` 指到仓库内目录后转绿——环境前置，不是代码问题。）

## 门禁

| 门禁 | 结果 |
| --- | --- |
| `crystal tool format --check src spec` | exit 0 |
| `shards build` | exit 0（仅 2 条既有 `File.executable?` 弃用告警） |
| `ruby script/compat-claims-index --check` | `compat-claims: 307 claims, index up to date`，exit 0 |
| `git diff --check` | exit 0 |

## claims

- `docs/compat-claims/M7-6-plugins.md` 新增 `C-M7-6-043`「插件可见对象契约（Bundler 模块 + SharedHelpers + Plugin::API）已与参考差分一致」（状态 已实现，判据 `crystal spec spec/m9_plugin_visible_api_spec.cr`）
- `docs/compat-claims/cross-cutting.md` 新增 `C-cross-015`「`bundler/inline` 的 path 源用例在两侧同形（L180）」（状态 已实现，判据 `crystal spec spec/m9_differential_inline_spec.cr`；该 spec 本轮实测 `2 examples, 0 failures`）
- 索引 305 → 307 claims

`bundler/inline` 落点说明：仓库没有 M9 域 claims 文件；`M8-batch-bridge.md` 头部自述范围是 `docs/roadmap.md` §M8，`bundler/inline` 属 §M9 L180；已有 L180 结论（exec 信号、`Kernel.load` 适配器）落在 `cross-cutting.md` 的 `C-cross-001/002`，故按该文件既有编号规则记为 `C-cross-015`。

## 未验证

- hook 上下文的 `PluginHookSpec` 差异（参考同进程二次加载导致重复触发，见 `C-M7-6-041`）未在本切片断言
- `Bundler.definition` 在 hook 内触发的额外 lock 解析未单独测量（只断言 `definition_class`）
- `Bundler.ui` 只断言类名 `Bundler::UI::Shell`，交互（`ui.info`/`ui.warn` 输出面）未测
- Windows 上 Fiddle 相关面（`SharedHelpers` 的 `fiddle` 分支）不在探测范围
- 夹具与 spec 的 POSIX 形态未跑；本切片只在 Windows + Ruby 4.0.6 上实测
