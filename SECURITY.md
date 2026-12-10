# Security Policy

## Supported versions

Celerite is pre-1.0; only the latest release on `main` receives security fixes.

| Version | Supported |
| --- | --- |
| 0.1.x | ✅ |
| < 0.1 | ❌ |

## Reporting a vulnerability

**Do not open a public issue for a security problem.**

Use GitHub's private reporting: repository → **Security** → **Report a vulnerability**
(private security advisory). If that is unavailable, contact the maintainer
[@ShiningRay](https://github.com/ShiningRay) through a private channel.

Please include:

- affected version / commit,
- a minimal reproduction (Gemfile, Gemfile.lock, command line, platform),
- expected vs. actual behavior (including exit code and output),
- any known impact (lockfile corruption, arbitrary code execution, path escape,
  credential exposure).

You can expect an acknowledgement within 7 days and a status update within 30 days.
Please give us reasonable time to ship a fix before publishing details.

## Scope notes

- Celerite executes no gem code while resolving or installing dependencies beyond
  what the reference Bundler workflow executes; the Ruby bridge server is part of
  the compatibility boundary and is in scope.
- The `install.sh` asset verifies release binaries against `checksums.sha256`;
  a bypass of that verification is in scope.
- Platform-gem packaging (`lib/` shared objects) is in scope.
