# M9 / L181 benchmark evidence — measured, not a completion claim

Date: 2026-12-06 (Asia/Shanghai). Host: Windows, Ruby 4.0.6 +PRISM
x64-mingw-ucrt, Bundler 4.0.24, Crystal 1.22.1, gcc 16.2.0 (msys2 UCRT64).

This document records one end-to-end run of `script/bench_m9.rb` on the host
above. It does **not** claim that L181 is complete. The run exposed two product
gaps (checksum enforcement and no-change install behavior) and several
measurement limits; those are reported below rather than hidden behind a
single speed number.

## Command and artifact

```
ruby script/bench_m9.rb --runs 5
```

Report: `.tmp-scratch/bench-m9/bench_m9_20261206T004356Z.json`
(gitignored; the JSON is the machine-readable copy of the table below).
Result: exit 1 — 27 assertions passed, 5 failed, 0 scenarios unmeasured.
The non-zero exit is the harness behaving as specified: a failed assertion is
a failed gate, not a reason to drop the scenario.

Every scenario ran N=5 times; the table reports the median of those five
samples. S1–S3 and S6–S8 each measured a separately seeded install tree so
that run-to-run state did not leak between scenarios.

## Scenario matrix

| ID | Scenario | N | median wall (s) | ratio vs S1 | assertions | verdict |
| --- | --- | --- | ---: | ---: | --- | --- |
| S1 | `bundle exec ruby app.rb` (reference) | 5 | 0.7255868 | 1.0000000 | 3/3 | PASS |
| S2 | `ruby -r<adapter>/setup.rb app.rb` | 5 | 0.1776210 | 0.2447963 | 4/4 | PASS |
| S3 | `celerite exec ruby app.rb` (default path) | 5 | 0.7623738 | 1.0506997 | 4/4 | PASS |
| S4 | cold install (empty bundle path) | 5 | 1.0668885 | — | 3/3 | PASS |
| S5 | no-change install | 5 | 1.0019524 | — | 2/5 | **FAIL** |
| S6 | native extension build + install + manifest load | 5 | 3.7299457 | — | 4/4 | PASS |
| S7 | failure recovery (checksum / corrupt archive) | 5 | 1.0847255 | — | 4/5 | **FAIL** |
| S8 | disk writes (install root + write bytes) | 5 | 1.0291913 | — | 3/4 | **FAIL** |

Ratios are median(Sx) / median(S1). They are host-specific wall-clock ratios,
not a statistical claim; see “Limits” below. The S2 ratio means the manifest
adapter path completed in about 24.5% of the reference `bundle exec` wall time
on this host, with identical stdout.

## Assertions and failures

### S1 — reference path

3/3 PASS. `ruby -S bundle exec ruby app.rb` exited 0, printed the same
`app:ok`/`hello-from-gem` output used as the byte baseline, and loaded
`bundler/setup`.

### S2 — direct manifest adapter

4/4 PASS. `ruby -r<repo>/assets/runtime/setup.rb app.rb`, with
`CELERITE_RUNTIME_ROOT`, `CELERITE_RUNTIME_MANIFEST` and
`CELERITE_RUNTIME_LOCK_DIGEST` set, produced byte-identical stdout and exit 0.
The adapter did **not** load `bundler/setup` and `Bundler` was undefined.
Median 0.1776210 s vs 0.7255868 s for S1.

### S3 — celerite default exec

4/4 PASS. `bin/celerite.exe exec ruby app.rb` produced byte-identical stdout
and exit 0, and (as expected for the default path) did load `bundler/setup`.
Median 0.7623738 s, ratio 1.0506997 vs S1. The maximum sample was 1.398 s, so
the 5-sample spread is visible; the median is reported.

### S4 — cold install

3/3 PASS. Empty bundle path; `bin/celerite.exe install --local` exited 0,
installed the fixture gem, and wrote a valid
`vendor/bundle/ruby/4.0.0/.celerite-runtime-manifest.json`. Median 1.0668885 s.

### S5 — no-change install (FAIL)

2/5 PASS. The no-change install exited 0, but on all five samples:

- `CELERITE_BRIDGE_STATS=1` reported `procs=1 rpc=9` (one Ruby process and
  nine bridge RPCs; not 0 / 0 as the L168 expectation requires);
- the Win32 collector observed `ruby_process_count=1`;
- the install root was rewritten: only
  `ruby/4.0.0/.celerite-runtime-manifest.json` changed, and its content and
  mtime differed.

The manifest diff is confined to the top-level `"generated_at"` field
(`2026-12-06T00:43:47Z` → `2026-12-06T00:45:45Z`); the gem set and lock digest
were unchanged. Median 1.0019524 s vs 1.0668885 s cold (about 6.1% lower), so
this is not evidence of the intended zero-work no-change path. This is a
product behavior/defect in `src/celerite/**`; it is recorded here and was not
fixed (out of task-480 scope).

### S6 — native extension

4/4 PASS. A real `native-two` 1.0.0 gem was built with `ruby -S gem build`
from `ext/native_two/extconf.rb` and `native_two.c`; the compiler ran with
`TMP`/`TEMP`/`TMPDIR` inside the workspace and the msys2
`C:\msys64\usr\bin;C:\msys64\ucrt64\bin` on `PATH`. `celerite install --local`
produced
`vendor/bundle/ruby/4.0.0/extensions/x64-mingw-ucrt/4.0.0/native-two-1.0.0/native_two/native_two.so`.
Loading through the manifest adapter printed `native=NativeTwo` and
`spec=native-two-1.0.0`, matching the `bundle exec` reference. Median
3.7299457 s includes the real compile and install.

### S7 — failure recovery (FAIL)

4/5 PASS. Two probes:

- **Checksum tamper (FAIL):** a validly rebuilt `hello-1.0.0.gem` with
  different `lib/hello.rb` content (`"TAMPERED"`, different SHA256) was left
  in `vendor/cache` while `Gemfile.lock` still carried the original
  `CHECKSUMS` entry. `celerite install --local` accepted it with exit 0 in
  5/5 runs and installed the tampered content. The assertion
  `S7.checksum_rejected` therefore failed: celerite does not enforce the
  lockfile checksum for the local vendor-cache gem. This is a product defect,
  not fixed here.
- **Corrupt archive (PASS):** a content-truncated copy of the gem made
  `celerite install --local` exit non-zero in 5/5 runs, left no installed gem
  directory, and a retry with the original archive exited 0 and restored the
  original content. The corrupt-archive rejection, residue check and retry
  checks passed.

Median 1.0847255 s covers the seed/checksum probe, not only the failing
install.

### S8 — disk writes (FAIL)

3/4 PASS. The collector recorded Win32 `WriteTransferCount` for the sampled
process tree (a lower bound; 50 ms sampling):

- cold install median write bytes: 300504;
- no-change install median write bytes: 297697;
- difference: only 2807 bytes (about 0.9%) fewer for the “no-change” run.

The cold install wrote five files to the install root; the no-change
install-root diff contained only the manifest, whose content+mtime changed as
in S5. `S8.io_measured` and
`S8.nochange_write_lower_bound` passed; `S8.nochange_no_rewrite` failed. The
write counter covers the whole sampled tree (including Ruby itself), not only
the install root, so the absolute numbers are a ceiling on what can be
attributed to installation and the comparison is the meaningful part.

## Collector scope and limits

- Windows collector: `Win32_Process`-based process-tree accumulation using
  `GetProcessTimes` (`UserModeTime`/`KernelModeTime`),
  `GetProcessIoCounters` (`ReadTransferCount`/`WriteTransferCount`) and
  `GetProcessMemoryInfo` (`PeakWorkingSetSize`), sampled every 50 ms. Metrics
  are the maximum observed per PID summed over the tree, so short-lived
  processes and I/O between samples are missed: **all resource values are
  lower bounds**, while wall time is measured directly. `ruby_process_count`
  is counted from executable names.
- Non-Windows hosts: the Linux collector delegates to
  `script/bench_m8_collector.rb` (`BenchM8::LinuxCollector`, `/proc` based).
  A host with no supported collector yields `null` for every resource metric
  and a scenario status of `unmeasured`; the harness never substitutes 0.
- The Windows path was exercised in this run; the Linux path was not (no Linux
  host available here) — see “Unverified”.
- S1–S3 compare stdout as bytes. S1’s baseline is the raw captured stdout, so
  the Windows CRLF is preserved; S6 normalizes CRLF only in the `bundle exec`
  reference because that reference is captured through `Open3` rather than a
  file.
- S2/S1 ratios include process startup and interpreter boot; they say nothing
  about install throughput. S4–S8 are install/IO scenarios and are reported
  separately rather than folded into one “celerite is faster” number.

## Findings and caveats

1. **Checksum enforcement gap (S7, product).** A tampered but structurally
   valid vendor-cache gem is installed with exit 0 despite a mismatching
   `Gemfile.lock` `CHECKSUMS` entry. The harness exposes this; fixing it is
   outside task-480’s allowed write scope.
2. **No-change install is not zero-work (S5/S8, product).** Every no-change
   sample still starts one Ruby process, performs nine RPCs and rewrites the
   runtime manifest solely to update `generated_at`. The L168 zero-process /
   zero-RPC criterion is therefore **not met** in this measurement.
3. **Cold install still rewrites the manifest.** The manifest timestamp is
   regenerated on each install, so S8’s “no rewrite” check cannot pass until
   the product makes the manifest write conditional or omits volatile fields.
4. **Native build cost dominates S6.** The 3.73 s median is mostly the real
   compiler/build path, as intended; it is not comparable to the pure-Ruby
   install scenarios.
5. **Timing variance.** N=5 medians on one Windows host; S3 had a 1.398 s
   outlier. No confidence intervals are claimed.
6. **No CI wiring.** The harness is a local gate/evidence tool; it is not
   added to `.github/**` (forbidden scope) and no CI threshold is claimed.

## Not verified

- The Linux `/proc` collector path and any Linux run of this matrix.
- Reproducibility on a clean machine/other Windows host, and behavior under
  a different Ruby patch level or Bundler version.
- macOS or any non-Windows/non-Linux collector.
- Whether the checksum and manifest-timestamp defects are fixed in any later
  source revision; this evidence is anchored at HEAD `02d842c`.
- Any performance claim beyond the N=5 medians in the table; lockfile parsing
  microbenchmarks were deliberately not used as a substitute for these
  end-to-end scenarios.

## L181 status

Not claimed complete. This run supplies measured coverage for the required
scenario classes (`bundle exec`, direct adapter load, cold/hot install, native
extension, failure recovery, disk writes), but S5, S7 and S8 fail their
assertions and the product gaps above remain open.

## task-487 复跑（HEAD 146d404）

Re-ran the same harness at `146d404` (task-487) to find out which of the
task-480 failures the two later product fixes actually closed. The sections
above are the task-480 record at `02d842c` and are left untouched; this section
is a new time point, not a replacement.

Two product changes landed between the two runs:

- `306b833` (task-483) verifies lockfile checksums for local vendor-cache
  installs — the S7 gap;
- `146d404` (task-487) makes a no-change install skip the runtime-manifest
  rewrite — the S5/S8 gap.

### Command and cost

```
$env:PATH = "C:\msys64\ucrt64\bin;C:\msys64\usr\bin;" + $env:PATH
ruby script/bench_m9.rb --runs 3 --artifact-dir .tmp-t492-artifacts
```

| item | value |
| --- | --- |
| runs per scenario | 3 |
| total harness wall time | 95.3 s |
| exit code | 1 (3 failed assertions) |
| report | `.tmp-t492-artifacts/bench_m9_20261206T051556Z.json` |
| report `host.git_head` | `146d404efedcbed2a0befccfb11f3c77a060b240` |
| report `host` | `x64-mingw-ucrt`, Ruby 4.0.6, sample interval 50 ms |
| totals | 29 pass / 3 fail / 0 unmeasured |

`--runs 3` stayed well inside the 8-minute budget, so the run was not reduced to
`--runs 1`. The harness has no single-scenario filter (`--help` lists only
`--runs`, `--sample-ms`, `--artifact-dir`, `--list-scenarios`, `--evaluate`,
`--selftest-collector`), so all eight scenarios ran. The artifact directory is
not committed.

### Scenario matrix at 146d404

| ID | Scenario | N | median wall (s) | ratio vs S1 | assertions | verdict |
| --- | --- | ---: | ---: | ---: | --- | --- |
| S1 | `bundle exec ruby app.rb` (reference) | 3 | 0.9937791 | 1.0000000 | 3/3 | PASS |
| S2 | `ruby -r<adapter>/setup.rb app.rb` | 3 | 0.2546745 | 0.2563 | 3/4 | **FAIL** |
| S3 | `celerite exec ruby app.rb` (default path) | 3 | 1.0525183 | 1.0591 | 4/4 | PASS |
| S4 | cold install (empty bundle path) | 3 | 1.6336395 | — | 3/3 | PASS |
| S5 | no-change install | 3 | 1.3117992 | — | 3/5 | **FAIL** |
| S6 | native extension build + install + manifest load | 3 | 4.4348812 | — | 4/4 | PASS |
| S7 | failure recovery (checksum / corrupt archive) | 3 | 1.3491586 | — | 5/5 | PASS |
| S8 | disk writes (install root + write bytes) | 3 | 2.1003632 | — | 4/4 | PASS |

Every median above is higher than the corresponding task-480 median (S1
0.7256 → 0.9938, S4 1.0669 → 1.6336). The two runs have different N (5 vs 3) and
were taken on a host doing other work, so the two tables are not a like-for-like
wall-time comparison; only the assertion verdicts are being compared below.

### The three assertion lines called out by the task

`script/bench_m9.rb:1049` — `S5.install_root_unchanged`:

```
assertion("S5.install_root_unchanged", "install root content and mtimes are unchanged",
          digests.all?, samples.map { |sample| sample["changed_paths"] }.inspect),
```

Measured: PASS. Three samples, `changed_paths` = `[[], [], []]`, i.e. no path
under `vendor/bundle` changed content or mtime across the no-change install.

`script/bench_m9.rb:1129` — `S7.checksum_rejected`:

```
assertion("S7.checksum_rejected", "a checksum-tampered vendor/cache gem is rejected non-zero",
          checksum_exits.all? { |code| code && code != 0 }, checksum_exits.inspect),
```

Measured: PASS. `checksum_exits` = `[37, 37, 37]` — the tampered gem is now
rejected with exit 37 on 3/3 runs, where task-480 measured `exit 0` on 5/5.

`script/bench_m9.rb:1167` — `S8.nochange_no_rewrite`:

```
assertion("S8.nochange_no_rewrite", "no-change install leaves install-root content and mtimes unchanged",
          samples.all? { |sample| sample["unchanged"] }, samples.map { |sample| sample["changed_paths"] }.inspect),
```

Measured: PASS. `changed_paths` = `[[], [], []]`.

For completeness, the two assertions that still fail:

- `script/bench_m9.rb:1046` `S5.zero_rpc` — `[{"procs"=>1,"rpc"=>9},
  {"procs"=>1,"rpc"=>9}, {"procs"=>1,"rpc"=>9}]`, identical to task-480;
- `script/bench_m9.rb:1047` `S5.zero_ruby_processes` — `[1, 1, 1]`, identical to
  task-480.

### Difference against the task-480 table, assertion by assertion

| assertion | task-480 @ `02d842c` | this run @ `146d404` | cause |
| --- | --- | --- | --- |
| `S5.install_root_unchanged` | FAIL | **PASS** | fixed by `146d404` (task-487) |
| `S5.zero_rpc` | FAIL (`rpc=9`) | FAIL (`rpc=9`) | not fixed |
| `S5.zero_ruby_processes` | FAIL (`1`) | FAIL (`1`) | not fixed |
| `S5.exit_zero`, `S5.no_install_output` | PASS | PASS | — |
| `S7.checksum_rejected` | FAIL (exit 0) | **PASS** (exit 37) | fixed by `306b833` (task-483) |
| `S7.corrupt_rejected`, `S7.failure_cleanup`, `S7.retry_succeeds`, `S7.retry_content` | PASS | PASS | — |
| `S8.nochange_no_rewrite` | FAIL | **PASS** | fixed by `146d404` (task-487) |
| `S8.cold_install_wrote_root`, `S8.nochange_write_lower_bound`, `S8.io_measured` | PASS | PASS | — |
| `S2.adapter_no_bundler` | PASS | **FAIL** | assertion went stale at `e96551f` (task-485), see below |
| S1, S3, S4, S6 (all assertions) | PASS | PASS | — |

Per-scenario verdict changes: S7 4/5 → 5/5, S8 3/4 → 4/4, S5 2/5 → 3/5, S2
4/4 → 3/4. Totals 27/5 → 29/3.

Where this table contradicts the task-480 record, the old number is not being
overwritten: task-480's `S7` and `S8`/`S5.root` rows are what the harness
measured against the `02d842c` source tree, before the checksum fix (`306b833`)
and the manifest no-op change (`146d404`). Both are correct for their own time
point and those assertions are now green at `146d404`.

### Why S2 regressed (assertion staleness, not a product defect)

`S2.adapter_no_bundler` (declared at `script/bench_m9.rb:61`, asserted at
`script/bench_m9.rb:983`) requires the adapter probe to print both
`loaded=false` **and** `bundler=0`:

```
assertion("S2.adapter_no_bundler", "adapter path does not load bundler/setup",
          probes.all? { |probe| probe[:stdout].include?("loaded=false") && probe[:stdout].include?("bundler=0") },
          probes.map { |probe| probe[:stdout].strip }.inspect),
```

Measured: `["loaded=false\nbundler=1", "loaded=false\nbundler=1",
"loaded=false\nbundler=1"]`.

- `loaded=false` still holds — `bundler/setup` is not in `$LOADED_FEATURES`.
- `bundler=1` is now expected behaviour: `e96551f` (task-485, 2026-12-06
  10:57:45 +0800) added an in-file `module Bundler` shim at
  `assets/runtime/setup.rb:339-394` so gems calling `Bundler.setup` /
  `Bundler.require` keep working on the manifest path. `defined?(Bundler)` is
  therefore truthy by design.

The probe is `probe.rb:2`, `puts "bundler=#{defined?(Bundler) ? 1 : 0}"`, so the
assertion's `bundler=0` half can no longer be satisfied while the shim exists.
task-480's statement "The adapter did **not** load `bundler/setup` and `Bundler`
was undefined" was true against the `02d842c` source tree (the harness commit
`0e97a8b` adds only `script/bench_m9.rb`, its parent is `02d842c`) and is
superseded by `e96551f`. Nothing in `src/**` regressed on the adapter path: `S2.exit_zero` and
`S2.stdout_byte_parity` still pass (24 B both sides), and `Bundler.definition`
still raises `NotImplementedError` on purpose. Fixing this requires relaxing
`S2.adapter_no_bundler` to `loaded=false` only; the harness was outside
task-492's write scope, so it was left as measured and is reported here.

### Still failing, and L181 status

The two remaining failures are both the L168 zero-work criterion for a no-change
install: every one of the three samples still starts one Ruby process and
performs nine bridge RPCs (`CELERITE_BRIDGE_STATS=1` → `procs=1 rpc=9`) even
though the install root is now byte- and mtime-identical. S5's median wall
(1.3118 s) is still close to the cold-install median (1.6336 s), consistent with
the process/RPC work still happening.

**S5 的 `zero_rpc` / `zero_ruby_processes` 未修，L168 未达成。** S8's write
counter tells the same story: cold-install median `WriteTransferCount`
301484 bytes vs no-change 297156 bytes (4328 B, about 1.4% less) even with a
clean install root, because the counter covers the whole sampled process tree,
including the one Ruby process that is still spawned.

S7 and S8 now pass every assertion, and S5 passes three of five, but L181 is
**not** claimed complete on this run: one scenario still fails two assertions,
and one assertion (S2) is stale rather than green.

### Not verified in this re-run

- The Linux `/proc` collector path and any Linux run of the matrix.
- Reproducibility on another Windows host, or under a different Ruby patch level
  or Bundler version; no CI run, and no CI threshold is claimed.
- Whether the S2 assertion will be relaxed, and whether the L168 zero-process /
  zero-RPC path exists in any branch; this evidence is anchored at `146d404`
  only.
- Wall-time comparisons between the 2026-12-06 runs: different N and different
  host load, so the medians are reported but not compared as a speed claim.
