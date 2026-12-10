# Changelog

本文件记录本项目的显著变更，格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/)。

## [Unreleased]

## [0.1.0] - 2026-11-07

### Added

- 首个公开发布：Celerite 0.1.0，用 Crystal 实现的 Bundler 兼容 `bundle` CLI 与依赖解析。
- 平台二进制 `celerite-<version>-<os>-<arch>`，附 `checksums.sha256`；`install.sh` 在安装前校验 SHA-256。
- RubyGems 发布（`gem install celerite`）。
- 显式 opt-in 的 `bundle` shim：不替换 PATH 上已有的任何东西。
