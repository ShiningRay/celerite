# M8 / L168 — why the Bundler 2.7.2 profile fast path cannot hit S5d (task-732)

Date: 2026-12-10 (Asia/Shanghai). Host: Windows, Ruby 4.0.6 +PRISM
x64-mingw-ucrt, Bundler 2.7.2 reference lib at
`C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-2.7.2/lib`, Crystal 1.22.1.
Repo HEAD: `4962060` (`docs(m10): record the post-M1-M5 disposition ...`, task-730).

This document records the root cause of the remaining 2.7.2-profile fast-path
miss on the no-change install and the disposition: **not fixable in the product
without weakening the app-cache integrity guarantee**. No assertion was removed
or re-declared.

## Question

`docs/roadmap.md:184` records a known gap: under the 2.7.2 profile,
`S5d.zero_rpc` / `S5d.zero_ruby_processes` still measure `procs=1 rpc=9`, while
the 4.0.24 profile measures `procs=0 rpc=0` (未验证 here). Which input makes
the fast path miss, and can it be supplied under 2.7.2?

## Reproduction

Command (full 18-scenario harness, 2.7.2 profile, one run):

```
ruby script/bench_m9.rb --runs 1 --bundler-ref 2.7.2
```

`CELERITE_FAST_PATH_DEBUG=1` was exported for the whole harness so the child
installs inherit it. `run_s5d` (`script/bench_m9.rb:2518-2535`) does not attach
`fast_path` to its sample (unlike S5f/S6d), so the trace below is read from the
per-run stderr logs, not from the report's `fast_path` field.

Harness result: exit 0, `160 passed / 6 known_gap / 0 failed / 0
unexpected_pass; unmeasured: 0; overall: PASS`.
Report: `.tmp-scratch/bench-m9/bench_m9_20261210T015929Z.json` (gitignored).

Seed install (`S5d_seed_1.err`):

```
fast-path: install miss (record)
fast-path: install record (digest=442afc246d56 nonce=484ebf25)
bridge: procs=1 rpc=15 req_bytes=8864 resp_bytes=293626
```

Measured no-change install (`s5d-01.err`):

```
fast-path: install miss (app-cache:checksum:hello-1.0.0)
fast-path: install record (digest=442afc246d56 nonce=d5b70cc6)
bridge: procs=1 rpc=9 req_bytes=2462 resp_bytes=291929
```

The `install record` line is the Ruby path's post-miss mint (same digest as the
seed, new nonce), not a mint failure before the miss. The measured stdout is
the ordinary no-op install plus the cache refresh:

```
Updating files in vendor/cache
  * hello-1.0.0.gem
  * hello_dep-1.0.0.gem
Bundle complete! 1 Gemfile dependency, 3 gems now installed.
Bundled gems are installed into `./vendor/bundle`
```

The lock in the measured directory (`.tmp-scratch/bench-m9/scratch/s5d-01/Gemfile.lock`)
is 15 lines: `PLATFORMS x64-mingw-ucrt`, `BUNDLED WITH 2.7.2`, and **no
`CHECKSUMS` section**. `vendor/cache/hello-1.0.0.gem` and
`vendor/cache/hello_dep-1.0.0.gem` exist (4096 bytes each).

Note on the `digest=` values: the fast-path record identity is derived from the
project root (`src/celerite/fast_path_store.cr:243-245`,
`project_digest = SHA256(File.expand_path(project_root))`), so digests differ
between export directories (S5d, S6d, S5a and S5l each ran in their own scratch
tree). Different digest values across this document are path-dependent, not a
contradiction.

## Root cause

The miss is the app-cache checksum gate, reached only after every shared trust
gate has passed:

1. `LockFastPath.trusted_attempt` passed. The measured stderr has no
   `fast-path: lock ... miss` line, the seed had already minted record
   `442afc246d56`, and the same profile hits the lock path in S5l/S5lf
   (`fast-path: lock hit (digest=396e6304bc11)`, `procs=0 rpc=0`).
2. `InstallFastPath.attempt` (`src/celerite/install_fast_path.cr:224-228`)
   calls `app_cache_incomplete_reason` whenever `vendor/cache` exists.
   `build_hello_app` always creates it (`script/bench_m9.rb:1591,1619-1620`)
   and S5d never drops it (unlike S5p/S5s/S6d/S5a).
3. `app_cache_incomplete_reason` (`src/celerite/install_fast_path.cr:571-605`)
   requires a lockfile checksum entry for every GEM spec:
   `return "app-cache:checksum:#{spec.full_name}" if entry.nil?`
   (`:588`). A 2.7 lock has no `CHECKSUMS` section, so the entry list is empty
   and the first spec (`hello-1.0.0`) stops the gate.
4. The lock trust path does not miss on the same absent data because
   `Definition#checksums_need_refresh?` (`src/celerite/definition.cr:633-665`)
   returns `nil` when there is no `CHECKSUMS` section (`:637-638`). The two
   gates consume the same 2.7 lock differently: the lock gate says "nothing to
   refresh", the app-cache gate says "cannot verify the archive".

Discriminator: with `vendor/cache` dropped, the same profile and the same
record machinery hit the install fast path:

- S6d: `fast-path: install hit (digest=73c6c8891162)`, `procs=0 rpc=0`.
- S5a: `fast-path: install hit (digest=dbd36521d028)`, `procs=0 rpc=0`.

### Candidate inputs, each judged

| Candidate | Verdict | Evidence |
| --- | --- | --- |
| Environment signature contains the Bundler version or a 2.7-only env | not the blocker | lock hit in S5l/S5lf, install hit in S6d/S5a under the same profile |
| Record ABI/version mismatch | not the blocker | seed minted `442afc246d56`; the measured run reuses that digest; S6d hits |
| Lock fingerprint computation difference | not the blocker | `fast-path: lock hit` under 2.7.2 |
| `CELERITE_FAST_PATH` default logic | not the blocker | debug lines are emitted, so the path is enabled and evaluated |
| Bridge protocol difference | not the blocker | the miss happens before the bridge; the `bridge:` counters belong to the fallback Ruby run |
| App-cache checksum gate | **the blocker** | `fast-path: install miss (app-cache:checksum:hello-1.0.0)` |

## Why this is not fixable as a product defect

The gate's stated invariant (`src/celerite/install_fast_path.cr:562-570`) is
that every GEM spec's `.gem` is present and its SHA-256 matches the lockfile
`CHECKSUMS`, so "a tampered or missing package can never be masked by a hit";
on the 4.0.24 path the installer still raises exit 37 for a tampered archive
(未验证: not re-measured in this evidence run). A 2.7 lock contains no such
digests, and no other authoritative digest of the `.gem` archive is available:
installed gemspecs do not record the archive digest, and Bundler 2.7.2 does not
write a `CHECKSUMS` section under its default settings (its lockfile generator
only adds one when `definition.locked_checksums` is set; the
`lockfile_checksums` feature flag is off by default in 2.x, and a lock that
already has `CHECKSUMS` is still parsed).

Relaxing the gate when the section is absent would let a hit mask a tampered
cache - a silent downgrade of the guarantee, which the task boundary forbids.
The same missing data is already recorded on the checksum axis:
`S7.checksum_rejected` is a known gap with the reason "2.7 lock has no
CHECKSUMS: the tampered archive cannot be rejected" (measured exit 0). The
fail-closed branch is therefore the only behavior that does not silently widen
the guarantee. Dropping `vendor/cache` before the measured run makes S6d/S5a
hit, but that changes the scenario pre-state, not the product.

A future change could record a `vendor/cache` digest at seed time and compare
it on the next run, but that is a trust-on-first-use design change (and a record
format change), not a repair of a defect; it is out of scope here.

## Impact

- Only the 2.7.2 profile, only when `vendor/cache` exists: S5d (2 assertions)
  and the `S5f.fast_path_hit` assertion (plus its two derived zero counters).
- S5 under 2.7.2 also misses for the same reason (its assertions do not require
  zero processes), and S7.checksum_rejected is the checksum-axis twin.
- S5l/S5lf (lock), S5a and S6d (vendor/cache dropped) are unaffected.
- The 4.0.24 default profile still measures `procs=0 rpc=0` (未验证: not
  re-measured in this evidence run); install output and the installed tree are
  unchanged in every case - only the fallback Ruby
  process/RPC counter differs.

## Verification

- `ruby script/bench_m9.rb --runs 1 --bundler-ref 2.7.2`: 160 passed / 6
  known_gap / 0 failed / 0 unexpected_pass (report above).
- `crystal spec spec/m9_bench_harness_spec.cr`: 31 examples, 0 failures (with
  `TMPDIR`/`TMP`/`TEMP` pointed at a workspace-local directory; the ambient
  `%TEMP%` is not writable from spec-spawned Ruby in this sandbox, which fails
  three unrelated examples with `Errno::EACCES`).
- `crystal tool format --check src spec`: exit 0.
- `script/compat-claims-index --check`: `320 claims, index up to date`.
- `git diff --check`: empty.
