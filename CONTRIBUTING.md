# Contributing to Celerite

Thanks for your interest in Celerite! This document describes how to build, test,
and submit changes. 中文要点见每节末尾的「中文要点」。

## Code of Conduct

By participating you agree to follow our [Code of Conduct](CODE_OF_CONDUCT.md).
*中文要点：参与本项目即表示遵守行为准则。*

## Ways to contribute

- Report bugs and request features through the issue templates.
- Improve documentation, examples, or platform support.
- Send pull requests for open issues — comment first for anything larger than a small fix.

*中文要点：通过 Issue 模板报 bug / 提特性；大改动请先开 Issue 讨论再动手。*

## Development setup

Requirements:

- Crystal **>= 1.21.1** (see `shard.yml`).
- Shards (bundled with Crystal).
- Ruby **>= 3.2** plus Bundler for the compatibility boundary (differential tests and
  the bridge server); the reference oracle is Bundler **4.0.24**, with a secondary
  **2.7.2** differential surface.
- **Windows**: set `HOME`, `TMP`, `TEMP` and `TMPDIR` to a writable directory under the
  repository (for example `.tmp-scratch/spectmp`) before running specs.

```sh
git clone https://github.com/ShiningRay/celerite.git
cd celerite
shards install
shards build
crystal spec
```

*中文要点：需要 Crystal ≥1.21.1、Shards；兼容边界另需 Ruby ≥3.2 与 Bundler（基准 4.0.24，差分面含 2.7.2）；Windows 上先把 HOME/TMP/TEMP/TMPDIR 指到仓库内可写目录。*

## Quality gates

Every change must keep the local gates green — they mirror CI:

```sh
shards build
crystal spec
crystal tool format --check src spec
```

Compatibility changes additionally need differential evidence against the reference
Bundler:

```sh
script/differential
```

*中文要点：提交前本地跑 build、spec、format --check 三道门禁（与 CI 一致）；兼容性改动另跑差分对比。*

## Compatibility rules

The Crystal core implements Bundler-compatible behavior; Ruby only carries the
explicitly bounded compatibility boundary (the bridge server used for plugin and
exec contexts). Any compatibility change must:

- pin the reference behavior it mirrors (Bundler version and oracle source file),
- add a differential case for the specified Bundler version, and
- assert on output, lockfile bytes, and exit code.

Template tests, empty implementations, or untested compatibility claims must not be
marked as done.

*中文要点：兼容性改动必须钉住所对照的 Bundler 版本与 oracle 出处，补差分用例，并断言输出、锁文件与退出码；不得把模板测试、空实现或未验证的兼容声明标成完成。*

## Coding conventions

- Crystal lives in `src/`; follow the existing module layout and mirror the
  reference structure (`Bundler::…`) it ports.
- `crystal tool format` owns formatting; do not hand-format.
- Platform-specific code must be guarded and compile on Windows, Linux and macOS.
- Keep credentials, tokens and private keys out of the tree.

*中文要点：Crystal 代码在 src/，沿用现有模块布局并对照其移植的 Bundler 结构；格式化交给 crystal tool format；平台相关代码加守卫且三平台可编译；不得提交凭据。*

## Submitting changes

1. Fork and branch from `main`.
2. Write the change with tests; run the quality gates.
3. Use a Conventional Commit message with a scope, e.g. `feat(m8): …`,
   `fix(install): …`, `docs: …`, `ci(m9): …`.
4. Open the pull request with the template filled in, linking the issue it fixes.

*中文要点：从 main 拉分支，带测试提交，跑完门禁，用带 scope 的 Conventional Commit，PR 用模板并关联 Issue。*
