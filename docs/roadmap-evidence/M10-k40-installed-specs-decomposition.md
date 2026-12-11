# M10 K4.0：installed_specs 内部分解（task-3）

- 任务：`docs/roadmap-evidence/M10-plan.md` §4 任务表 K4.0 行、§7 未验证清单第 3 条——把 M3 实测 installed_specs 476.8 ms 分解，定 K4 收益是否成立。
- 基准事实：M3 per-op（4.0.24 compat，11 RPC Σ888.7 ms）installed_specs 476.8 ms，为最大段（`docs/roadmap-evidence/M10-measurements.md:212`，占 compat wall 1564.4 ms 约 30%）。
- 执行：hanlin-bianxiu（翰林院编修），2026-12-11，仓库 main HEAD `ef72bf1` 上计量（提交分支 milestone/m10，见 §6）。

## 1. 口径与锚点（对齐参考实现）

| 段 | 参考实现锚点（assets/bridge/server.rb） |
| --- | --- |
| spec 集合构造 | `:1234` `entries = Gem::Specification.to_a.map { \|spec\| [spec, nil] }`（op_installed_specs 起于 `:1225`） |
| extra_dir Ruby-format 求值 | `:1236-1238` `Dir[File.join(extra_dir, "*.gemspec")].sort.each` → `Gem::Specification.load(path)`（含 rescue） |
| 序列化回传 | `:1569-1570` 注释「Write the Marshal'd specification … the way RubyGems does」；`:1615-1616` stub 实为 Ruby-format（`spec.to_ruby_for_cache`）；dalisi-t742 caveat ⑤ 已核：`:1534-1537` 仅覆盖 Ruby-format，Marshal 口径在 `:1570/:1616` |
| 边界机理 | `:1491-1492` 注释：index「stays parsed in Crystal (legacy_index.cr), only the gemspec crosses here because `Marshal.load` is Ruby-only」 |

## 2. 方法

- 脚本：`script/k40_installed_specs_decomposition.rb`（本任务新增）。N=5 取中位；冷构造用独立子进程 `ruby -e "Gem::Specification.to_a"` 并减去同法测得的 `ruby -e "nil"` 启动基线（逐样本相减后取中位）。
- 已装 gem 集合用真实环境：`C:\Ruby40-x64`（Ruby 4.0.6），`Gem::Specification.to_a` 共 **950** 个 spec；`Gem.default_specifications_dir` = `C:/Ruby40-x64/lib/ruby/gems/4.0.0/specifications/default`。
- extra_dir fixture：合成 5 个 gemspec（`Gem::Specification#to_ruby` 生成，Ruby-format，对齐 `:1616` stub 口径），置于 `%TEMP%\celerite-k40-extra`。
- Marshal payload = `Gem::Specification.to_a.map { |s| [s, nil] }` 的 `Marshal.dump`，**958326 B**。

## 3. 数据表（N=5，中位，ms；脚本输出原文）

环境：ruby 4.0.6 (2026-07-14 revision 03b6d3f889) +PRISM [x64-mingw-ucrt]、Bundler 4.0.24、spec 数 950、payload 958326 B、单宿主 Windows。

| 段 | 内容 | 中位 (ms) | 样本 (ms) |
| --- | --- | ---: | --- |
| 基线 | `ruby -e "nil"` 进程启动 | 251.78 | 711.77, 480.7, 251.78, 245.14, 227.9 |
| S1 | 冷 `Gem::Specification.to_a`（减启动基线） | 866.11 | 527.39, 657.31, 866.11, 1004.39, 1267.04 |
| S1b | 温 `Gem::Specification.to_a`（记忆化后） | 0.09 | 0.15, 0.1, 0.09, 0.09, 0.09 |
| S2 | 数组构造 `map { [spec, nil] }` ×950 | 0.18 | 0.17, 0.18, 0.25, 0.18, 0.21 |
| S3 | `Marshal.dump` payload（958326 B） | 67.25 | 71.22, 68.34, 61.52, 67.25, 61.48 |
| S4 | `Marshal.load` 往返（客户端侧解压重建） | 391.16 | 930.44, 457.93, 391.05, 377.82, 391.16 |
| S5 | extra_dir `Dir[*.gemspec].sort` + `load` ×5 | 0.98 | 3.13, 1.07, 0.98, 0.98, 0.98 |
| S6 | 冷口径合计 S1+S2+S3+S4+S5（派生） | 1325.69 | — |

**交叉验证（关键）**：温口径边际合计 S1b+S2+S3+S4+S5 = 0.09+0.18+67.25+391.16+0.98 = **459.66 ms**，与 M3 实测 installed_specs **476.8 ms** 相差 3.6%。即 M3 的 476.8 ms 对应**温路径**（bridge 长驻进程在此前 RPC 已构造过 spec 集合，`Gem::Specification.to_a` 记忆化后仅 0.09 ms），RPC 临界路径上的大头是 Marshal 序列化往返：**S3+S4 = 458.41 ms，占温口径边际 99.7%、占 M3 基准 96.1%**。S1 冷构造 866.11 ms 是进程级一次性成本，不在该 op 的边际路径内。

## 4. 结论：K4 收益**有条件成立**

判据（任务书）：大头若是 Ruby 侧 spec 解析且嵌入后仍须调 Ruby 解析 → 不成立；若序列化回传/批量构造可被 Crystal 原生接管（或嵌入后省掉序列化往返）→ 成立/有条件。

1. **大头是序列化往返，不是 spec 解析**：458.41 ms（96.1%）为 `Marshal.dump`+`Marshal.load`。spec 对象构造在温路径仅 0.09 ms（记忆化）；extra_dir Ruby-format 求值 0.98 ms。两者皆非瓶颈。
2. **嵌入后构造仍须调 Ruby，但不阻塞收益**：`Gem::Specification` 是 Ruby 代码，嵌入 Crystal 后构造仍走 Ruby；然而它是一次性进程级成本（冷 866.11 ms，长驻进程摊薄），不在每 op 边际路径上。
3. **成立条件**：嵌入 Crystal 后必须**消除或原生接管序列化往返**——server.rb:1491-1492 表明 Crystal 侧 `legacy_index.cr` 已原生解析 index，gemspec 之所以跨边界只因 `Marshal.load` 是 Ruby-only；若 K4 原生实现能直接以 legacy_index 解析构造 spec 集（或省掉 dump/load 往返），可取回 ≈458 ms（≈96%）。
4. **不成立分支（明写）**：若嵌入后仍保留 Ruby 侧 `Marshal.dump/load` 往返，则 installed_specs 边际收益 ≈ 0，K4 对该热点不成立。
5. **反向风险（披露）**：若 bridge 为短命进程（每 op 重建），S1 冷构造 866.11 ms 反客为主成为大头，此时「嵌入仍须 Ruby 解析」判据触发、收益不成立。M3 的 476.8 ms 与温口径吻合，支持温路径假设；但 M3 逐 op 计时是否含客户端 load、trace 在客户端还是服务端发射，本轮未验证（§6）。

## 5. 复现

```
ruby script/k40_installed_specs_decomposition.rb   # 仓库根执行；N=5，约 1-2 分钟
```

输出段：环境记录、7 段计量（含启动基线与 S1b 温路径）、S6 派生合计、M3 基准对照与占比。

## 6. 披露与未验证

- 方差：S1 样本 527–1267 ms、启动基线 228–712 ms、S4 首样本 930 ms；中位已取，但冷构造段方差大，S1 绝对值只作量级参考。
- extra_dir fixture 为合成 5 文件；M3 实测时真实 extra_dir 为 compat install root 的 specifications 目录（文件数本轮未验证），S5 仅证量级（≈1 ms 级），不影响「非大头」结论。
- S4 计入客户端侧 `Marshal.load`；M3 的 476.8 ms 计时边界（服务端 op elapsed 还是客户端往返）未验证——交叉验证 3.6% 差支持「含 load 的往返口径」。
- 单宿主（Windows x64-mingw-ucrt、Ruby 4.0.6、Bundler 4.0.24）；未测跨平台、YJIT、双 ABI。
- `crystal tool format --check src spec`：本任务不涉 src/spec，未跑（文档与 script/ 为 Ruby/doc 改动）。
- 分支协调：T-0（gongbu-shangshu）建 milestone/m10；计量在 main HEAD `ef72bf1` 完成，提交前核实分支（见 task-3 回报）。
