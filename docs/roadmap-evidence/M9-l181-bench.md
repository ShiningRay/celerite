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
  `celerite install --local` exit non-zero in 5/5 runs, left no
  `gems/hello-1.0.0/lib/hello.rb` under the install root, and a retry with the
  original archive exited 0 and restored the original content. The
  corrupt-archive rejection, residue check and retry checks passed. 口径限制：
  `S7.failure_cleanup` 的谓词 `installed_hello`（`script/bench_m9.rb:1057-1060`）
  只检查该 `lib/hello.rb`，不检查 `specifications/*.gemspec`；断言文案
  “no installed hello gem/spec” 是过宽表述，见 task-520「已知过度声明」。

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

## task-493/495 复跑（HEAD 22dc99b）

- 命令：`ruby script/bench_m9.rb --runs 3`（9 场景 × 3 样本；单次全矩阵 124.3 s，远低于 8 分钟阈值，故未降为 `--runs 1`）
- 仓库：`22dc99b`（= `origin/main`，task-493 `perf(m9): mint the fast-path record after install and expose miss reasons`）
- 报告：`.tmp-t495-artifacts/bench_m9_20261206T071145Z.json`（未入库）；采集器 `win32-process-sampling`
- 与 task-492 的差别之一：场景数 8 → 9（新增 `S5f`），断言数 32 → 37

### 场景矩阵（22dc99b）

| ID | Scenario | N | median wall (s) | ratio vs S1 | assertions | verdict |
| --- | --- | ---: | ---: | ---: | --- | --- |
| S1 | `bundle exec ruby app.rb` (reference) | 3 | 1.2125 | 1.0000 | 3/3 | PASS |
| S2 | `ruby -r<adapter>/setup.rb app.rb` | 3 | 0.3475 | 0.2866 | 4/4 | **PASS**（判据订正后） |
| S3 | `celerite exec ruby app.rb` (default path) | 3 | 1.5286 | 1.2607 | 4/4 | PASS |
| S4 | cold install (empty bundle path) | 3 | 1.8384 | — | 3/3 | PASS |
| S5 | no-change install（默认关闭形态） | 3 | 1.6973 | — | 3/5 | **FAIL** |
| S5f | no-change install（fast path opt-in） | 3 | 1.8173 | — | 2/5 | **FAIL** |
| S6 | native extension build + install + manifest load | 3 | 5.0581 | — | 4/4 | PASS |
| S7 | failure recovery (checksum / corrupt archive) | 3 | 1.9383 | — | 5/5 | PASS |
| S8 | disk writes (install root + write bytes) | 3 | 1.6541 | — | 4/4 | PASS |

合计 **32 pass / 5 fail / 0 unmeasured**，overall FAIL。

### A. `S2.adapter_no_bundler` 判据订正（`script/bench_m9.rb`）

判据由「Bundler 未定义」改为「未加载真实 `bundler/setup`，且 `Bundler` 由适配层提供」，原因是 task-485（`e96551f`）在 `assets/runtime/setup.rb:339-394` 引入了最小 shim，旧的 `bundler=0` 半边从此不可能成立。新判据同时在两侧取证：

1. probe 仍打印 `loaded=`（`$LOADED_FEATURES` 中是否有 `bundler/setup.rb`），并新增 `probe_json=` 行（`script/bench_m9.rb:609-620`）携带 `bundler_defined` / `setup_source_file` / `setup_source_line`；
2. 父进程断言（`script/bench_m9.rb:1072`）要求 `loaded=false`，且若 `Bundler` 存在，`Bundler.method(:setup).source_location[0]` 必须与 `assets/runtime/setup.rb` 是同一文件（`shim_owned`）；
3. `defined?(Bundler)` 的实际值只写进 detail 供审计，不单独决定 PASS/FAIL。

实测 3/3 一致：

```
loaded=false defined="constant" setup="C:/Users/ShiningRay/projects/ShiningRay/celerite/assets/runtime/setup.rb":355 shim_owned=true
```

即：没有加载真实 `bundler/setup`，`Bundler` 常量确实由 shim 提供，`source_location` 落在 `assets/runtime/setup.rb:355`。`S2.adapter_no_bundler` 由 task-492 的 FAIL 转 PASS（S2 4/4）。这不是"放宽到只看 `loaded=false`"，而是用可观测的归属判据替换了被 shim 作废的旧断言。

### B. 新增 `S5f`：opt-in 快路径测量（不改 S5 默认语义）

`S5` 原样保留（三个开关都不设，照测默认关闭形态，照实报 FAIL）。并列的 `S5f`（`script/bench_m9.rb:86` 声明、`script/bench_m9.rb:1148` 执行）在每次样本里：带开关冷装一次（同组开关，用于 mint record）→ 再无变化 install 一次。开关名按源码核对：`CELERITE_FAST_PATH`（`src/celerite/fast_path_store.cr:45`，值必须是 `"1"`）、`CELERITE_EVAL_CACHE`（`src/celerite/eval_cache_store.cr:17`，同样必须是 `"1"`）、`CELERITE_FAST_PATH_DEBUG`（`src/celerite/lock_fast_path.cr:52`，只用于收集 reason）；`LockFastPath.enabled?` 要求前两个同时开启（`src/celerite/lock_fast_path.cr:88-90`）。

实测 3/3 样本一致（`s5f-0N.err` 原文）：

```
fast-path: install miss (record)
fast-path: install record miss (verify:sha256:gemfile:Gemfile)
bridge: procs=1 rpc=9 req_bytes=2249 resp_bytes=290596
```

install 本身成功（`s5f-01.out`：`Updating files in vendor/cache` / `Bundle complete! 1 Gemfile dependency, 1 gem now installed.`），`S5f.exit_zero` PASS，`S5f.install_root_unchanged` PASS（`changed_paths=[[], [], []]`）；但 `S5f.fast_path_hit`、`S5f.zero_rpc`（`rpc=9`）、`S5f.zero_ruby_processes`（`1`）FAIL。**开关开启后仍未观测到 0 procs / 0 RPC。**

原因（实测定位，不是推测）：

1. **mint 失败**：`fast-path: install record miss (verify:sha256:gemfile:Gemfile)` 来自 `src/celerite/install_fast_path.cr:331-332` 的 `document.verify(base, runtime)`。eval cache 条目记录的 `gemfile.sha256` 是 `c70fb7434ced72d092d228fbf979a3ece26024bb7e4c65409bdbe2685348ba69`，它等于把 `Gemfile` 按 LF 归一化后的 SHA-256；而磁盘上的 `Gemfile` 是 CRLF（`39e6f9da2c0ebb819aff5f46eec244081462a97898497568742be9d80d9697c5`，43 字节、2 个 CRLF）——本机 Ruby 的 `File.write` 会把 `\n` 写成 CRLF，于是 harness 写出的 fixture Gemfile 全是 CRLF。`EvalFingerprint#verify` 按原始字节比对（`src/celerite/eval_fingerprint.cr:232-240`），两边永远不等，记录永远 mint 不出来，所以第二次 install 只能 `miss (record)`。
   旁证：`spec/m8_eval_fingerprint_spec.cr:265` 的 `V12: CRLF and LF inputs digest differently and gemfile.sha256 stays equal` 说明 `gemfile.sha256` 在设计上对行尾不敏感；读回校验却用原始字节，两处语义不一致。这一缺陷在 `src/**`，不在本任务写入范围内，只记录不修。
2. **mint 成功后还有 `app-cache` 闸**：诊断时把 `Gemfile` 改成 LF 后再跑，得到 `fast-path: install record (digest=482aa1693950 nonce=…)`（mint 成功），但下一次 install 仍 `miss (app-cache)`：fixture 自带 `vendor/cache/hello-1.0.0.gem`（离线安装需要它），而 `src/celerite/install_fast_path.cr:223` 规定 app cache 存在时快路径不适用（`app_cache_exists?`，`src/celerite/install_fast_path.cr:548-553`）。

因此本次没有构造出同时满足 mint 与 app-cache 两个前置的 fixture；`0 procs / 0 RPC` 未观测到，两个理由都照实记录，未改测法、未伪造。

### 与 task-492（`146d404`，29 PASS / 3 FAIL）的逐条差异

| 断言 / 场景 | task-492 @ `146d404` | 本次 @ `22dc99b` | 说明 |
| --- | --- | --- | --- |
| `S2.adapter_no_bundler` | FAIL（旧判据要求 `bundler=0`） | **PASS** | 判据订正（本任务 A 项） |
| `S5f.*`（5 条） | 不存在 | 2 PASS / 3 FAIL | 新增 opt-in 轮（本任务 B 项） |
| `S5.zero_rpc` | FAIL（`rpc=9`） | FAIL（`rpc=9`） | 默认形态未变 |
| `S5.zero_ruby_processes` | FAIL（`1`） | FAIL（`1`） | 默认形态未变 |
| 其余 26 条（S1/S3/S4/S5 三条/S6/S7/S8 全部） | PASS | PASS | 无变化 |
| 总计 | 29 / 3（8 场景，32 条） | 32 / 5（9 场景，37 条） | 场景与断言各 +1 / +5 |

### 仍红项与原因

- `S5.zero_rpc`（`rpc=9`）、`S5.zero_ruby_processes`（`1`）：默认关闭形态的 L168 判据，本轮未修，和 task-492 完全一致。
- `S5f.fast_path_hit`、`S5f.zero_rpc`（`rpc=9`）、`S5f.zero_ruby_processes`（`1`）：mint 被 CRLF `Gemfile` 的 `verify:sha256:gemfile:Gemfile` 挡住；另外 fixture 的 `vendor/cache` 会触发 `app-cache` 闸。

**L181 未完成、L168 未达成（默认形态仍 1 Ruby / 9 RPC）。**

### 本轮未验证

- `src/**` 的两处缺口（CRLF 下 `EvalFingerprint#verify` 与 `gemfile.sha256` 语义不一致；`app-cache` 前置未纳入 S5f fixture）只定位、未修，本任务写入范围不含 `src/**`。
- 未验证「mint 与 app-cache 前置都满足时，无变化 install 是否真的 0 procs / 0 RPC」：没有构造出这样的 fixture，本次只能证明这两个前置是目前未命中的直接原因。
- 未在 Linux 或另一台 Windows 主机复跑，未跑 CI；wall 时间不与 task-492 做速度比较（N 与宿主负载不同）。

## task-496 复跑（HEAD e924719）

- 命令：`ruby script/bench_m9.rb --runs 3`（PATH 前置 `C:\msys64\ucrt64\bin;C:\msys64\usr\bin`）。三次样本均正常完成，未触发 8 分钟降级条件，未降 `--runs`。
- 环境：Windows x64-mingw-ucrt，Ruby 4.0.6、Bundler 4.0.24；报告 `host.git_head=e92471986daf0635c05be34c874d95cbd32d2b94`、`generated_at=2026-12-06T09:09:58Z`。
- 原始报告：`.tmp-scratch/bench-m9/bench_m9_20261206T090958Z.json`（未提交；逐样本 stdout/stderr 在 `.tmp-scratch/bench-m9/logs/`）。

### 场景矩阵（本次）

| ID | Scenario | N | median wall (s) | ratio vs S1 | assertions | verdict |
| --- | --- | ---: | ---: | ---: | --- | --- |
| S1 | `bundle exec ruby app.rb` (reference) | 3 | 1.4318 | 1.0000 | 3/3 | PASS |
| S2 | `ruby -r<adapter>/setup.rb app.rb` | 3 | 0.2218 | 0.1549 | 4/4 | PASS |
| S3 | `celerite exec ruby app.rb` (default path) | 3 | 1.3493 | 0.9424 | 4/4 | PASS |
| S4 | cold install (empty bundle path) | 3 | 1.6674 | — | 3/3 | PASS |
| S5 | no-change install（默认关闭形态） | 3 | 1.5864 | — | 3/5 | **FAIL** |
| S5f | no-change install（fast path opt-in） | 3 | 0.3980 | — | 5/5 | **PASS** |
| S6 | native extension build + install + manifest load | 3 | 6.3630 | — | 4/4 | PASS |
| S7 | failure recovery (checksum / corrupt archive) | 3 | 1.0996 | — | 5/5 | PASS |
| S8 | disk writes (install root + write bytes) | 3 | 1.3983 | — | 4/4 | PASS |

合计 **35 pass / 2 fail / 0 unmeasured**，overall FAIL。

### S5 与 S5f 实测原文

S5（三个开关都不设；`celerite install --local`）3/3 样本一致，断言 3/5：

```
bridge: procs=1 rpc=9 req_bytes=2262 resp_bytes=290613
```

S5f（`CELERITE_FAST_PATH=1` + `CELERITE_EVAL_CACHE=1` + `CELERITE_FAST_PATH_DEBUG=1`）3/3 样本一致，断言 5/5。种子 install（起 Ruby、写记录）与随后无变化 install（命中）的样本 1 原文：

```
# S5f_seed_1.err
fast-path: install miss (record)
fast-path: install record (digest=60f4af351996 nonce=5a533b12)
bridge: procs=1 rpc=11 req_bytes=4805 resp_bytes=290503

# s5f-01.err
fast-path: install hit (digest=60f4af351996)
fast-path: install record (digest=60f4af351996 nonce=f36ebe5c)
bridge: procs=0 rpc=0 req_bytes=0 resp_bytes=0
```

三次命中的 digest 分别为 `60f4af351996`、`13581d0ac2e5`、`94237fb037e4`；`S5f.fast_path_hit`、`S5f.zero_rpc`、`S5f.zero_ruby_processes` 三条由 FAIL 转 PASS，`S5f.install_root_unchanged` 仍 PASS（`changed_paths=[[], [], []]`）。

### 转绿不是假绿：hit 上游取证

1. **记录由种子 Ruby 路径写入**：seed 的 stderr 是 `fast-path: install miss (record)` + `install record (digest=60f4af351996 nonce=5a533b12)`，`procs=1 rpc=11`；第二次才出现 `install hit`。不是先造命中再回填记录。
2. **记录的 Gemfile 摘要确为 LF 归一化值**：`entry.json` 的 `fingerprint.verify.files[0]` 为 `role=gemfile`、`sha256=c70fb7434ced72d092d228fbf979a3ece26024bb7e4c65409bdbe2685348ba69`。同一 fixture 的磁盘 `Gemfile` 是 CRLF，原始字节 SHA-256 为 `39e6f9da2c0ebb819aff5f46eec244081462a97898497568742be9d80d9697c5`（43 字节、2 个 CRLF）；两者只差行尾。命中能在 CRLF fixture 上成立，说明 `EvalFingerprint.normalize_line_endings` 只对 `role=="gemfile"` 折叠 CRLF（`src/celerite/eval_fingerprint.cr:41-45`、`:251`），eval-chain 与 gemspec 仍按原始字节。
3. **`vendor/cache` 完整性守卫真实参与判定**：fixture 的 `vendor/cache/hello-1.0.0.gem` SHA-256 为 `64df3a55fdfeaf8e8a10df221d1df3d065b2388ec4b16820f6ae06a277928bb4`，与 `Gemfile.lock` 的 `hello (1.0.0) sha256=64df3a55fdfeaf8e8a10df221d1df3d065b2388ec4b16820f6ae06a277928bb4` 相等。把同一路径换成内容不同的 gem 后，用相同开关和同一命令复跑，命中立即消失：

```
fast-path: install miss (app-cache:sha256:hello-1.0.0)
bridge: procs=1 rpc=7 req_bytes=1989 resp_bytes=288663
```

（复现目录 `.tmp-scratch/bench-m9/scratch/s5f-01`；恢复原 gem 后 SHA-256 回到 `64df3a55...`。）可见 hit 只在 `app_cache_incomplete_reason` 逐条通过（lock 有 CHECKSUMS 条目、`.gem` 存在、SHA-256 相符）时发生；`--local` 不再是无条件 miss。

### 与 task-495（`affb202`，32 PASS / 5 FAIL）的逐条差异

| 断言 / 场景 | task-495 @ `affb202` | 本次 @ `e924719` | 说明 |
| --- | --- | --- | --- |
| `S5f.fast_path_hit`、`S5f.zero_rpc`、`S5f.zero_ruby_processes` | 3 条 FAIL（`miss (record)`，reason `verify:sha256:gemfile:Gemfile`；随后 `app-cache` 挡回） | **3 条 PASS**（hit 3/3，`procs=0 rpc=0`） | task-496 的 Gemfile LF 归一化与 `vendor/cache` 逐条 CHECKSUMS 守卫生效 |
| `S5f.exit_zero`、`S5f.install_root_unchanged` | PASS | PASS | 无变化 |
| `S5.zero_rpc`、`S5.zero_ruby_processes` | FAIL（`rpc=9`、`1`） | FAIL（`rpc=9`、`1`） | 默认关闭形态未变，照实红 |
| `S2.adapter_no_bundler` | PASS（4/4） | PASS（4/4） | 无变化 |
| S1/S3/S4/S5 其余三条/S6/S7/S8 | PASS | PASS | 无断言漂移 |
| 总计 | 32 / 5（9 场景，37 条） | 35 / 2（9 场景，37 条） | 仅 S5f 三条转绿 |

wall 中位（task-495 → 本次）：S1 1.2125→1.4318、S2 0.3475→0.2218、S3 1.5286→1.3493、S4 1.8384→1.6674、S5 1.6973→1.5864、S5f 1.8173→0.3980、S6 5.0581→6.3630、S7 1.9383→1.0996、S8 1.6541→1.3983。除 S5f 外不据此下速度结论：样本只有 3 次，宿主负载与时段不同。

### 仍红项与原因

- `S5.zero_rpc`（`rpc=9`）、`S5.zero_ruby_processes`（`1`）：默认形态三个开关都不设，`LockFastPath.enabled?` 为假，`InstallFastPath.attempt` 在 `src/celerite/install_fast_path.cr:188` 直接返回 `{nil, nil}`，每次仍走 Ruby 桥。L168 的目标是默认形态归零；本轮只复跑与记录，未改 `script/bench_m9.rb`、未改任何断言、未改 `src/**`。
- 无其它红项。

**L181 未完成、L168 未达成（默认形态仍 1 Ruby / 9 RPC）。**

### 本轮未验证

- 未在 Linux 或 CI 复跑；未重跑 task-495/task-492 的历史样本，历史数字按原文档引用。
- 未验证「默认形态开启快路径」之外的其它归零路线：`S5` 三开关全关，是刻意保留的默认语义。

## task-513 断言语义拆分（S5 / S5d / known_gap）

### 改前为什么永远是 35 PASS / 2 FAIL

- 改前 `script/bench_m9.rb` 的 S5（场景声明 `:78-84`、执行 `:1113-1141`）带五条硬断言，其中 `S5.zero_rpc`、`S5.zero_ruby_processes` 要求默认路径 `rpc==0 && procs==0`；这两条由 `evaluate_report!`（`:460-483`）计入 `passed`。
- 默认安装形态实测稳定为 `procs=1`、`rpc=9`（本文件前几节多轮一致）。因此 S5 固定 3/5，整份报告固定 35 PASS / 2 FAIL，L181 的基准矩阵无法被判为满足。
- 这两条判据的归属是 `docs/roadmap.md:168`（L168「零 Ruby 启动」），不是 `docs/roadmap.md:181`（L181 只要求基准覆盖 `bundle exec ruby app.rb`、直接 `ruby -r.../setup`、冷热安装、原生扩展、失败恢复、磁盘写入）。装具把 L168 的判据塞进 L181 的 S5，导致 L181 被一个不属于它的目标长期拖红。

### 改后结构

- **行号口径**：以下 `script/bench_m9.rb` 锚点按 HEAD `5e3d7b0` 更新；`7004aab` 旧口径为 `run_s5 :1222`、`run_s5d :1255`、`run_s5_fastpath :1278`、`assertion :943`、`scenario_matrix :570`、`build_report :1450`、`render_table :1505`。
- **S5（`script/bench_m9.rb:87-93`）**：只保留 `S5.exit_zero`、`S5.no_install_output`、`S5.install_root_unchanged` 三条硬断言；`run_s5`（`:1206`）仍采集样本里的 `bridge.rpc` 与 `ruby_process_count`，报告继续写出，供 L168 后续裁定使用。
- **S5d（`:94-101`，新增）**：与 S5 相同的默认环境与安装形态，断言仅 `S5d.zero_rpc`、`S5d.zero_ruby_processes`（`procs==0 && rpc==0`），两条均声明 `known_gaps:` 且落 `expectation: "known_gap"`；`run_s5d`（`:1239`）每轮都重新 seed 再测，未把 S5 的样本改绿或删掉。当前产品默认为 `1/9`，本轮 S5d 是 **KNOWN_GAP**，不是 PASS。
- **S5f（`:102-108`）**：保持 opt-in 快路径原样（`CELERITE_FAST_PATH=1` + `CELERITE_EVAL_CACHE=1`），`run_s5_fastpath`（`:1262`）5/5 绿；它证明「开关开启后可归零」，不代表默认路径归零。
- **expectation 语义**：`assertion`（`:927`）写出 `expectation`（缺省 `pass`）；`assertion_counts`（`:482-489`）把断言分为 `passed` / `known_gap` / `failed` / `unexpected_pass`；`known_gap` 不计入 `passed`，但 `known_gaps`（report 顶层数组）逐条带 `scenario` / `name` / `pass` / `detail`，同时保留在场景断言里供报告展示。
- **`--evaluate` 双向校验**：`evaluate_report!`（`:527`）+ `contract_violations`（`:501-525`）在三条路径退出 1：`pass` 断言为红（`assertion failed`）、`known_gap` 断言实际为绿（`known gap unexpectedly passed`）、出现 `unmeasured`（`unmeasured metrics present`）。退出码 0 仅表示契约满足：`pass` 全绿且 `known_gap` 全红。`scenario_matrix`（`:554`）在 `--list-scenarios` 中列出 S5d 及每条断言的 `expectation`。
- **报告汇总**：`build_report`（`:1434`）与 `render_table`（`:1489`）区分 `passed` / `known_gap` / `failed` / `unexpected_pass`，`unmeasured` 单独计数；`report["passed"]` 现在来自契约判定，不再等于「全部断言为真」。

### 实跑计数（HEAD `f8c0efc` + 本任务改动）

- `ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-t513/bench-r1`：exit 0；S1/S2/S3/S4/S5/S5f/S6/S7/S8 全 PASS，S5 3/3、S5f 5/5，S5d **KNOWN_GAP**（`procs=1 rpc=9`）；汇总 `35 passed / 2 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`。
- `ruby script/bench_m9.rb --runs 3 --artifact-dir .tmp-t513/bench-r3`：exit 0；三次 S5d 样本均为 `{"procs"=>1,"rpc"=>9}` 与 `1`，汇总同为 `35 / 2 / 0 / 0; unmeasured: 0`；报告 `.tmp-t513/bench-r3/bench_m9_20261206T183136Z.json`（未提交）。
- `ruby script/bench_m9.rb --evaluate .tmp-t513/bench-r3/bench_m9_20261206T183136Z.json`：exit 0，输出 `evaluate: PASS (...; passed=35 known_gap=2 failed=0 unexpected_pass=0 unmeasured=0)`。
- 环境：Windows x64-mingw-ucrt，Ruby 4.0.6，Bundler 4.0.24，窗口 50 ms；报告 `host.git_head=f8c0efccecdf8fce38ece04fe9b59343a2715ff5`。C:\Temp 下的 artifact 目录会被本机文件访问策略拒绝（`celerite internal error: Unable to create directory ... vendor\bundle: 拒绝访问`），故两次正式跑改在仓库内 `.tmp-t513/`，跑完删除，不入库。

### spec 覆盖（`spec/m9_bench_harness_spec.cr`，9 examples 全绿）

1. 十场景矩阵（S1-S8 + S5d + S5f）且 N=5、断言带 expectation（`:78`）。
2. S5 不含 `zero_rpc` / `zero_ruby_processes`（`:98`）。
3. S5d 存在，断言为两条 zero 且 `expectation=known_gap`（`:110-124`）。
4. `known_gap` 不计数为 `passed`：契约满足报告汇总为 `passed=35 known_gap=2 failed=0`（`:162`）。
5. `known_gap` 变绿 → 退出 1，错误含 `known gap unexpectedly passed` 与断言 id（`:153`）。
6. 任一 `pass` 断言为红 → 退出 1（`:144`）。
7. 出现 `unmeasured` → 退出 1（`:175`）；另覆盖 collector 无数据返回 null（`:128`）与残缺矩阵拒绝（`:183`）。
- 全部用注入 JSON 驱动，不真跑场景。`git grep "S5\.zero_rpc\|S5\.zero_ruby_processes"` 在 `script/` 与 `spec/` 已无命中；`zero_rpc` 仅存在于 S5d/S5f 的合法断言与历史证据节。

### 门禁（本任务改动后实跑）

- `crystal tool format --check src spec` exit 0。
- `shards build` exit 0，仅既有 2 条 `File.executable?` deprecation warning（`src/celerite/cli/commands_install.cr:2574` 等）。
- `crystal spec spec/m9_bench_harness_spec.cr`：9 examples, 0 failures；`spec/m9_differential_nested_exec_spec.cr`：2 examples, 0 failures；`spec/m9_runtime_auto_spec.cr`：4 examples, 0 failures。
- `ruby script/compat-claims-index --check`：`compat-claims: 304 claims, index up to date`；`git diff --check` 空。

### 定位与结论

- **S5d 的两条 `known_gap` 是已知缺口登记，不是通过。** 它把「默认路径未归零」显式留在报告里，既不删除也不伪装成绿；产品默认仍为 1 Ruby / 9 RPC。
- **S5f 是 opt-in 快路径**：仅在 `CELERITE_FAST_PATH=1` + `CELERITE_EVAL_CACHE=1` 时 5/5 绿，不能外推为默认路径；默认路径的 L168 判据由 S5d 承担。
- **L168 未达成**（默认路径 1 Ruby / 9 RPC）；**L181 未勾选**。本任务只让 L181 的基准契约可满足（35 pass + 2 known_gap，0 fail，0 unmeasured），L181 是否可勾选需后续独立裁定，本节不宣布。
- 未验证：未在 Linux/CI 复跑；未重跑 task-492/495/498/499 的历史样本；C:\Temp artifact 路径的失败已定位为环境访问策略，不是 bench 逻辑，但未进一步确认策略来源。

## task-517 --evaluate 完整性校验

### 独立核验暴露的两个缺口（task-513 @ `7004aab`）

- **缺口①**：`--evaluate` 只检查报告里**已有**断言的真假与 `expectation`，不检查断言是否存在。删掉一条 `pass` 断言（如 `S5.exit_zero`）后，报告仍满足旧契约，`--evaluate` exit 0 且 `passed=34`——缺失的 `pass` 断言不被发现。
- **缺口②**：报告顶层的汇总块（`assertions` / `known_gaps` / `unmeasured` / `passed` / `contract`）完全不被校验。把 `assertions.passed` 改成 `999`、`known_gaps` 清空、`passed=true`，`--evaluate` 仍 exit 0，而按断言重算实为 35。
- 附带：上一节 S5f 断言行号在 `7004aab` 的文档版本写作 `:102-109`；`5e3d7b0` 已修正为 `:102-108`。`script/bench_m9.rb` 的 S5f 声明块在 `7004aab` 与 `5e3d7b0` 两版均为 `:102-108`（`:109` 是 S6 的 `{`）。

### 修法（只改 `script/bench_m9.rb` 的 `--evaluate` 路径）

- `evaluate_report!`（`script/bench_m9.rb:527`）在既有 `contract_violations`（`:501`）之前新增两道校验，任一条命中即 `AssertionError`、退出 1：
  - `assertion_matrix_violations`（`:1538`）以 `SCENARIOS` 矩阵为准逐场景逐断言核对：缺 `pass` → `missing assertion: <id>`；缺 `known_gap` → `missing known_gap assertion: <id>`（保留 task-513 的既有措辞）；`expectation` 与矩阵不符 → `expectation mismatch: <id> must be <expected>`；出现矩阵外断言 → `undeclared assertion: <id>`。
  - `summary_violations`（`:1568`）由场景断言重算 `passed` / `known_gap` / `failed` / `unexpected_pass`、`known_gaps`（`scenario`/`name`/`pass` 三元组）、`unmeasured` 条数，以及 `passed`（= 无 `failed`、无 `unexpected_pass`、无 `unmeasured`），与报告顶层逐项比对；顶层 `passed` 与 `contract.satisfied` 不符同样违约。消息形如 `report summary mismatch: passed=999 recomputed=35`、`known_gaps=0 recomputed=2`、`passed=true recomputed=false`。
- 退出码语义不变：0 = 契约满足；1 = 契约破坏（含上述新违约）。`--list-scenarios`、`--runs` 与正常跑路径未改。
- **未改任何场景的断言集合或 `expectation`**，未改 `src/**`；这是装具收紧，不是产品变化。

### 篡改实验（`--runs 1` 报告副本，Python 改 JSON，UTF-8 无 BOM）

- 基线：`ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-t517/bench-r1` exit 0；报告 `bench_m9_20261206T200618Z.json`；`--evaluate` 原报告 exit 0，输出 `evaluate: PASS (...; passed=35 known_gap=2 failed=0 unexpected_pass=0 unmeasured=0)`。
- 篡改①（删 `S5.exit_zero`）：`ruby script/bench_m9.rb --evaluate C:\Temp\t517\tamper-missing.json` **exit 1**，消息 `evaluate: FAIL missing assertion: S5.exit_zero`。
- 篡改②（顶层 `assertions.passed=999`）：`ruby script/bench_m9.rb --evaluate C:\Temp\t517\tamper-summary.json` **exit 1**，消息 `evaluate: FAIL report summary mismatch: passed=999 recomputed=35`。

### spec（`spec/m9_bench_harness_spec.cr`，15 examples 全绿）

- 新增 6 例，全部注入 JSON、不真跑场景：缺 `pass` 断言（`:224`，消息 `missing assertion: S5.exit_zero`）、缺 `known_gap` 断言（`:232`，`missing known_gap assertion: S5d.zero_rpc`）、汇总 `passed=999`（`:241`，`report summary mismatch`）、顶层 `passed=true` 但重算为红（`:250`）、`known_gaps` 被清空（`:259`，`known_gaps=0 recomputed=2`）、矩阵外多一条 `pass` 断言（`:270`，`undeclared assertion: S5.invented`）。既有 9 例保持绿。
- helper `contract_report`（`:61`）默认写出自洽汇总块，各用例只注入一处违约，保证每个新用例能独立证明对应违约。

### 实跑计数（HEAD `36c320c` + 本任务改动）

- `ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-t517/bench-r1`：exit 0；S1/S2/S3/S4/S5/S5f/S6/S7/S8 全 PASS，S5d `KNOWN_GAP`（`procs=1 rpc=9`）；汇总 `35 passed / 2 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`。
- 该报告 `--evaluate` exit 0（输出见上）。
- 门禁（本任务改动后实跑）：`crystal tool format --check src spec` exit 0；`shards build` exit 0（仅既有 deprecation）；`crystal spec spec/m9_bench_harness_spec.cr` 15 examples / 0 failures；`ruby script/compat-claims-index --check` = `compat-claims: 304 claims, index up to date`；`git diff --check` 空。

### 定位与结论

- 这是装具收紧：`--evaluate` 从「只验已有断言真假」变为「先验断言集合完整、再验顶层汇总计数自洽、最后验断言真假」；缺断言、多断言、`expectation` 漂移、顶层 `assertions`/`known_gaps`/`unmeasured`/`passed`/`overall`/`contract.satisfied` 与重算不符都退出 1。`report["assertions"]["items"]` 与 `report["contract"]["violations"]` 的内容不在校验范围内（`summary_violations` 只重算并比对计数，`script/bench_m9.rb:1568-1621`）。
- **不改变任何场景断言与 `expectation`，不改变 L168 / L181 结论**：默认路径仍 1 Ruby / 9 RPC，S5d 仍是 known_gap，`35 / 2 / 0` 计数不变；L181 是否可勾选仍需独立裁定。
- 未验证：未在 Linux/CI 复跑；未重跑历史样本；篡改实验只在 Windows x64-mingw-ucrt、Ruby 4.0.6 上做。

## task-520 L181 勾选与工件落库

### 裁定与口径

- 来源：task-519（hanlin）裁定 A-with-conditions。L181（`docs/roadmap.md:181`）的六类覆盖（`bundle exec ruby app.rb`、直接 `ruby -r.../setup`、冷/热安装、原生扩展、失败恢复、磁盘写入）均有本机 install/exec 实测；L168（`docs/roadmap.md:168`）的默认路径零 Ruby/零 RPC 仍未达成；S5d 两条 `known_gap` 属 L168，不阻塞 L181 字面但必须披露。
- 本节取代本文件 task-513/517 节内的「L181 未勾选」「仍需独立裁定」等当时口径；L168 未达成、M9 未完成。

### 工件与复现

- 工件：`docs/roadmap-evidence/bench/m9-l181-20261206.json`（100907 bytes，SHA-256 `31AB9CD5AEC63FEA2CFFF2C49B6A0E11663B2BFB57EF7533A8A6E220848C2BD9`）。JSON 为 `--runs 3` 报告原样复制，未裁剪字段。
- 运行：`ruby script/bench_m9.rb --runs 3 --artifact-dir .tmp-t520`，exit 0；报告 `.tmp-t520/bench_m9_20261206T210548Z.json`；汇总 `35 passed / 2 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`。
- 评估：`ruby script/bench_m9.rb --evaluate .tmp-t520/bench_m9_20261206T210548Z.json`，exit 0，输出 `evaluate: PASS (...; passed=35 known_gap=2 failed=0 unexpected_pass=0 unmeasured=0)`。
- `host.git_head=5e3d7b0aa8080071e0966d9b9881b7a6b6f74845`。报告记录的是运行时代码 HEAD；本任务提交在其后，因此工件中的 HEAD 是父提交，可能滞后于提交本身。
- 本机环境（D1）：Windows x64-mingw-ucrt、Ruby 4.0.6 +PRISM、Bundler 4.0.24、Crystal 1.22.1、gcc 16.2.0（msys2 UCRT64）；50 ms 进程树采样、3 次中位。

### D1–D9 摘要

- D1 平台/采样边界：见上；wall 为宿主相关，不用于跨机比较。
- D2 S5d 两条 `known_gap`（实测 `procs=1 rpc=9`）属 `docs/roadmap.md:168` L168，不属 L181；`known_gap` 不计入 `passed`。
- D3 S5f 仅在 `CELERITE_FAST_PATH=1` + `CELERITE_EVAL_CACHE=1` 下 5/5 绿，是 opt-in 快路径，不代表默认路径。
- D4 S6 的扩展由本机真实 Ruby/gcc 工具链构建并加载，未覆盖其它工具链组合。
- D5 S7 为校验和篡改 + 截断归档两种构造；`S7.failure_cleanup` 只以 `gems/hello-1.0.0/lib/hello.rb` 是否存在为判据，未查 `specifications/*.gemspec`。
- D6 S8 为 `tree_snapshot` + Win32 `WriteTransferCount` 50 ms 采样下界；no-change 仍有非零写入（下界约 296 KB），`S8.nochange_no_rewrite` 只证明 install root 无重写，非零写入下界不等于归零证明。
- D7 未覆盖：Linux/macOS/CI/干净机复跑、跨 Ruby/Bundler/Crystal 版本矩阵、真实第三方 Rails 规模、S6 之外的工具链组合。
- D8 工件路径见上；JSON 未裁剪；`host.git_head` 为父提交、滞后于本提交；`--evaluate` 只校验断言矩阵与顶层汇总计数，不校验 `report["assertions"]["items"]`/`report["contract"]["violations"]` 内容。
- D9 L181 勾选≠L168 达成≠M9 完成；`docs/roadmap.md:183` 验收未达成。

### 已知过度声明

1. `S7.failure_cleanup` 的断言文案为 “failed installs leave no installed hello gem/spec”（`script/bench_m9.rb:1374`），但谓词 `installed_hello`（`script/bench_m9.rb:1057-1060`）只检查 `vendor/bundle/ruby/<abi>/gems/hello-1.0.0/lib/hello.rb`，不检查 `specifications/*.gemspec`。本文件 S7 节与本节 D5 已按「只查 `lib/hello.rb`」限定，不声称 spec 残留被检查。
2. `--evaluate` 的 `summary_violations`（`script/bench_m9.rb:1568-1621`）只重算并比对顶层 `assertions` 计数、`known_gaps` 三元组、`unmeasured` 条数、`passed`/`overall`、`contract.satisfied`；不校验 `report["assertions"]["items"]` 的逐条内容，也不校验 `report["contract"]["violations"]` 的文本。因此「顶层汇总计数自洽」不等于「报告任意字段都被校验」。

### 未验证

- 未在 Linux/CI/macOS 或干净机复跑；D1 平台口径仅 Windows x64-mingw-ucrt。
- 未跨 Ruby/Bundler/Crystal 版本矩阵复跑；未运行真实第三方 Rails 规模基准。
- L168 未达成（默认路径 `procs=1 rpc=9`）；S5d 仍是 known_gap，不是 PASS。
- `--runs 3` 的 wall 仅作本机记录，不据此下速度结论。

## task-621 lock 侧无变化场景（HEAD a2c56496e19b52a7cc205169baaf7960ac944b15）

### 场景定义与命令

- 新增两个场景（`script/bench_m9.rb:119-133` 场景表）：`S5l`「default-path no-change lock (known gap)」、`S5lf`「no-change lock (fast path opt-in)」。场景矩阵由 10 变 12，`--list-scenarios` 已列出两者的断言与 `expectation`（`script/bench_m9.rb:1128-1129` 分派）。
- lock 命令 argv：`["<repo>/bin/celerite.exe", "lock"]`，无任何开关。来源：`src/celerite/cli/commands.cr:2985`（`lock`）→ `:3028`（`run_lock`）；`LockFastPath.attempt` 在 `src/celerite/lock_fast_path.cr:145`，`enabled?` 要求 `FastPathStore.enabled? && EvalCacheStore.enabled?`（`:104`）。
- 两场景同形：fixture（`Gemfile`、`vendor/cache/hello-1.0.0.gem`、seed `Gemfile.lock`）上先 seed `celerite install --local`，记录 `Gemfile.lock` 的 SHA-256，再连续执行两次 `celerite lock`。`S5l` 用默认 env（三个开关都不设）；`S5lf` 用 `CELERITE_FAST_PATH=1` + `CELERITE_EVAL_CACHE=1` + `CELERITE_FAST_PATH_DEBUG=1`。
- 采样沿用 S5f 既有机制，未新增计数器：RPC/procs 取自 `bridge: procs=.. rpc=..` 行（`bridge_stats`，`script/bench_m9.rb:998`）；Ruby 进程数取自既有 collector 的 `ruby_process_count`（Win32 50 ms 进程树，`script/bench_m9.rb:440`）。第二次 lock 是判据样本；opt-in 场景的第一次 lock 只负责铸证书（`capture`，不进零断言）。

### 实测（`--runs 1`）

- 运行：`ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-t621`，**exit 1**；报告 `.tmp-t621/bench_m9_20261208T102142Z.json`；`host.git_head=a2c56496e19b52a7cc205169baaf7960ac944b15`。
- 汇总：`assertions: 41 passed / 4 known_gap / 1 failed / 0 unexpected_pass; unmeasured: 0; overall: FAIL`。4 条 known_gap = S5d 两条（`procs=1 rpc=9`、`1`）+ S5l 两条。
- **S5l**：`S5l.exit_zero` PASS `[[0, 0]]`；`S5l.lock_bytes_unchanged` PASS，lock 前后同值 `f1437f38e371e55e4523f617f7616a059f1e8691b4706a69584ca5ea4bf0d36b`；`S5l.zero_rpc` KNOWN_GAP，detail `[{"first" => {"procs" => 1, "rpc" => 1}, "second" => {"procs" => 1, "rpc" => 1}}]`；`S5l.zero_ruby_processes` KNOWN_GAP，detail `[1]`。场景判定 `KNOWN_GAP 2/2 +2 known_gap`。
- **S5lf**：5/5 PASS，`[[0, 0]]`、同一 lock SHA-256、`{"procs" => 0, "rpc" => 0}`、`ruby_process_count=[0]`；命中详情：第一次 lock `fast-path: lock miss (verdict:certificate-command)`，第二次 `fast-path: lock hit (digest=ec0a66deba59)`。
- 断言登记方式：S5l 的 `zero_rpc` / `zero_ruby_processes` 与 S5d 同法登记为 `known_gap`（场景表 `known_gaps:`，断言 `expectation: "known_gap"`），如实保持红，未放宽；S5l 的 exit / bytes 与 S5lf 全部五条登记为 `pass`。S5lf 实测命中且 0/0，故没有降级成 known_gap。

### 与 install 侧（S5d / S5f）的差别

- lock 快路径要到第二把 lock 才命中：第一次实测 miss，reason `verdict:certificate-command`；install 侧的 S5f 则是第一次无变化 install 即命中（seed 铸记录、第二次 install 命中）。这决定了 `run_s5_lock_fastpath`（`script/bench_m9.rb:1399`）把第一次 lock 作为 mint、第二次作为测量样本。
- 默认 lock 的 RPC 比默认 install 小：1 vs 9（S5d 仍 `rpc=9`、`procs=1`）。两者都不是 0，L168 的零启动目标在两侧都未达成。

### S3 预存红点（非本任务引入）

- 本次报告 `S3.default_exec_loads_bundler` 为 FAIL：`loaded=false bundler=1 setup_source_file=...assets/runtime/setup.rb:567`。已定位为产品改动的预期变化在 bench 里未同步：`b7948e2`（task-525，2026-12-07，晚于 task-520 的 `5e3d7b0`）把默认（未设 `CELERITE_RUNTIME`）exec 改为 auto——前置齐全时走 runtime adapter（`src/celerite/cli/commands_install.cr:2320-2346`），而 S3 的断言（`script/bench_m9.rb:1238`）仍要求默认路径加载 `-rbundler/setup`。S3 在 S5l/S5lf 之前执行，本任务未触碰 `run_s3`；修法与口径留给单独任务，本任务不改断言。
- 其余 11 个场景与既有口径一致：S5d/S5l 四条 known_gap、S5f 5/5、S1/S2/S4/S6/S7/S8 全绿。

### L168 结论（只写实测）

- **L168 仍未达成**：无变化 install 默认路径实测 1 Ruby / 9 RPC（S5d），无变化 lock 默认路径实测 1 Ruby / 1 RPC（S5l）。两侧默认路径的 Ruby 启动次数都不是零。
- **lock 侧从此有实测数据**：此前 L168 的 lock 半边只有推理；现在 `S5l`（默认，2 条 known_gap）与 `S5lf`（opt-in，5/5 绿）分别固定了默认不可达、opt-in 可达 0/0 且 lock 字节不变。
- **opt-in 0/0 不等于 L168 达成**：S5f（install）与 S5lf（lock）只在两个开关同时为 1 时 0/0；L168 的默认路径判据没有满足。

### 未验证 / 风险

- 只跑 1 轮（`--runs 1`），无 3 次中位；wall（S5l 1.1163 s、S5lf 0.0832 s）仅本机记录，不据此下速度结论。
- 只在本机 Windows x64-mingw-ucrt、Ruby 4.0.6、Bundler 4.0.24 上跑；未走 Linux/CI，未在干净机复跑。
- `.tmp-t621/` 未提交、不入库。
- `spec/m9_bench_harness_spec.cr:108-126` 仍断言「恰好十场景」且 `matrix.size == 10`：新增 S5l/S5lf 后该 example 会红。本任务写入范围只含 `script/bench_m9.rb` 与本文件本节，未改 spec，也未跑 `crystal spec`（任务禁全量 spec）；spec 矩阵更新需单独任务。

M10 复评口径见 `M10-decision.md` §4（M1–M5）；本文件实测结论不变。
## task-625 资源报告与断言（HEAD 1abdf7a27703c395b11c3938972a7172d988250d）

前因：`docs/roadmap.md:168` 第④句要求基准报告包含 wall/CPU/RSS、RPC 和 I/O。task-625 之前采集与 JSON 报告已实现（`script/bench_m9.rb` 的 `Win32Collector.sample_one/aggregate`、`LinuxCollector.run`），但 `render_table` 只打 `median_s/ratio`，CPU/RSS/read_bytes 无契约断言；`S3.default_exec_loads_bundler` 断言滞后于 task-525 之后的默认 exec（runtime adapter 优先）。

行为：

- `render_table` 增列 `cpu_u_s` / `cpu_s_s` / `rss_kb` / `read_B` / `write_B`，取各场景样本中位数（与既有 `median_s` 同口径），缺失记 `unmeasured`；表格解析依赖的 id/scenario/n/med_s/verdict/assertions 列保持原位。
- 新增契约断言（12 场景 × 3 = 36 条，按能力注册）：`S<id>.cpu_measured`（`cpu_user_s + cpu_system_s > 0`）、`S<id>.rss_measured`（`rss_peak_kb > 0`）、`S<id>.io_read_measured`（`read_bytes > 0`）；S8 保留既有 write 侧 `S8.nochange_write_lower_bound` / `S8.io_measured`。断言实现直接读样本字段，不做「有值即 pass」的空断言。
- `Win32Collector.aggregate` 对 `cpu_system_s` / `read_bytes` / `write_bytes` / `rss_peak_kb` 缺失统一置 nil 并列入 unmeasured；`LinuxCollector.run` 的 `ruby_process_count` 改为能力注记（该平台不采集），不再让场景 FAIL；`NullCollector` 保持 nil。
- S3 对齐：`S3.default_exec_loads_bundler` 更名为 `S3.default_exec_uses_adapter`，断言默认 exec 使用 runtime adapter 且未加载真实 `bundler/setup.rb`，`detail` 保留 `loaded/defined/setup_source_file` 原文。理由：task-525（`b7948e2`）已把默认改为 adapter 优先，旧名编码的是改前契约；保留旧名并标 `known_gap` 会制造「永久不绿」的历史包袱且与新契约同义重复，故选择重命名（若后续需要跨提交比对，按 id 前缀 `S3.default_exec` 检索即可）。未放宽其它断言。
- `spec/m9_bench_harness_spec.cr` 同步更新为 12 场景 / 82 条断言 / 0 known_gap。

后果（本次实测，`ruby script/bench_m9.rb --runs 3 --artifact-dir .tmp-t625`）：

```
assertions: 82 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS
```

各场景中位数（wall / CPU user / CPU system / RSS peak / read / write）：

| id | wall_s | cpu_user_s | cpu_system_s | rss_peak_kb | read_bytes | write_bytes |
| --- | --- | --- | --- | --- | --- | --- |
| S1 | 0.876 | 0.297 | 0.469 | 26084 | 510654 | 27.000 |
| S2 | 0.225 | 0.094 | 0.109 | 18080 | 112873 | 24.000 |
| S3 | 0.677 | 0.328 | 0.297 | 30664 | 287028 | 6579 |
| S4 | 1.428 | 0.547 | 0.781 | 46900 | 3688751 | 307414 |
| S5 | 0.212 | 0.047 | 0.141 | 17568 | 1006032 | 4868 |
| S5d | 0.217 | 0.078 | 0.125 | 17528 | 1006104 | 4872 |
| S5f | 0.211 | 0.078 | 0.125 | 17564 | 1006104 | 4980 |
| S5l | 0.087 | 0.062 | 0.031 | 16104 | 355146 | 5190 |
| S5lf | 0.140 | 0.031 | 0.047 | 16516 | 355162 | 5237 |
| S6 | 4.035 | 1.703 | 1.719 | 253756 | 21047913 | 336409 |
| S7 | 1.299 | 0.594 | 0.766 | 45244 | 3521441 | 293814 |
| S8 | 0.228 | 0.078 | 0.125 | 17600 | 1006032 | 4868 |

要点：S5d/S5l（默认路径 no-change install/lock）仍为 `procs=0 rpc=0`；S5l 首次 lock 有 1 RPC（铸锁），第二次 0/0，与 task-621（`4a79273`）一致。S6 的原生扩展安装 RSS 峰值约 250 MB，CPU 约 3.4 s，属本机编译口径。

报告与提交的 sha 关系：`host.git_head` = `1abdf7a27703c395b11c3938972a7172d988250d`，是生成本报告的**提交前** HEAD（harness 已含本任务改动但尚未提交）；本报告随 task-625 的单个 commit 入库，故该 commit 是报告生成时的父提交的直接后继。

证据：`docs/roadmap-evidence/bench/m9-l181-20261208.json`（154677 B），由 `bench_m9_20261208T135020Z.json` 原样复制。

未验证：Linux 能力注记路径未在本机实跑（Windows 主机）；S5l/S5lf 的 lock hit 行依赖 opt-in 环境，已在 S5lf 中看到 hit。


## task-631 S6d（原生扩展无变化安装命中）

背景（对齐 L168 / L181）：`docs/roadmap.md:168` 第③句验收要求“缓存复用前后输出、依赖、文件内容、退出码一致”，第④句要求基准报告含 wall/CPU/RSS、RPC 与 I/O；`:184` 注记记录了第③句的已知残余“未覆盖「命中后 plugin/source/native 组合、跨 ABI、Ruby 2.7.2」”。S5d 已覆盖纯 Ruby app 的默认路径无变化 install（0 procs / 0 RPC），S6 已覆盖原生扩展冷安装 + `celerite exec` manifest-load parity，但此前缺“原生扩展工程的无变化安装”场景。本任务只补该缺口的测量装具与证据，不改产品。

前因：`script/bench_m9.rb` 原有 S6（冷装原生扩展 gem `native-two`，含 `extconf.rb`/`native_two.c`，断言 install exit 0 + extension artifact + manifest load parity）与 S5d（纯 Ruby app 默认路径 no-change install，断言 0 procs / 0 RPC）。native fixture 由 `prepare_native!` 程序化构建（仓库 `fixtures/` 下无 `extconf.rb`），S6d 直接复用 `@native_base`（同一 native-two / native-app 工程）。

行为：

- `script/bench_m9.rb` 新增场景 `S6d`（`default-path no-change native extension install (0 Ruby / 0 RPC, L168 gate)`，断言 `S6d.exit_zero S6d.zero_procs_rpc S6d.zero_ruby_processes S6d.install_root_unchanged S6d.cpu_measured S6d.rss_measured S6d.io_read_measured`，`n=DEFAULT_RUNS`）。调度接入 `run_scenario` / 场景表 / 头部注释。
- `run_s6d`：每 run 复制 `@native_base` → 独立工作目录；先做一次**冷安装 seed**（`celerite install --local`，`install_env(..., toolchain: true)`，允许真实 Ruby/gcc 本地 toolchain；此步不是被测量样本）；对 seed 后的 `vendor/bundle` 取 `tree_snapshot`（复用既有 helper：逐文件 SHA-256 + size + mtime，digest = 对 `rel\0sha256\0` 排序后 SHA-256）；再执行**被测量的 no-change install**（同一命令、同一 env，只额外加 `CELERITE_FAST_PATH_DEBUG=1` 以记录 `fast-path:` 诊断行——`LockFastPath.debug?` 仅控制输出，不启用/禁用快路径，故样本仍测量真实产品默认路径）；再取 tree_snapshot 并比对。
- 断言：seed exit == 0 且 measured exit == 0（`S6d.exit_zero`）；measured `bridge.procs==0 && bridge.rpc==0`（`S6d.zero_procs_rpc`，L168）；`ruby_process_count==0`（`S6d.zero_ruby_processes`，L168）；install tree 内容 SHA-256 digest 与 seed 后完全一致（`S6d.install_root_unchanged`）；CPU/RSS/IO 观测断言复用 `resource_assertions`（`S6d.cpu_measured/rss_measured/io_read_measured`）。miss 时不放宽断言：detail 原样记录 `seed_exit_code/exit_code/bridge/ruby_process_count/fast_path/changed_paths`，`notes` 记录 miss reason 原文。
- 只跑一次：`ruby script/bench_m9.rb --runs 1`（先设 `$env:PATH="C:\msys64\ucrt64\bin;C:\msys64\usr\bin;"+$env:PATH`；`shards build` 已先行完成，exit 0，仅既有 2 条 `File.executable?` deprecation warning）。

后果（本次实测，`--runs 1`，Windows 主机）：

```
assertions: 89 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS
```

S6d 样本（run 1）：

| 字段 | 值 |
| --- | --- |
| seed_exit / measured_exit | 0 / 0 |
| bridge.procs / bridge.rpc | 0 / 0 |
| ruby_process_count | 0 |
| install_root_unchanged (content SHA-256) | true |
| mtime_unchanged | true |
| tree_files_before / after | 12 / 12 |
| tree_digest (before=after) | `e17a617e4cb1e0c8e1c518d6e7ddb557e7b1cf01eb07a5756de9c2aa02765e75` |
| changed_paths | [] |
| fast_path | hit=true reason=nil lines=["fast-path: install hit (digest=d734216cd66b)", "fast-path: install record (digest=d734216cd66b nonce=6f96683d)"] |
| wall_s / cpu_user_s / cpu_system_s | 0.2897 / 0.1094 / 0.1406 |
| rss_peak_kb | 17468 |
| read_bytes / write_bytes | 1095198 / 5033 |

整体 13 场景汇总（`--runs 1`，同一份报告）：

| id | 场景 | verdict | assertions |
| --- | --- | --- | --- |
| S1 | bundle exec reference | PASS | 6/6 |
| S2 | direct runtime adapter | PASS | 7/7 |
| S3 | celerite default exec (runtime adapter; L167) | PASS | 7/7 |
| S4 | cold install | PASS | 6/6 |
| S5 | no-change install | PASS | 6/6 |
| S5d | default-path no-change install (0 Ruby / 0 RPC, L168 gate) | PASS | 5/5 |
| S5f | no-change install (explicit fast-path opt-in) | PASS | 8/8 |
| S5l | default-path no-change lock (0 Ruby / 0 RPC, L168 gate) | PASS | 7/7 |
| S5lf | no-change lock (explicit fast-path opt-in) | PASS | 8/8 |
| S6 | native extension install and load | PASS | 7/7 |
| S6d | default-path no-change native extension install (0 Ruby / 0 RPC, L168 gate) | PASS | 7/7 |
| S7 | failure recovery (native build) | PASS | 8/8 |
| S8 | disk writes | PASS | 7/7 |

结论：在本机 Windows + Ruby 3.4.1 + 当前默认快路径配置下，**含原生扩展的工程**（native-two gem，经 `extconf.rb`/`make` 编译出 `.so/.dll`）在 seed 冷装后的无变化再次 `celerite install --local` 命中默认快路径（`fast-path: install hit`），`procs=0 rpc=0 ruby_process_count=0`，退出码 0/0 一致，`vendor/bundle` 内容 SHA-256 集合与 seed 后完全一致（12 文件，digest 一致，changed_paths 为空）。这补上了 `:184` 注记中“命中后 ... native ... 组合”这一项的实测证据（本机单平台）。**本结果不代表 L168 全部关闭**：`:184` 其余残余（plugin/source 组合、跨 ABI、Ruby 2.7.2）仍未被本场景覆盖；跨平台/跨 Ruby 版本亦未验证。

报告与提交的 sha 关系：`host.git_head` = `47be5698d79d925ce6050e831f1c93f8276634c0`（`celerite:main`，本任务提交前 HEAD；本报告在该 HEAD 之上生成，随 task-631 单个 commit 入库，故该 commit 为报告所述改动的提交本身）。

证据：`docs/roadmap-evidence/bench/m9-l181-task631-20261208.json`（由 `.tmp-scratch/bench-m9/bench_m9_20261208T153531Z.json` 原样复制，101001 B）。

未验证 / 限制：仅 `--runs 1`（按任务约束，禁止 `--runs 3`/多次全量 bench）；仅 Windows 主机、Ruby 3.4.1、当前 native fixture（native-two）；未覆盖 plugin/source 组合、跨 ABI、Ruby 2.7.2；Linux 路径未实跑；未改产品代码。
## task-634 Linux/macOS CI 契约运行

- 工作流：新增 `.github/workflows/m9-bench.yml`（独立工作流；未修改 `fast-path-gates.yml` 语义；未启用 `ci.yml`）。触发：`workflow_dispatch` + `push` 到 `main`，`paths:` 仅 `.github/workflows/m9-bench.yml`、`script/bench_m9.rb`、`src/**`。matrix：`os=[ubuntu-latest, macos-latest]`、`ruby=["4.0"]`（未回退版本，未静默改口径）。步骤：checkout → `crystal-lang/install-crystal@v1` → `ruby/setup-ruby@v1` → 安装参考 Bundler 4.0.24/2.7.2（复用 fast-path-gates 的 `gem install` 方式；`script/bench_m9.rb` 不读取 `BUNDLER_REF_VERSION` / `CELERITE_REFERENCE_BUNDLER_LIB`，grep 确认，故未注入）→ GNU time 检查（仅 ubuntu-latest）→ `shards build` → `ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-m9bench` → `ruby script/bench_m9.rb --evaluate <report>`（`--evaluate` 是独立校验模式，需已保存 report）→ `actions/upload-artifact@v4`（`if: always()`，名 `m9-bench-<os>-ruby-<ruby>`，path `.tmp-m9bench/`）。无 `continue-on-error`，无 `|| true`。

- 运行（push 触发）：run `48103162879`（workflow "M9 bench contract"，head `394314ac9b3c20ab89684758385adfdfeded59aa`，conclusion=`failure`，2026-12-08T16:13:09Z 触发）。两腿均红：
  - job `147607656340`（`ubuntu-latest / Ruby 4.0`）：conclusion=`failure`。"Run M9 bench contract" 与 "Evaluate M9 bench report" 失败；"Upload M9 bench artifacts" 执行但 warn `No files were found with the provided path: .tmp-m9bench/. No artifacts will be uploaded.`（本次无可下载 artifact）。
  - job `147607656921`（`macos-latest / Ruby 4.0`）：conclusion=`failure`。两步失败；artifact 同样未产出。

- Ubuntu 日志原文关键数字（job 147607656340）：
  - `collector: linux-proc-sampling (Windows: sampled process-tree lower bound at 50 ms; Linux: bench_m8 /proc+cgroup collector; null elsewhere. Missing metrics are null and marked unmeasured.)`
  - `assertions: 37 passed / 0 known_gap / 52 failed / 0 unexpected_pass; unmeasured: 46; overall: FAIL`
  - `report: /home/runner/work/celerite/celerite/.tmp-m9bench/bench_m9_20261208T161625Z.json`
  - `evaluate: FAIL assertion failed: ...; unmeasured metrics present: 8`
  - 代表性失败：`S1.exit_zero: [nil]`、`S1.io_read_measured: [0]`；`S2.cpu_measured: {"cpu_user_s" => [0.03], "cpu_system_s" => [nil], "cpu_total_s" => [0.03]}`、`S2.rss_measured: [nil]`、`S2.io_read_measured: [nil]`；`S5d.zero_ruby_processes: [nil]`；`S6d.exit_zero: [[0, nil]]`、`S6d.zero_ruby_processes: {... "ruby_process_count" => nil ...}`；`S8.nochange_write_lower_bound: unmeasured`。重复出现 `unmeasured tree_cpu_user_s: bench_m8 collector missing metric`（另有 tree_cpu_system_s、tree_rss_peak_kb、root_io、tree_io 等）。S6d 快路径本身命中（`fast-path: install hit (digest=57e3c6d24fe5)`，procs=0 rpc=0）。
  - 第一条真实错误（按断言顺序）：`S1.exit_zero: [nil]`；collector 层首个异常模式：`unmeasured tree_cpu_user_s: bench_m8 collector missing metric`。

- macOS 日志原文关键数字（job 147607656921）：
  - `collector: none (Windows: sampled process-tree lower bound at 50 ms; Linux: bench_m8 /proc+cgroup collector; null elsewhere. Missing metrics are null and marked unmeasured.)`
  - `assertions: 36 passed / 0 known_gap / 53 failed / 0 unexpected_pass; unmeasured: 79; overall: FAIL`
  - `report: /Users/runner/work/celerite/celerite/.tmp-m9bench/bench_m9_20261208T161914Z.json`
  - 第一条真实错误（原文）：`S6d.zero_procs_rpc: fixture preparation failed: RuntimeError: native reference load failed: Source locally installed gems is ignoring #<Bundler::StubSpecification name=native-two version=1.0.0 platform=ruby> because it is missing extensions`（S6/S6d 复用同一 fixture，重复出现）。同时所有 cpu/rss/io 为 nil、`ruby_process_count` 为 nil，S1–S5lf 资源断言随之失败（如 `S1.cpu_measured: {"cpu_user_s" => [nil], "cpu_system_s" => [nil], "cpu_total_s" => [nil]}`、`S5d.zero_ruby_processes: [nil]`）。
  - `evaluate: FAIL assertion failed: ...`。

- 结论与边界：本次 Linux/macOS CI 契约运行均为红色失败，产出可定位证据（run/job id、日志断言原文、真实错误）。**不得据此声称 L168 已验收通过。** 失败原因是 bench 契约/采集器与平台现实的缺口：Ubuntu 上 bench_m8 采集器在 GH runner 上缺失指标、exit_code 为 nil、Linux `ruby_process_count` 标为 capability_unavailable 而场景仍硬断言 `== 0`，故零进程类断言失败；macOS 无 /proc 与 GNU time，按脚本设计落到 null collector，全部资源指标 unmeasured，且原生扩展 fixture 在该环境准备失败（missing extensions）。

- 未验证/缺口：仅 `--runs 1`；仅 Ruby 4.0（未测 3.2）；macOS 无采集器能力（null collector）；Linux `ruby_process_count` capability_unavailable 与零进程断言口径未对齐；macOS 原生扩展 fixture 工具链未通过；本次 artifact 上传配置存在但未产出可下载文件（工作目录/产物路径待查）；未在本机实跑 `script/bench_m9.rb`（按任务约束）；未验证 plugin/source 组合、跨 ABI、Ruby 2.7.2。


## task-637 POSIX I/O 能力诚实化 + Linux ruby 进程分类（HEAD 73a869a）

- 背景：task-635（7a3db9e）修好 POSIX `exit_status`→`exit_code` 映射后，CI run `48122521715` 两条 POSIX 腿仍红——ubuntu 侧 `S1.io_read_measured: [0]`、`S2.io_read_measured: [nil]`、`unmeasured read_bytes: Linux collector missing metric`、`S5d.zero_ruby_processes: [nil]`；macOS 侧该 job 被运行器取消（原因未定，不在本任务范围）。根因：`/proc/<pid>/io` 的 rchar/wchar 只在进程存活时可读，0.2 s 级场景被采样时通常已退出，字节级 I/O 在语义上无法可靠采样；`BenchM8::LinuxCollector` 当时不做 ruby 进程分类，`ruby_process_count` 只能按 capability 声明。
- 方案（二选一，本任务取**方案 1 真值分类**）：Linux 采样器按 `/proc/<pid>/comm`（匹配 `\Aruby`）与 `/proc/<pid>/exe` basename（含 `ruby`）判定，按 pid 去重累计并暴露为 `ruby_process_count`。理由：L168 的「0 Ruby 进程」断言在 Linux 上因此有真实语义；退路（只声明 `capability_unavailable` 并把 `zero_ruby_processes` 设 `known_gap`）会让该断言永久不可测，故未采用。
- 改动（`script/**`、`spec/**`；commit `73a869a` 同时更新了本证据文档）：
  - `script/bench_m8_collector.rb`：新增 `self.ruby_process_name?(comm, exe)`（:593）与 `self.ruby_process?(pid, proc_root: "/proc")`（:599，comm/exe 读取失败一律回 ""）；`TreeSampler#initialize(clock_ticks:, page_size:, classifier: nil)`（:618）注入分类器、新增 `@ruby_pids`/`@classified` 去重，`#ruby_process_count`（:671）在从未采样到进程时返回 nil（不伪造 0），采样循环内 `@ruby_pids[stat.pid] = true if @classifier.call(stat.pid)`（:649）；run 结果新增 `ruby_process_count: sampler.ruby_process_count`（:220）。
  - `script/bench_m9.rb`：`linux_collector_result`（:511）改用 `capabilities = linux_unavailable_io_capabilities(read:, write:)`（:529），`unmeasured` 只补未被 capability 声明的缺失指标（已声明项不重复）；新增 `self.linux_unavailable_io_capabilities`（:569，reason 原文 `no reliable byte-level counter without ptrace/eBPF; /proc/<pid>/io is only readable while the process lives`）；新增 `self.linux_host?`（:789）；`io_assertion_expectation(darwin:, linux:)`（:824）在 linux/darwin 均返回 `known_gap`、Windows 仍 `pass`；`declared_expectation`（:828）透传 `linux:`。`contract_violations` 与本文件头注释同步，未放宽。
- 本机门禁（Windows，工作树 = 7a3db9e + 本次改动，Ruby 4.0.0，Crystal 1.22.1，PATH 前置 `C:\msys64\ucrt64\bin;C:\msys64\usr\bin`）：
  - `ruby -c script/bench_m9.rb`、`ruby -c script/bench_m8_collector.rb` => 均 `Syntax OK`；`ruby script/bench_m9.rb --selftest-collector` exit 0（`"collector": "none"`、`"coverage": "unmeasured"`，7 条指标 nil + 7 条 unmeasured）。
  - `crystal spec spec/m9_bench_collector_spec.cr spec/m9_bench_harness_spec.cr` => **26 examples, 0 failures, 0 errors, 0 pending**。
  - `crystal tool format --check src spec` exit 0；`ruby script/compat-claims-index --check` => `320 claims, index up to date`；`git diff --check` 空。
  - `ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-m9bench-lab` => `89 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`，报告 `"satisfied": true`；Windows 数字与基线 89/0/0/0 完全一致，未因本次改动漂移。
- 父红对照（把两个 script 临时切回 7a3db9e，其余不变，跑新 spec）=> **10 examples, 5 failures**，代表原文：`script/bench_m9.rb:804:in 'BenchM9.io_assertion_expectation': unknown keyword: :linux (ArgumentError)` 与 `script/bench_m8_collector.rb:593:in 'BenchM8::LinuxCollector::TreeSampler#initialize': unknown keyword: :classifier (ArgumentError)`；恢复子版本后复跑 26/0。
- 未验证/缺口：Linux 与 macOS 两腿只能由 CI 复跑验证（本机只有 Windows）；`ruby_process_count` 来自 `/proc` 轮询，对已被回收的进程不可见，Linux 侧仍是「采样到的下界」，0 只表示采样窗口内未见到 ruby 进程；S1/S2 等场景的 read/write 在 Linux 上仍如实为采样值或 nil，期望改 known_gap 后不再阻断契约，但字节级 I/O 能力本身未实现；macOS 本任务未运行。
- 提交：`fix(m9): declare POSIX I/O as a capability gap and classify ruby processes on Linux (task-637)`。
## task-640 POSIX 采样限制显式化 + macOS bench 按需化（HEAD 45abd7c/0f5bea5）

- 背景（父红 run 48133972711，head 73a869a，ubuntu job）：原文 `S2` / `S5l` / `S5lf`：`unmeasured ruby_process_count: Linux collector missing metric`，且 `FAIL S5l.zero_ruby_processes: [nil]`、`FAIL S5lf.zero_ruby_processes: [nil]`；`S7`：`FAIL S7.cpu_measured: {"cpu_user_s"=>[nil],"cpu_system_s"=>[nil],"cpu_total_s"=>[nil]}`、`FAIL S7.rss_measured: [nil]`、`unmeasured cpu_user_s/cpu_system_s/rss_peak_kb: Linux collector missing metric`；汇总 `assertions: 72 passed / 13 known_gap / 4 failed / 0 unexpected_pass; unmeasured: 6; overall: FAIL`。macOS job `147717354661` `cancelled`、`steps: []`、`runner: ""`、started 18:45:19Z / completed 19:00:20Z（排队 15 分钟无 runner 后被取消）——macOS runner 不可得，证据属能力缺口，**不得写成已通过**。

- 改动：
  - `script/bench_m8_collector.rb`：`TreeSampler` 暴露 `tree_incomplete`；`LinuxCollector#run` 结果新增 `capabilities:`（`capability_unavailable`），由 `self.unavailable_sampling_capabilities(result, sampler)` 在 cgroup 合并后计算。声明条件=“采样窗口内无进程样本”(`observed_count == 0`) / “进程树不完整”(`tree_incomplete`) / 采样后最终值仍 nil（含 root 回退缺失）/ 通用兜底；每条 reason 写清具体原因并附 `; <metric> cannot be attributed from this sample`；仅对非 Numeric 指标声明。
  - `script/bench_m9.rb`：`linux_collector_result` 合并 raw sampling capabilities + IO capabilities（按 metric 去重），declared 指标不再进入 `unmeasured`；`linux_unavailable_io_capabilities`：`read_bytes` 在 nil 或 `<= 0` 时声明（`S*.io_read_measured` 判据是 `> 0`，0 是无活样本哨兵）；`write_bytes` 仅 nil/非 Numeric 时声明（numeric 0 是合法测量值，S8 `io_measured`/`nochange_write_lower_bound` 在 0 时应 PASS）；`declared_expectation(..., samples:)` 从样本 capabilities 推导——有 samples 时，`cpu_measured` 在 cpu_total 缺失且两项 split 都被声明时为 `known_gap`，否则 `pass`（支持 macOS 仅 cpu_total）；IO/zero_ruby/write lower bound 按 capability 存在与否给 `known_gap/pass`；无 samples 保留原 IO 平台回退；`scenario_result` 统一规范化每条断言 expectation（含 S5*/S8 非 resource_assertions）；`assertion_matrix_violations` 按 scenario samples 传入 expected。`MacCollector` 累积所有快照/最终快照的 `ruby_pids`（去重），`ruby_process_count` 在无样本时为 nil、有样本时为去重 pid 数（与 Linux 语义一致，避免仅看最终快照假绿）。
  - `src/celerite/installer.cr`：native extension 目录平台改为 `@bridge.ruby_environment.platform`（回退 `Gem::Platform.local.to_s`），修复 macOS RubyGems arch（如 `arm64-darwin-24`）与 Celerite `uname -r` 平台（如 `arm64-darwin-25`）不一致导致扩展 marker 落错目录、Bundler 视为 missing extensions 的问题；`commands_surface.cr` pristine 清理同源修复。
  - `src/celerite/install_fast_path.cr`：`plan_evidence/plan_digest` 接受并使用记录/事实里的 ruby platform（不再硬用 `Gem::Platform.local.to_s`）定位 native extension marker；修复 S6d fast-path 证据在 macOS 上误报 `native-ext:*`。
  - `.github/workflows/m9-bench.yml`：默认 matrix 仅 `ubuntu-latest`；新增 `bench-macos` job（`if: github.event_name == 'workflow_dispatch'`，同步骤）；顶部注释写明 “macOS runner 不可用时该 job 会被克隆队列取消；默认 push 证据腿只有 ubuntu”。push paths 补 `script/bench_m8_collector.rb`。
  - specs：新增/更新 capability 推导、IO 零值语义、MacCollector ruby pid 累积、unknown keyword/samples 签名、S8 write numeric zero 保持可测等断言；场景/断言集合仍 13/89。

- 本机实测（Windows，Ruby 4.0.0，Crystal 1.22.1，`$env:PATH="C:\msys64\ucrt64\bin;C:\msys64\usr\bin;"+$env:PATH`）：
  - `ruby -c script/bench_m9.rb` => `Syntax OK`；`ruby -c script/bench_m8_collector.rb` => `Syntax OK`。
  - `ruby script/bench_m9.rb --selftest-collector` exit 0（`cpu_user_s/cpu_system_s/cpu_total_s/rss_peak_kb/read_bytes/write_bytes/ruby_process_count` 均 nil，`unmeasured` 7 条，`wall_s` numeric）。
  - `crystal spec spec/m9_bench_collector_spec.cr spec/m9_bench_harness_spec.cr` => `33 examples, 0 failures, 0 errors, 0 pending`（含 task-640 新断言）。
  - `crystal tool format --check src spec` exit 0；`shards build` exit 0（仅既有 `commands_install.cr` `File.executable?` deprecation 2 条）；`ruby script/compat-claims-index --check` => `320 claims, index up to date`；`git diff --check` 空。
  - 一次 `ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-t640` => `assertions: 89 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`（report `.tmp-t640/bench_m9_20261208T193430Z.json`）。

- 父红对照（`git archive 73a869a` 导出到 `.tmp-t640-parent`，仅覆盖新 spec）：
  - `crystal spec spec/m9_bench_collector_spec.cr spec/m9_bench_harness_spec.cr` => `31 examples, 0 failures, 4 errors`（代表原文：`undefined method 'track_ruby_pids' for BenchM9::MacCollector:Class`；`Expected: ["read_bytes","write_bytes"] to include: "cpu_user_s"`；`unknown keyword: :samples (ArgumentError)` at old `declared_expectation`；`red_expectation` expected `"known_gap"` got `"pass"`）。

- CI（push 后首轮等待 + 一次手动 dispatch）：
  - run `48144705269`（push 5d57d13）ubuntu job `147755439391` failure：`script/bench_m8_collector.rb:239:in 'BenchM8::LinuxCollector#run': undefined method 'unavailable_sampling_capabilities' for an instance of BenchM8::LinuxCollector (NoMethodError)`（实例调类方法）；macOS 未跑。已由 `4c66da2` 修复为 `self.class.unavailable_sampling_capabilities`。
  - run `48147080357`（workflow_dispatch, head 4c66da2）ubuntu：`assertions: 67 passed / 15 known_gap / 7 failed / 0 unexpected_pass; unmeasured: 3; overall: FAIL`（`S1/S3/S4/S6/S7.io_read_measured: [0]`、`S2.io_read_measured: [nil]`、`FAIL S7.cpu_measured: {"cpu_user_s"=>[nil],"cpu_system_s"=>[nil],"cpu_total_s"=>[nil]}`、`FAIL S7.rss_measured: [nil]`、`unmeasured cpu_user_s/cpu_system_s/rss_peak_kb: Linux collector missing metric`）。macOS：`assertions: 51 passed / 13 known_gap / 14 failed / 11 unexpected_pass; unmeasured: 2; overall: FAIL`（S6/S6d fixture preparation failed：`Source locally installed gems is ignoring #<Bundler::StubSpecification name=native-two version=1.0.0 platform=ruby> because it is missing extensions` / `Bundler::GemNotFound`；另有 cpu_measured unexpected_pass 因 cpu_total 语义未放开）。根因：read/write 0 被当 capability 但 write 0 在 S8 语义上应为合法测量；采样 capability 仅 observed==0/tree_incomplete 判定遗漏“有样本但最终 nil”；Celerite 扩展目录平台与 RubyGems 不一致。
  - run `48153532119`（push 9861a93）ubuntu：`assertions: 70 passed / 17 known_gap / 0 failed / 2 unexpected_pass; unmeasured: 0; overall: FAIL`（仅 `S8.nochange_write_lower_bound: [0]`、`S8.io_measured: measured` 为 unexpected_pass）。根因：write_bytes==0 仍被声明为 capability，但 S8 两断言在 numeric 0 时本就应 PASS（task-517 规则要求 known_gap 必须真失败）。
  - run `48155853731`（workflow_dispatch, head `45abd7c12bb102e7a42809272c4fa16b013b7e12`）ubuntu job `147794871829` success：`assertions: 73 passed / 16 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`（evaluate PASS）。macOS job `147794871148` failure：`assertions: 72 passed / 15 known_gap / 2 failed / 0 unexpected_pass; unmeasured: 0; overall: FAIL`；失败原文：`FAIL S6d.zero_procs_rpc: [{"seed_exit_code" => 0, "exit_code" => 0, "bridge" => {"procs" => 1, "rpc" => 8}, "ruby_process_count" => 1, "fast_path" => {"hit" => false, "reason" => "record", "lines" => ["fast-path: install miss (record)", "fast-path: install record miss (plan:native-ext:native-two-1.0.0)"]}, "install_root_unchanged" => true, "changed_paths" => []}]`；`FAIL S6d.zero_ruby_processes: [same]`。

- 已追加修复（未在 48155853731 中验证）：`0f5bea5` 将 install fast-path plan evidence 的 native extension marker 查找改为使用记录/事实 ruby platform（`src/celerite/install_fast_path.cr`），对应 macOS `plan:native-ext:native-two-1.0.0` miss 根因；本机 `crystal tool format --check`/`shards build` 通过。该提交已 push，但按任务“最多等一次 CI”限制，本轮未再触发/等待新 run（macOS S6d 仍未由 CI 验证为绿）。

- 未验证/缺口：macOS dispatch run 48155853731 的 S6d 仍红（非 IO/capability 语义，而是 native-extension fast-path 证据平台定位残留）；`0f5bea5` 需后续手动 dispatch 验证。未再跑本地 bench（已用掉一次 `--runs 1`）。Linux cpu/rss/ruby 采样在 CI ubuntu 上对多数场景已 declared known_gap（整体 PASS），但真实采样值仍受窗口/平台限制；macOS 字节计数无能力（已 declared）。
## task-647 场景扩展（S5p/S5s/S5a 与 2.7.2 profile）

- 日期（本地）：2026-12-09（运行于 `Asia/Shanghai`）；git head：`f49d376 fix(m8): cover platform-keyed fast-path plan evidence (task-644)`（本 task 代码落地前的基线）。
- 目标（`docs/roadmap.md:168` 第③句）：在「缓存复用前后的输出、依赖接受性、文件内容与退出码一致」证据上补齐三类场景：plugin/source 的命中/边界，以及 hit-vs-compat 的四项对照；并让 bench 支持 2.7.2 profile 环境。
- 代码变更（仅本 task）：
  - `script/bench_m9.rb`：新增 `S5p`（plugin boundary miss）/`S5s`（source boundary miss）/`S5a`（hit vs compat equivalence），全部登记进 `SCENARIOS` 的 `assertions`（`assertion_matrix_violations` 不会再报 undeclared）。新增 `--bundler-ref VERSION`（默认 `4.0.24`）；新增 `BenchM9.normalize_compat_stdout`、`BenchM9.bundler_ref_env`、`BenchM9.parse_bundler_ref` 纯函数。报告 `host` 段追加 `bundler_ref`。
  - `spec/m9_bench_harness_spec.cr`：矩阵 13→16（顺序 `S1..S5,S5d,S5f,S5l,S5lf,S5p,S5s,S5a,S6,S6d,S7,S8`），新增 3 条 task-647 例（场景登记 / `--bundler-ref` 解析+`--help` 文案 / stdout 归一与 env 映射纯函数）。

### 场景设计与断言

| 场景 | 构造 | 断言（全部登记） | 预期 reason/结果 |
|---|---|---|---|
| S5p plugin boundary miss | 复制 hello app（带 `vendor/cache/hello-1.0.0.gem`），写入本地 `boundary_plugin/`（gemspec files=["plugins.rb","lib/boundary_plugin.rb"]），执行 `bundle plugin install boundary_plugin --path ./boundary_plugin` 产出 `.bundle/plugin/index`；随后默认路径（`CELERITE_FAST_PATH/EVAL_CACHE` 未设，显式 nil + `FAST_PATH_DEBUG=1`）执行一次 `install --local`。 | `S5p.exit_zero`、`S5p.miss_plugin_index`（`fast_path.lines` 含 `plugin-index` / record miss，`hit==false`）、`S5p.no_ruby_hit` + 3 个资源断言 | `fast-path: install miss (plugin-index)`，`fast-path: install record miss (fingerprint-Unknown)`，procs/rpc 不作零断言（边界 miss）。 |
| S5s source boundary miss | 复制 hello app，复制 `src/hello` 为 `hello-src`，Gemfile 改为 `gem "hello", path: "./hello-src"`，删 `Gemfile.lock`；seed install 一次后再默认路径 install 一次并采样。 | `S5s.exit_zero`（seed+measure 均 0）、`S5s.miss_sources`（lines 含 `sources` 或 `record`）、`S5s.no_ruby_hit` + 3 个资源断言 | 实测 reason=`record`（`fast-path: install miss (record)` + `record miss (plan:install-index:hello-1.0.0)`）；path 源不是远程源，`lock_fast_path.cr:212` 的 `sources` 分支只对 remote-only 判否命中，实际在 record 层先停——仍满足“命中 sources 或 record”且与源码事实一致。 |
| S5a hit-vs-compat 四对照 | 同一 plain fixture：fast_path seed（`FAST_PATH=1/EVAL_CACHE=1`）→ 删 `vendor/cache`（见“限制”）→ hit run（fast_path）→ 记录 spec 依赖集与安装树 size:sha256 → compat run（`CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0`）→ 再记录。stdout 归一：剔除 strip 后以 `bridge:`/`fast-path:` 开头或含 `.celerite` 的行。spec 依赖集：`specifications/*.gemspec` 中 `add_runtime_dependency/add_development_dependency` 的 name+requirement。 | `S5a.exit_codes_equal`、`S5a.stdout_equal`（归一后逐字节）、`S5a.spec_deps_equal`、`S5a.tree_equal`（size:sha256 映射）、`S5a.hit_observed`、`S5a.compat_exit_zero` + 3 个资源断言 | hit `fast-path: install hit (digest=...)`；compat exit 0；四项对照相等。 |

为什么 S5p/S5s 不是“hit”：`src/celerite/lock_fast_path.cr:59` `REMOTE_SOURCE_TYPES = %w(Rubygems Metadata)`、`:192` plugin root 非空即 miss `"plugin-index"`、`:212` 非远程源即 miss `"sources"`；`src/celerite/install_fast_path.cr:260-263` plugin hooks 启用且 `.bundle/plugin` 非空时同样 miss `"plugin-index"`。因此 plugin/path/git 的 hit 在架构上不可能，只能验证“边界 miss 且原因码正确”（与 8384a008/093c59a1 备忘一致）。

### `--bundler-ref`（2.7.2 profile）键名与实现

- `src/celerite/profile.cr:11` 真正选择器是 `CELERITE_PROFILE_BUNDLER_VERSION`（`ENV_KEY`，默认 `4.0.24`）。
- `src/celerite/bridge/client.cr:990-1000` 在 spawn bridge 时把 `reference_bundler_version`（=`Profile.bundler_version`）写入子进程 `CELERITE_REFERENCE_BUNDLER_VERSION`，并在 `CELERITE_REFERENCE_BUNDLER_LIB` 非空时透传。只设 `REFERENCE_BUNDLER_VERSION` **不**改变 profile 选择，必须设 `PROFILE_BUNDLER_VERSION`。
- harness 行为：默认（`4.0.24`）不注入任何新 env（字节不变）；`--bundler-ref 2.7.2` 注入 `CELERITE_REFERENCE_BUNDLER_VERSION=2.7.2` + `CELERITE_PROFILE_BUNDLER_VERSION=2.7.2`，并在候选存在时注入 `CELERITE_REFERENCE_BUNDLER_LIB`（优先 `<root>/.upstream-specs/v2.7.2/bundler/lib`，其次本机 `C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-2.7.2/lib`，本机命中后者）。`--help`/`--list-scenarios` 证明参数生效。

### 实测（Windows，本机）

环境：`windows/amd64`，`ruby 4.0.1 (2026-01-13 revision e04267a14b) +PRISM [x64-mingw-ucrt]`，`Crystal 1.19.1`，`git f49d376`；运行前 `PATH` 前置 `C:\msys64\ucrt64\bin;C:\msys64\usr\bin`；collector `win32-process-sampling`（50ms）；`--runs 1`。

1) 默认 `ruby script/bench_m9.rb --runs 1 --artifact-dir .tmp-t647` → **PASS**
- `assertions: 110 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`
- report：`.tmp-t647/bench_m9_20261208T225237Z.json`（host.bundler_ref=`4.0.24`）

| id | n | med_s | cpu_u_s | cpu_s_s | rss_kb | read_B | write_B | verdict | assertions |
|---|---:|---:|---:|---:|---:|---:|---:|---|---|
| S1 | 1 | 1.4404 | 0.234 | 0.453 | 25808 | 354899 | 27 | PASS | 6/6 |
| S2 | 1 | 0.2245 | 0.094 | 0.094 | 18096 | 112873 | 24 | PASS | 7/7 |
| S3 | 1 | 0.9402 | 0.391 | 0.438 | 30556 | 328639 | 6579 | PASS | 7/7 |
| S4 | 1 | 1.2724 | 0.609 | 0.703 | 46568 | 3691831 | 307151 | PASS | 6/6 |
| S5 | 1 | 0.2346 | 0.047 | 0.141 | 17628 | 1006032 | 4868 | PASS | 6/6 |
| S5d | 1 | 0.2389 | 0.156 | 0.156 | 17568 | 1006104 | 4872 | PASS | 5/5 |
| S5f | 1 | 0.2150 | 0.031 | 0.156 | 17620 | 1006104 | 4980 | PASS | 8/8 |
| S5l | 1 | 0.1535 | 0.031 | 0.062 | 16488 | 355146 | 5190 | PASS | 7/7 |
| S5lf | 1 | 0.0812 | 0.031 | 0.062 | 16544 | 355162 | 5237 | PASS | 8/8 |
| S5p | 1 | 1.3558 | 0.625 | 0.625 | 46868 | 3575035 | 301874 | PASS | 6/6 |
| S5s | 1 | 0.5622 | 0.219 | 0.266 | 30232 | 300249 | 4594 | PASS | 6/6 |
| S5a | 1 | 0.2131 | 0.078 | 0.141 | 17500 | 1002008 | 4980 | PASS | 9/9 |
| S6 | 1 | 4.3241 | 1.516 | 2.203 | 253644 | 21059947 | 337551 | PASS | 7/7 |
| S6d | 1 | 0.3426 | 0.141 | 0.109 | 17592 | 1110389 | 4985 | PASS | 7/7 |
| S7 | 1 | 1.3348 | 0.531 | 0.703 | 45428 | 3568048 | 293814 | PASS | 8/8 |
| S8 | 1 | 0.2228 | 0.094 | 0.125 | 17652 | 1022087 | 4868 | PASS | 7/7 |

新场景断言证据（JSON）：
- S5p：`exit_zero [0]`；`miss_plugin_index [{"hit":false,"reason":"plugin-index","lines":["fast-path: install miss (plugin-index)","fast-path: install record miss (fingerprint-Unknown)"]}]`；`no_ruby_hit [false]`。
- S5s：`exit_zero [[0,0]]`；`miss_sources [{"hit":false,"reason":"record","lines":["fast-path: install miss (record)","fast-path: install record miss (plan:install-index:hello-1.0.0)"]}]`；`no_ruby_hit [false]`。
- S5a：`exit_codes_equal [[0,0]]`；`stdout_equal` 两侧均 `"Bundle complete! 1 Gemfile dependency, 1 gem now installed.\nBundled gems are installed into \`./vendor/bundle\`\n"`；`spec_deps_equal [{"hit":[],"compat":[]}]`；`tree_equal` 两侧 5 文件相同（`ruby/4.0.0/.celerite-runtime-manifest.json` 853B、`.celerite-runtime-manifest.lock` 0B、`cache/hello-1.0.0.gem` 4096B、`gems/hello-1.0.0/lib/hello.rb` 66B、`specifications/hello-1.0.0.gemspec` 510B，sha256 一致）；`hit_observed` 含 `fast-path: install hit (digest=cde20549c3f3)`；`compat_exit_zero [0]`。

2) `ruby script/bench_m9.rb --bundler-ref 2.7.2 --runs 1 --artifact-dir .tmp-t647b` → **FAIL（profile 可执行，但非本次改动引入）**
- 参数生效：report `host.bundler_ref="2.7.2"`，`--list-scenarios` 在该参数下仍返回 16 场景（count=16 ids=S1..S8），`--help` 含 `--bundler-ref VERSION` 与默认值说明。
- 总计：`assertions: 102 passed / 0 known_gap / 8 failed / 0 unexpected_pass; unmeasured: 0; overall: FAIL`；report `.tmp-t647b/bench_m9_20261208T230122Z.json`。
- **task-647 新场景在 2.7.2 profile 下仍全绿**：S5p PASS 6/6、S5s PASS 6/6、S5a PASS 9/9。
- 失败均为既有场景（与 task-647 无关；归因为 2.7.2 参考路径下 install fast-path 行为/校验与 4.0.24 profile 不同，需单独裁决，不在本 task 内改断言）：
  - S5d FAIL：`S5d.zero_rpc [{"procs"=>1,"rpc"=>7}]`、`S5d.zero_ruby_processes [1]`（miss reason `app-cache:checksum:hello-1.0.0`，但 install exit 0、root unchanged）。
  - S5f FAIL：`S5f.fast_path_hit`（miss `app-cache:checksum:hello-1.0.0`）、`S5f.zero_rpc [{"procs"=>1,"rpc"=>7}]`、`S5f.zero_ruby_processes [1]`。
  - S6d FAIL：`S6d.zero_procs_rpc`/`S6d.zero_ruby_processes`（bridge procs=1 rpc=7, ruby_process_count=1，miss `app-cache:checksum:native-two-1.0.0`，root unchanged）。
  - S7 FAIL：`S7.checksum_rejected [0]`（2.7.2 profile 下 checksum 损坏路径未按预期拒绝；与 task-647 无关，单独记录）。
- S5（无 fast-path 开关的默认 no-change）在 2.7.2 下 PASS 6/6（1.2691s，procs/rpc 非零是预期）；S5l/S5lf/S8 等亦 PASS。

### 门禁与父红对照

- `crystal spec spec/m9_bench_harness_spec.cr`：19 examples, 0 failures（含 task-647 三例）。
- `crystal tool format --check src spec`：通过（exit 0）。
- `shards build`：exit 0（仅既有 `File.executable?` deprecation warning 两处，非本 task 引入）。
- `ruby script/compat-claims-index --check`：`compat-claims: 320 claims, index up to date`。
- `git diff --check`：task-647 自述「通过（exit 0）」不实——本文件第 990 行行尾残留一个裸 CR（git 视为行尾空白），当时 `git diff --check` 应为 exit 2；task-652 删除该 CR 后，本次提交前实测 exit 0。
- 父红对照（`git archive f49d376` 解出 → 拷入本 task 的 `spec/m9_bench_harness_spec.cr` → `crystal spec spec/m9_bench_harness_spec.cr`）：**19 examples, 12 failures, 1 error, 0 pending**（FAIL：`declares all sixteen scenarios` 计数/顺序不匹配；新增 S5p/S5s/S5a/--bundler-ref/pure-function 例因 f49d376 bench 不支持而红；`contract_report` 的 13/16 矩阵错位亦触发既有红例）。证明新 spec 确实卡住了“缺场景/缺参数”的父基线。

### 限制 / 未验证

- **S5p 不能用 Gemfile `plugin "..."`**：上游 `.upstream-specs/v4.0.24/bundler/lib/bundler/cli/install.rb:41` 每次 install 都 `Plugin.gemfile_install`，`plugin.rb:104-125` 对声明插件执行 `definition.remotely!` 重新解析；Gemfile 含 `plugin "boundary_plugin", path: ...` 时在本机离线源（`127.0.0.1:9`）下 install exit 17（`Could not reach host 127.0.0.1:9`，bridge procs=1 rpc=3）。S5p 改为 `bundle plugin install --path` 造 `.bundle/plugin/index`，再对**不含 plugin 声明**的 Gemfile 做 install，从而稳定触发 `plugin-index` miss；这验证的是“plugin 索引存在 → fast-path 边界 miss + 原因码正确”，而非“Gemfile plugin 声明的 install 路径”。
- **S5s 的 reason 是 `record` 而非 `sources`**：path 源会在 lock_fast_path 的 record 层先 miss（`plan:install-index:hello-1.0.0`），未走到 `:212 sources` 分支；断言按任务允许条件接受 `sources` 或 `record`。
- **S5a spec 依赖集为空集**：fixture `hello` gem 无 `add_*_dependency`，故 `spec_deps_equal` 比较的是 `[] == []`（弱证据）；tree/exit/stdout 三轴是强证据。后续若换有依赖的 fixture 应复核。
- **S5a 需要删 `vendor/cache`**：兼容路径（4.0.24/Bundler 参考实现）在 `vendor/cache` 存在且非 frozen 时会 `cache` 并打印 `Updating files in vendor/cache` / `  * hello-1.0.0.gem`（`commands_install.cr:1215-1225,1733-1760`；上游 install.rb:51-53），而 fast-path hit 只合成 summary 两行，stdout 不可比；故 S5a 在 hit/compat 前删除 vendor/cache，只比较 install 语义产物。
- **2.7.2 profile**：本机可执行且 S5p/S5s/S5a 全绿，但 S5d/S5f/S6d/S7 在 2.7.2 profile 下失败（见上）；这些失败存在于 2.7.2 参考路径行为差异，不由本 task 引入，需单独立项/裁决（尤其 S7.checksum_rejected 在 2.7.2 下返回 0）。
- **未验证**：macOS（IO 计数器按 task-635 仍为 known_gap 设计）、Linux CI、`--runs 5` 长稳；本次只跑 `--runs 1`。

## task-652：S5a 证据补强与 2.7.2 profile 化

### 改动点

- `script/bench_m9.rb`
  - fixture：新增 `hello_dep-1.0.0.gem`（无依赖），`hello` gemspec 增加 `add_runtime_dependency "hello_dep", ">= 0"`，离线索引与 `vendor/cache` 同时放入两个 gem；S5a 依赖轴从 `[] == []` 变为非空集合逐字对照（新增 `S5a.spec_deps_nonempty`）。
  - S5a 三段安装（seed / hit / compat）全部改用默认环境（`default_install_env`，不注入 `CELERITE_FAST_PATH`/`CELERITE_EVAL_CACHE`）；hit 侧新增 `S5a.hit_zero_bridge`，断言 `fast_path.hit == true` 且 `procs == 0 && rpc == 0`。
  - 新增 `S5a.stderr_equal`：删除 `bridge:`、`fast-path:` 前缀行以及含 `.celerite` 的行后逐字比较（规则见 `normalize_compat_stderr` 注释）。
  - 新增 `S5a.lock_unchanged`：seed 安装前、hit 安装后、compat 安装后的 `Gemfile.lock` SHA-256 三者相等。
  - 新增 2.7 profile：`--bundler-ref` 为 `2.7` 或 `2.7.*` 时，把 8 条断言登记为 `known_gap` 并写入固定 reason；`--evaluate` 在 reason 缺失/不匹配或断言意外转绿时失败；默认 profile 行为不变。
- `spec/m9_bench_harness_spec.cr`：`SCENARIOS[:assertions]` 登记 S5a 13 条；新增 2.7 profile 矩阵与 reason 校验用例；`contract_report` 注入 reason。
- `docs/roadmap-evidence/M9-l181-bench.md`：删除第 990 行行尾裸 CR；修正第 980 行门禁自述；新增本节。

### 默认 profile 实测（`ruby script/bench_m9.rb --runs 1`）

- 结论行原文：`assertions: 114 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`
- 报告：`.tmp-t652/bench_m9_20261209T002938Z.json`（`host.bundler_ref = "4.0.24"`）。
- S5a：13/13 PASS（含新增 4 轴）；hit 侧默认 env 命中（`fast-path: install hit (digest=7c0371d0dcad)`），`bridge: procs=0 rpc=0`；compat 侧 `bridge: procs=1 rpc=9`。

### 2.7.2 profile 实测（`ruby script/bench_m9.rb --bundler-ref 2.7.2 --runs 1`）

- 结论行原文：`assertions: 106 passed / 8 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`
- 报告：`.tmp-t652b/bench_m9_20261209T003103Z.json`（`host.bundler_ref = "2.7.2"`）。
- 8 条 known_gap（实测 `pass=false`，reason 原文）：
  - `S5d.zero_rpc`：`2.7 lock has no CHECKSUMS: fast path fails closed by design`
  - `S5d.zero_ruby_processes`：同上
  - `S5f.fast_path_hit`：同上
  - `S5f.zero_rpc`：同上
  - `S5f.zero_ruby_processes`：同上
  - `S6d.zero_procs_rpc`：同上
  - `S6d.zero_ruby_processes`：同上
  - `S7.checksum_rejected`：`2.7 lock has no CHECKSUMS: the tampered archive cannot be rejected`
- S5a 在 2.7.2 下仍 13/13 PASS（`vendor/cache` 已删除，install record 命中；fail-closed 只发生在 app-cache checksum 门槛）。

### S5a 新增四轴实测值

- 依赖集：两侧均为 `["runtime:hello_dep [">= 0".freeze]"]`（非空且逐字相等）。
- stderr（归一化后）SHA-256：两侧均为 `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`（空串）。默认 profile 下 hit/compat 的 stderr 全部是 `bridge:`/`fast-path:` 或含 `.celerite` 的行，归一化后为空——该轴当前只能捕捉「其他」stderr 漂移，属弱证据，如实登记。
- `Gemfile.lock` SHA-256：默认 profile 三者均为 `286b5965a1cf08b37cc899a4c9134df789fe09fcde50b02cc9a63c4d99fe2862`；2.7.2 三者均为 `2485638f41b657543c9283e43ba204ed5eba9f3269fc3f01534957d3e7e95888`。
- tree（`size:sha256`，8 个相对路径）：`hit_tree == compat_tree`。

### 限制 / 未验证

- 未在 Linux CI 与 macOS 实跑；macOS 的 `io_read_measured` 仍为 known_gap（task-635 设计）。
- 仅 `--runs 1`，未做 `--runs 5` 长跑。
- 2.7.2 profile 未在 Linux 复跑；profile 判定仅覆盖 `2.7`/`2.7.*`，其他 2.x 未登记。
- stderr 轴归一化后为空（见上）；lock 轴只覆盖 `Gemfile.lock`，不含 `vendor/cache` 内 gem 字节；tree 轴为 `size:sha256` 摘要，不做文件内容逐字比较。

## task-657（HEAD e9d4adc）bench 契约切片 1：rpc/procs 入表 + macOS unmeasured 归因

目的（设计备忘 memlite `c509a61af066`，对应 `docs/roadmap.md:168④` / L183④）：让 `script/bench_m9.rb` 的报告表与 JSON 逐场景暴露 bridge 的 `rpc`/`procs`，并把 unmeasured 的推导收拢为纯函数 `derive_unmeasured_metrics`。该收拢是**预防性重构**：将来 collector 真提供 IO 指标（且已声明 `capability_unavailable`）时不会误记 `unmeasured`。**本提交未改变 macOS 上的实测行为；父代码不存在所述误记。** 父/子 `MacCollector#run` 的 metrics 哈希都只有 `cpu_total_s` / `rss_peak_kb` / `process_count` / `ruby_process_count` 四键，`read_bytes` / `write_bytes` 在 unmeasured 循环外硬编码为 nil，从未进入 unmeasured 列表。**不改动任何既有实测数字；不伪造 macOS 实测。**

### 代码/契约变更（事实）
- `script/bench_m9.rb`：新增 `BenchM9.derive_unmeasured_metrics(metrics, capabilities, reason:)`（`script/bench_m9.rb:562`，纯函数）；`linux_collector_result`（`:571`）与 `MacCollector#run`（`:702`）均改用该函数，仅当 metric **不在**已声明 capability 集合内且值缺失时才记 `unmeasured`（先按 `capabilities[].metric` 建 declared 集合再筛）。Linux 侧 `mapped` 哈希含 IO 键（`:586-594`），helper 在此实际参与筛选。对 macOS 该改动空转：`MacCollector#run` 传给 helper 的仍是四键哈希（调用点 `:757`），`read_bytes`/`write_bytes` 在循环外硬编码 nil（`:766-767`）；`mac_unavailable_io_capabilities`（`:804`）声明的 `read_bytes`/`write_bytes`/`cpu_user_s`/`cpu_system_s` 在父代码里同样从未落入 `unmeasured`，仍走 `capability_unavailable + known_gap` 语义。
- `resource_values`：每场景追加 `bridge_rpc` / `bridge_procs`（来源：S5/S5d/S5f/S5l/S5lf/S6d 取 `sample["bridge"]`；S5a 取 `sample["fast_path"]`，其本身 merge 了 bridge 统计；S5l 另暴露 `first_lock_bridge_rpc/procs`）。无 bridge 采样的场景元素为 `nil`（JSON 保留字段，值为 `null`/nil 数组元素），**不写 0**。
- `render_table`：新增 `rpc`、`procs` 两列（median；`-` = 该场景无 bridge 度量；S5l 显示 `first/second`）。其余既有列/断言/汇总语义不变。
- 新增 `spec/m9_bench_report_shape_spec.cr`（4 例，确定性，纯 Ruby harness helper）：rpc/procs 列渲染与无 bridge 为 `-`、已声明 capability 不入 unmeasured、未声明缺失仍入 unmeasured、表头/列序与 JSON 字段名一致。

### 父基线对照（新 spec 对 `6aaf7ec` 导出）

把 `spec/m9_bench_report_shape_spec.cr` 拷入 `git archive 6aaf7ec` 的导出目录后运行：**4 examples, 4 failures, 0 errors**。失败类型逐条为：

1. `renders rpc/procs columns ...`：父 `render_table`（`script/bench_m9.rb:2714`）表头为 `id scenario n med_s cpu_u_s cpu_s_s rss_kb read_B write_B verdict assertions`，无 `rpc`/`procs` 列，断言 `out.should contain("rpc")` 失败。
2. `derive_unmeasured_metrics skips ...` 与 3. `derive_unmeasured_metrics reports undeclared ...`：父版无该函数，Ruby 原文 `undefined method 'derive_unmeasured_metrics' for module BenchM9 (NoMethodError)`（2 例）。
4. `table header/column order ...`：表头缺 `rpc`/`procs`，列序数组中含 nil，`has_all` 为 `false`。

父版 `render_table` 存在且可正常调用（失败 1 的表格已完整渲染），**不存在「private `render_table` 的 `NoMethodError`」**；此前若如此描述，该描述不成立。

### 本轮实测（Windows，本机；`--runs 1`，仅一次）

命令：
```
$env:PATH = "C:\msys64\ucrt64\bin;C:\msys64\usr\bin;" + $env:PATH
ruby script/bench_m9.rb --runs 1
```

报告：`.tmp-scratch/bench-m9/bench_m9_20261209T031002Z.json`（gitignored，机器可读副本）。
HEAD（本轮改动提交前基线）：`6aaf7ec0d15807a7380434d6e9ae948a352e397f`（工作树在此基础上加本轮 3 个文件变更后再提交）。

含 `rpc/procs` 的表片段（由 `render_table` 生成，原样粘贴）：

| id | scenario | n | med_s | cpu_u_s | cpu_s_s | rss_kb | read_B | write_B | rpc | procs | verdict | assertions |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| S1 | bundle exec reference | 1 | 0.9000 | 0.406 | 0.484 | 25780 | 493781 | 27 | - | - | PASS | 6/6 |
| S2 | direct runtime adapter | 1 | 0.2148 | 0.062 | 0.125 | 18064 | 114039 | 24 | - | - | PASS | 7/7 |
| S3 | celerite default exec | 1 | 0.6816 | 0.375 | 0.250 | 30672 | 314133 | 6771 | - | - | PASS | 7/7 |
| S4 | cold install | 1 | 1.6304 | 0.719 | 0.859 | 46860 | 3748468 | 321521 | - | - | PASS | 6/6 |
| S5 | no-change install | 1 | 0.2301 | 0.062 | 0.188 | 17512 | 1018703 | 4917 | 0 | 0 | PASS | 6/6 |
| S5d | default-path no-change i | 1 | 0.2279 | 0.016 | 0.141 | 17560 | 1018775 | 4921 | 0 | 0 | PASS | 5/5 |
| S5f | no-change install (expli | 1 | 0.2357 | 0.109 | 0.078 | 17568 | 1018775 | 5029 | 0 | 0 | PASS | 8/8 |
| S5l | default-path no-change l | 1 | 0.1566 | 0.031 | 0.047 | 16536 | 356378 | 5380 | 1/0 | 1/0 | PASS | 7/7 |
| S5lf | no-change lock (explicit | 1 | 0.1129 | 0.047 | 0.016 | 16500 | 356394 | 5427 | 0 | 0 | PASS | 8/8 |
| S5p | plugin boundary miss | 1 | 1.5446 | 0.734 | 0.688 | 47044 | 3625202 | 315528 | - | - | PASS | 6/6 |
| S5s | source boundary miss | 1 | 1.1537 | 0.531 | 0.578 | 43340 | 3668106 | 298116 | - | - | PASS | 6/6 |
| S5a | hit vs compat equivalenc | 1 | 0.2695 | 0.094 | 0.094 | 17516 | 1010583 | 5029 | 0 | 0 | PASS | 13/13 |
| S6 | native extension install | 1 | 3.9924 | 1.375 | 2.125 | 253608 | 21117673 | 337319 | - | - | PASS | 7/7 |
| S6d | default-path no-change n | 1 | 0.2136 | 0.031 | 0.141 | 17528 | 1095198 | 5033 | 0 | 0 | PASS | 7/7 |
| S7 | failure recovery | 1 | 1.7666 | 0.484 | 0.641 | 45932 | 3524889 | 294279 | - | - | PASS | 8/8 |
| S8 | disk writes | 1 | 0.2230 | 0.078 | 0.156 | 17576 | 1018703 | 4917 | - | - | PASS | 7/7 |

汇总（原文）：`assertions: 114 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`。
collector：`win32-process-sampling (Windows: sampled process-tree lower bound at 50 ms; Linux: bench_m8 /proc+cgroup collector; null elsewhere. Missing metrics are null and marked unmeasured.)`。

说明：`rpc/procs` 来自 bench harness 采集到的 bridge 统计（`bridge: procs=... rpc=...` / fast-path / first_lock_bridge）；无 bridge 的场景显示 `-`（不是 0）。S5l 显示 `first/second`（首锁/次锁）median。表格由 `render_table` 生成后粘贴，**未手改任何实测数字**。

### 未验证
- macOS 实机：本机无 macOS；仅以纯函数 `derive_unmeasured_metrics` + 确定性 spec 证明「已声明 capability（read_bytes/write_bytes）不进 unmeasured、未声明缺失仍进 unmeasured」的逻辑，未在 macOS runner 上实跑。spec 第 2 例（`derive_unmeasured_metrics skips metrics declared as capability gaps`）喂的是合成 metrics 哈希，只证 helper 本身，**不覆盖 `MacCollector` 的接入路径**：父/子 `MacCollector#run` 传给 helper 的哈希都不含 `read_bytes`/`write_bytes` 键。
- CI 上的 macOS leg / workflow：本轮未改 `.github/workflows/m9-bench.yml`，未触发也未观察 CI macOS 执行结果。
- 未跑全量 spec；仅跑 `spec/m9_bench_report_shape_spec.cr` + 上述门禁 + 单次 `--runs 1` bench。

行尾：本提交顺带把该证据文件行尾统一为 LF，原因是历史混用导致 `git diff --check` 在范围模式报错（`e9d4adc` 的 blob 为 1089 行 LF + `:1090` 一行 CRLF，尾随 CR 使 `git diff --check 6aaf7ec..e9d4adc` 报 `trailing whitespace`，exit 2）；统一后 `git diff --check e9d4adc..HEAD` 与 `git diff --check HEAD` 均为空。


## task-664（父 b7e3786）修 bench 采集的诚实性缺陷与证据表达

目的（设计备忘 memlite `95600b7e5602`，档 A1；对应 `docs/roadmap.md:168④` / `:183④`）：让 `script/bench_m9.rb` 在采集**完全失败**时不再伪造 0.0 CPU、不再把采集失败说成产品回归，并让 macOS 证据在表里可见、让必需指标可被门禁。只做 A1：不加 `/usr/bin/time -l`（A2/A2'），不改 I/O 块计数。

### 前因（逐项缺陷，均为父代码事实）

1. **CPU 假零**：`MacCollector#run`（父 `script/bench_m9.rb:702`）`cpu_s = 0.0`（父 `:707`），指标哈希无条件写 `"cpu_total_s" => cpu_s`（父 `:745`）；一次 ps 也没见到 root/子树时仍返回 Numeric 0.0，`resource_assertions` 的 `cpu_measured`（父 `:1672`）看到 `all? Numeric` 便 pass → 采集失败伪装成产品正常。
2. **失败与回归不分**：报告里没有任何「采集失败」字段，`--evaluate` 只能落到 assertion 语义；注入 ps 失败会被读成产品回归，且没有任何路径显式 fail。
3. **coverage 错标**：`build_report` 的 `host.collector_coverage` 硬编码「Windows…; Linux…; null elsewhere」（父 `:2721`），macOS 报告自称 null，与 `MacCollector` 自报的 coverage 矛盾。
4. **表无 total CPU**：`render_table`（父 `:2765-2832`）只显示 `cpu_u_s`/`cpu_s_s`；macOS 这两列必然 `unmeasured`，`cpu_total_s` 有值却无处显示。
5. **无 required-measured 门禁**：`run_cli` 只有 `--evaluate`，无法把「某指标在所有场景中一个 Numeric 样本都没有」变成非零退出。
6. **harness spec 漂移**：`spec/m9_bench_harness_spec.cr` 的 `known_gap_id?` 仍按「darwin-only 的 io_read_measured gap」建模，而 task-637（`73a869a`）后 Linux 也是 known_gap → 断言矩阵预期与实际不符。

### 行为（代码锚点，均为本提交工作树行号）

- `script/bench_m9.rb:705` 新增 `BenchM9::MacCollector.window_saw_root?(snapshots)`；`:712-732` 新增 `window_metrics(snapshots)`：纯函数聚合注入的 ps 快照窗口，**从未见到 root** 时 `cpu_total_s => nil`、`rss_peak_kb => nil`、`process_count => nil`，并回传 `root_seen`。`MacCollector#run`（`:734`）改为收集 `snapshots`（`:765`）后一次聚合；`root_seen == false` 时额外声明 `cpu_total_s`/`rss_peak_kb` 为 `capability_unavailable`（reason `macOS ps sampler never observed the root process tree`）。
- `script/bench_m9.rb:787-790`：样本新增 `"collector_status" => "ok"|"failed"`、`"collector_failed" => !root_seen`、`"root_seen"`、`"coverage"`。`sample_process_tree`（`:809`）同时回传匹配行数 `rows`，与「见到 root」区分。
- `script/bench_m9.rb:1154` 新增 `BenchM9.collector_failure_detail(sample)`（取样本 unmeasured 里的真实 reason）；`contract_violations`（`:1187-1211`）对 `collector_failed` 样本产出独立违规文本 `"collector failed: <scenario>: <reason>"`，不借用 `assertion failed`。
- `script/bench_m9.rb:2844-2845`：`build_report` 的 `host.collector_coverage` 改取 collector 自报值（无自报时按 collector 名映射，`null elsewhere` 删除），并新增 `host.collector_status`；报告顶层 `collector_failures` 记录失败场景与原因（`:2823`）。
- `script/bench_m9.rb:2909-2915`：`render_table` 在 `cpu_user_s`/`cpu_system_s` 均缺失时回落显示 `cpu_total_s`（`T%.3f` / `(total)`）；`:2960` 在 collector 行追加 `[collector failed]`；`:2955` 前逐条打印采集失败行。Windows/Linux 两列均有值时输出不变。
- `script/bench_m9.rb:3067-3080` 新增 `BenchM9.missing_required_metrics(report, required_metrics)`；`:3087` 选项默认 `require_measured: []`（不加参数行为不变）；`:3101` 新增 `--require-measured <csv>`；`:3111-3116` 在 `--evaluate` 后若有指标在全部场景中无一个 Numeric 样本，`warn` 缺失指标名并返回 1；`:3145` 该选项不传给 `Runner`。
- `spec/m9_bench_harness_spec.cr`：`known_gap_id?`/`expected_expectation` 改按 `darwin? || linux?`（`io_read_known_gap?`）推导，与 task-637 后 Linux 同为 known_gap 的矩阵对齐；新增 `:580`（collector_failed 报告 → evaluate FAIL 且文本含 `collector failed`）、`:599`（`--require-measured cpu_total_s` 全 nil → exit 1，stderr 含指标名）、`:607`（至少一个 Numeric 样本 → PASS）。
- `spec/m9_bench_collector_spec.cr`：新增 `:387`（空快照窗口 → `window_metrics` 的 cpu/rss/process_count 全 nil、`root_seen=false`，绝无 0.0）、`:401`（见到 root → cpu 0.50 / rss 2048 / process_count 2 / ruby 1）、`:421`（`build_report` 的 coverage 取自 collector，含 `ps process tree`，不含 `null elsewhere`）、`:440`（`missing_required_metrics` 判定真报告 pass、全置 nil 的 fail）、`:461`（`render_table` 回落列 `T0.125` / `(total)`）。

### 门禁（原文，本机 Windows）

- `ruby script/bench_m9.rb --runs 1`：`assertions: 114 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`；collector 行：`collector: win32-process-sampling (sampled process tree lower bound at 50 ms; short-lived processes may be missed; IO counters cover the sampled tree)`；报告 `.tmp-scratch/bench-m9/bench_m9_20261209T054955Z.json`（gitignored，HEAD `b7e3786` 工作树）。
- 断言总数仍为 114、unmeasured 0：新增 spec 只测纯函数/CLI，不新增场景断言，故数字不变。
- `ruby script/bench_m9.rb --selftest-collector`：exit 0（7 个指标全 nil、`unmeasured` 7 条）。
- `ruby -c script/bench_m9.rb`：`Syntax OK`。
- `crystal spec spec/m9_bench_collector_spec.cr spec/m9_bench_harness_spec.cr spec/m9_bench_report_shape_spec.cr`：`50 examples, 0 failures, 0 errors, 0 pending`。
- `crystal tool format --check src spec`：exit 0；`shards build`：exit 0（仅既有 2 条 `File.executable?` deprecation warning）；`ruby script/compat-claims-index --check`：`compat-claims: 320 claims, index up to date`（exit 0）；`git diff --check HEAD`：空（exit 0）。

### 红/绿

父 `b7e3786` 的 `script/bench_m9.rb` + 本提交新 spec（`git stash push -- script/bench_m9.rb` 后跑，收起后 `git stash pop` 复原）：**`50 examples, 7 failures, 0 errors, 0 pending`**（exit 1），失败原文摘要：

1. `spec/m9_bench_collector_spec.cr:387` — `undefined method 'window_metrics' for class BenchM9::MacCollector (NoMethodError)`。
2. `spec/m9_bench_collector_spec.cr:401` — 同上（父代码无窗口聚合入口）。
3. `spec/m9_bench_collector_spec.cr:421` — coverage 仍为 `"Windows: ...; null elsewhere. ..."`，不含 `ps process tree`。
4. `spec/m9_bench_collector_spec.cr:440` — `undefined method 'missing_required_metrics' for module BenchM9`。
5. `spec/m9_bench_collector_spec.cr:461` — 父表无 total 列，`has_total` 为 false。
6. `spec/m9_bench_harness_spec.cr:580` — 含 `collector_failed: true` 的报告在父 `--evaluate` 下仍 exit 0。
7. `spec/m9_bench_harness_spec.cr:599` — 父 CLI 不识别 `--require-measured`，缺失指标仍 exit 0。

子（本提交工作树）同一命令：`50 examples, 0 failures`。

### 未验证

- macOS 实机：本机无 macOS。`MacCollector#run` 的失败分支（ps 从未见到 root）、`window_metrics` 的 nil 语义、coverage 透传均由纯函数 spec（`:387`/`:401`/`:421`）覆盖；**未在 macOS runner 上实跑 `--runs 1`**，故 macOS 报告的 `collector_status`/`collector_failed` 无实机证据。
- CI：未改 `.github/workflows/m9-bench.yml`，未触发也未观察 macOS/Linux leg；`--require-measured` 也**未**接入 workflow（本任务只加 CLI 门禁，默认不启用）。
- A2/A2'（`/usr/bin/time -l`、I/O 块计数、macOS runner）未做，为本备忘的后续档。
- 未跑全量 `crystal spec`；只跑上述 3 个 spec + 列出的门禁 + 单次 `--runs 1`。

## task-666 性能门禁

### 为何需要门禁

- `docs/roadmap.md:183` 原文：「验收：常规 `.gem` 安装只需要一次元数据读取；原生扩展仍由真实 Ruby 工具链构建；目标 fixture 的 Ruby 应用无需完整 Bundler 即可加载，且安装文件内容/权限、运行结果和失败清理与参考一致。任何性能下降或兼容回归均阻止合入。」既有 `--evaluate` 只验契约与断言矩阵，不比较性能；无相对基线对照时「性能下降阻止合入」不可执行。本任务把该句落成 `--gate`：同机同配置下，任一硬规则违规即 exit 1。
- 实现于 `script/bench_m9.rb`（`BenchM9.gate_rule_results` 及 5 个 `gate_*_rule` 规则构造器、`run_gate`；常量 `DEFAULT_GATE_WALL_TOLERANCE = 1.15`、`DEFAULT_GATE_RSS_TOLERANCE = 1.25`、`DEFAULT_GATE_IO_TOLERANCE = 1.25`）。默认不启用：不带 `--gate` 时与父 `e09a734` 行为/输出逐字节一致（确定性面实测见下）。

### 五条规则与默认阈值（均为相对值，无绝对秒数）

1. `contract`：当前报告 `contract.satisfied == true`，且 `failed`/`known_gap` 计数不高于基线（新增 known_gap 也算退化）；新增反例名按 `scenario.id` 打印差异。
2. `no_change`：同一 run 内无变化路径不得慢于参考路径——`S5d.wall_s <= S4.wall_s`、`S5l.wall_s <= S1.wall_s`（比值 > 1.0 即失败，无额外容差）。
3. `wall`：各场景 wall 中位 `<= baseline * 1.15`（`--gate-wall-tolerance`，默认 1.15）。
4. `resources`：`rss_peak_kb`、`read_bytes`、`write_bytes` 相对基线默认 `<= baseline * 1.25`（`--gate-rss-tolerance`/`--gate-io-tolerance`）；某场景指标为 nil 时，若已在报告 `unmeasured`/`capabilities` 中声明为平台 capability 则跳过并在输出中列出 `S<id>.<metric>`，否则按失败 closed（fail-closed）。
5. `coverage`：基线中的场景在新报告中缺失即失败；新报告多出的场景仅警告。

- 输出：每条规则一行 `gate <rule>: PASS|FAIL <detail>`，末行 `gate: PASS|FAIL (<n> violations)`；exit 1 当且仅当有违规。`--gate` 可与 `--evaluate` 并存：先 evaluate 后 gate，任一失败 exit 1；也可与 `--runs`/`--artifact-dir` 组合（用本次 run 的报告做被测对象）。

### 基线来源与 sha256

- `docs/roadmap-evidence/bench/m9-gate-baseline.json` 由真实采集生成，未手工编造数字：2026-12-09 15:04（UTC 07:04）本机 Windows（`x64-mingw-ucrt`，Ruby 4.0.6）执行 `ruby script/bench_m9.rb --runs 3`，报告 `.tmp-scratch/bench-m9/bench_m9_20261209T070424Z.json`（263405 B），随后原样复制。`host.git_head=e09a734adf988fd0643eb0fd2c6669dc53e31bba`、`host.runs=3`、16 场景、114 passed / 0 known_gap / 0 failed / 0 unexpected_pass / unmeasured 0。
- 采集命令原文：`$env:PATH="C:\msys64\ucrt64\bin;C:\msys64\usr\bin;"+$env:PATH; ruby script/bench_m9.rb --runs 3`。
- 文件 SHA-256：`D7767EA7CE10DD4DE80194CE0E0477783E16E1EE2FC1D8F003D4CFCAFC22B7C3`（2026-12-09 15:26 复算一致）。

### 假绿反例（均须拒绝）

- 阈值过宽：把 `--gate-wall-tolerance` 放到 1.8 会把本机 run-to-run 噪声（见未验证项，下同）全部放行、掩盖真实退化；默认 1.15 是可配置上限而非「放宽到总过」。验收附例：`ruby script/bench_m9.rb --runs 1 --gate docs/roadmap-evidence/bench/m9-gate-baseline.json --gate-wall-tolerance 1.8 --gate-rss-tolerance 1.8 --gate-io-tolerance 1.8` 得 `gate: PASS (0 violations)`（max S5lf 1.113x），这正是宽阈值假绿的演示，不得作默认。
- 把 unmeasured 当 pass：规则 4 的 nil 指标仅在报告已声明 capability 时才跳过；spec 用例 6 验跳过并列出、用例 7 验未声明的 nil 直接 FAIL（fail-closed），杜绝「测不到就当合格」。
- 拿旧环境基线比：历史 `m9-l181-20261208.json` 基线 `host.git_head=1abdf7a`、仅 12 场景、`collector_coverage` 旧口径；用它作基线时缺失/多余场景与采集口径都不齐。本门禁只用同机同次工具链（`host.git_head`/平台/collector 写入报告供人肉眼比对），**代码不自动判定跨机/跨版本可比**——拿旧基线比是操作错误，须以本节新基线为准。

### 门禁（原文，本机 Windows）

- `ruby -c script/bench_m9.rb`：`Syntax OK`（exit 0）。
- `ruby script/bench_m9.rb --runs 1`：`assertions: 114 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`，exit 0（断言仍 114，新增 spec 不新增场景断言）。
- 基线自检 `ruby script/bench_m9.rb --evaluate docs/roadmap-evidence/bench/m9-gate-baseline.json --gate docs/roadmap-evidence/bench/m9-gate-baseline.json`：`evaluate: PASS` 后五规则全 PASS，末行 `gate: PASS (0 violations)`，exit 0。
- 反例（基线 S1 wall 中位 0.9767 改半为 0.4883，存 `C:\Temp\t666\baseline-halved.json`）`--evaluate 基线 --gate 反例基线`：`gate wall: FAIL S1 0.9767s vs baseline 0.4883s (2.000x > 1.15x)`，末行 `gate: FAIL (1 violations)`，exit 1。
- 无 `--gate` 时确定性面与父 `e09a734` 逐字节一致（父脚本以原始字节抽出置 `C:\Temp\t666\oldscript\`，同 `bench_m8_collector.rb` 于 `e09a734` 同样抽出，须为 git 原始字节而非 PowerShell 文本管线重编码，否则 UTF-8 BOM/编码标记错误）：`--list-scenarios` 同传，SHA-256 `08EE3DEDC44A86228DE2D8623B786372675827BC0FB0310E5B95061DB81240B9`；`--evaluate <同一报告>` 同传，SHA-256 `591846F22A62243004DF96B9702500F62DEA913377C90D9CD106DB10D49D1A18`。live `--runs 1` 的 stdout 本身含实测耗时与报告时间戳，跨 run 不可能逐字节相同，故以 evaluate/list 两面替代证明「无 --gate 时行为未变」。

### 红/绿

- 父 `e09a734` 的 `script/bench_m9.rb` + 本提交新 spec（单测里调 `BenchM9.gate_rule_results`）：`7 examples, 7 failures, 0 errors, 0 pending`，失败原文主句 `-e:55:in '<main>': undefined method 'gate_rule_results' for module BenchM9 (NoMethodError)`（父代码无该入口，7 例全红）。
- 子（本提交工作树）：`7 examples, 0 failures, 0 errors, 0 pending`。
- 同跑既有陈 spec 三文件：`50 examples, 0 failures, 0 errors, 0 pending`（断言数不变）。

### 未验证 / 现状

- **`--gate` 未接入 CI**：`.github/workflows/m9-bench.yml` 未改（写回范围外），`--gate` 仅 CLI；CI 中是否启用、用什么基线与机器，待后续任务。
- **单次 run 对 1.15 的噪声**：本机（Windows、宿主机另见重负载 `node`/`ruby` 进程）同一 run-to-run 间 S5/S5d/S5f/S5lf/S6d/S7/S8 轮流出现 1.19–2.99 的比值漂移；多次 `ruby script/bench_m9.rb --runs 1 --gate docs/roadmap-evidence/bench/m9-gate-baseline.json` 在默认 1.15 下为 `gate: FAIL`（如 `gate wall: FAIL S6d 0.4000s vs baseline 0.2247s (1.780x > 1.15x)`，1 violation）。这未被掩盖：基线取 3 次中位收窄噪声、默认容差按设计 1.15；单次 run 判门在本机不可靠，须以 `--runs 3`（乃至重复采集取中位）或在 CI 专用机上判读。`-tail` 反例与三文件 spec 均在无噪声的确定性面验证通过。
- 跨平台/跨 collectorr 口径：基线仅本机 Windows（`win32-process-sampling`）；Linux/macOS 报告结构不同，门禁的平台匹配为人工比对（`host.git_head`、platform、collector 三项写在报告/SHA-256 中供核对），代码不强制（设计备忘的 `min-runs 3` 条款未实现为硬校验，仅以默认采集方式落实，记为未验证项）。
- 未跑全量 `crystal spec`；跑了门禁 spec + 既有 3 个 bench spec + 上述门禁 + 单次 `--runs 1`（另含 3 次 `--runs 1 --gate` 默认容差失败记录与 1 次宽容差演示）。

## task-676

- 首跑（task-676 第 1 次实跑，`ruby script/bench_m9.rb --runs 1`，56.15s，日志 `C:\Temp\t678-bench.log`，JSON `.tmp-scratch/bench-m9/bench_m9_20261209T110139Z.json`）：整体 121 passed / 1 failed，S6d 14/15，唯一失败 `S6d.stdout_equal`。失败原文 detail 中 hit stdout 为 `Bundle complete! 1 Gemfile dependency, 1 gem now installed.\nBundled gems are installed into ./vendor/bundle`，compat stdout 多出首两行 `Updating files in vendor/cache\n  * native-two-1.0.0.gem`；根因是 seed 之后 compat 路径重新填充 `vendor/cache` 并打印上游缓存刷新行，而 hit 路径不打印，场景两侧缓存状态不一致。
- 修法（镜像 task-647/`run_s5_compat` 口径，不放宽归一化）：`BenchM9.normalize_compat_stdout`（`script/bench_m9.rb:1024-1029`）按 task-647 注释保留真实输出差异，未改；断言集合未改。在 `run_s6d` 中 `seed` 后 `seed_lock` 捕获之后、`before` 快照之前插入 `FileUtils.rm_rf(File.join(dir, "vendor", "cache"))`，顺序与 `run_s5_compat` 的 seed → seed_lock → rm_rf vendor/cache → 测量一致，使 hit 与 compat 面对同一缓存状态；该上游缓存刷新行为属 S5 主题，不是本场景要比的缓存结果。`run_s6d` 的 task-676 注释写明镜像 task-647/`run_s5_compat` 口径的原因。
- 复跑（task-676 第 2 次实跑，仅 1 次，`ruby script/bench_m9.rb --runs 1 *> C:\Temp\t679-bench.log`，JSON `.tmp-scratch/bench-m9/bench_m9_20261209T110656Z.json`）：exit 0；整体 `122 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`；S6d 15/15 PASS。S6d 逐条关键数字以复跑 JSON 为准：`hit=true`、digest `d734216cd66b`、`bridge procs=0 rpc=0`、`ruby_process_count=0`、seed/hit/compat 三 lock sha 皆 `e201fddbe0e9da6bb7ca1b5ba5ddaeb309ebeaefd30c8f8b0005456e5e0efb28`、`tree_diff=[]`、`hit_spec_deps=[]`、`compat_spec_deps=[]`、install tree digest before/after 皆 `41e4fdabde20ea94a3ba56e49eb67f22881ddcd5b26227aaea608804e77f979b`、`changed_paths=[]`；wall `0.23334050038829446` s（表中位 0.2333s）、cpu user `0.078125` s、cpu system `0.171875` s、rss_peak `17444` KiB、read_bytes `1091102`、write_bytes `5033`。
- 门禁（本机 Windows，crystal 前置 `$env:PATH = "C:\msys64\ucrt64\bin;C:\msys64\usr\bin;" + $env:PATH`）：`ruby -c script/bench_m9.rb` 为 `Syntax OK`；`crystal spec spec/m9_bench_harness_spec.cr spec/m9_bench_gate_spec.cr` 为 `36 examples, 0 failures, 0 errors, 0 pending`；`crystal tool format --check src spec` exit 0；`ruby script/compat-claims-index --check` 为 `320 claims, index up to date`；`git diff --check` 空。
- Caveats：本节只补 L168 第 ③ 项在 native 扩展无变化安装命中后 hit 与 compat 的 parity 证据（exit code、归一化 stdout/stderr、spec deps、install-tree size:sha256、Gemfile.lock SHA-256 一致），不宣称 L168/L183 通过；平台限本机 Windows（`x64-mingw-ucrt`，Ruby 4.0.6，collector `win32-process-sampling`）；`--runs 1` 非性能声明，性能数字仅为本次单次采样记录。

## task-681

**背景**：`docs/roadmap.md:168` 第三句要求「缓存复用前后输出、依赖、文件内容与退出码一致」。task-676 已补 native（S6d）命中后 parity，但 plugin/source 两个结构边界场景（S5p/S5s）此前只证明「命中结构上不可能 + 正确 miss」，未比对 miss 与兼容路径的结果是否一致，属 L168 ③ 缺口。

**改法**（`script/bench_m9.rb`、`spec/m9_bench_harness_spec.cr`）：
- S5p（`run_s5_plugin_boundary`）：plugin install 后新增默认环境 seed install，记 `seed_lock`，再 `rm_rf vendor/cache`（镜像 task-647 `run_s5_compat` 与 task-676 `run_s6d` 的既定口径，使 measured 与 compat 面对同一前置状态），随后 measured（默认环境，仍结构化 miss：`fast-path: install miss (plugin-index)`）与 compat（`CELERITE_FAST_PATH=0 CELERITE_EVAL_CACHE=0`，同目录）比对。
- S5s（`run_s5_source_boundary`）：在既有 seed 之后同样记 `seed_lock`、删 `vendor/cache`，再跑 measured（`fast-path: install miss (record)`）与 compat。
- 两场景各新增 7 条断言：`exit_codes_equal`、`stdout_equal`、`stderr_equal`、`spec_deps_equal`、`tree_equal`、`lock_unchanged`、`compat_exit_zero`（归一化沿用既有 `BenchM9.normalize_compat_stdout`/`normalize_compat_stderr`，未放宽）。S5p/S5s 断言 7→13 条，`spec/m9_bench_harness_spec.cr` 两处期望表同步。
- 不改 `normalize_compat_stdout`/`normalize_compat_stderr`、不删既有断言；不改产品代码、claims、workflow。

**实跑**（Windows x64-mingw-ucrt，Ruby 4.0.6 +PRISM，Crystal 1.22.1，`--runs 1`）：exit 0，`136 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`（原 122 + 2×7）。JSON `.tmp-scratch/bench-m9/bench_m9_20261209T113404Z.json`。
- S5p：13/13 PASS。`hit=false`，miss 原文 `fast-path: install miss (plugin-index)` + `fast-path: install record miss (fingerprint-Unknown)`；plugin/seed/measured/compat exit `0/0/0/0`；三 lock sha 同 `286b5965a1cf08b37cc899a4c9134df789fe09fcde50b02cc9a63c4d99fe2862`；`tree_diff=[]`；`hit_spec_deps==compat_spec_deps==["runtime:hello_dep [">= 0".freeze]"]`；归一化 stdout 两侧均为 `Bundle complete! 1 Gemfile dependency, 2 gems now installed.` + `Bundled gems are installed into `./vendor/bundle``；stderr 两侧相同。
- S5s：13/13 PASS。`hit=false`，miss 原文 `fast-path: install miss (record)` + `fast-path: install record miss (plan:install-index:hello-1.0.0)`；seed/measured/compat exit `0/0/0`；三 lock sha 同 `ba57750df548ad977c111ee98336375f0dac9e1940bd3785b71a8d608a77ec76`；`tree_diff=[]`；`hit_spec_deps==compat_spec_deps==[]`；归一化 stdout/stderr 两侧相同。

**门禁**：`ruby -c script/bench_m9.rb` = `Syntax OK`；`crystal spec spec/m9_bench_harness_spec.cr spec/m9_bench_gate_spec.cr spec/m9_bench_collector_spec.cr` = `58 examples, 0 failures, 0 errors, 0 pending`；`crystal tool format --check src spec` exit 0；`ruby script/compat-claims-index --check` = `320 claims, index up to date`；`git diff --check` 空。

**Caveats**：
- 只证明 L168 ③ 的 plugin/source 边界口径（miss 与 compat 的 exit/stdout/stderr/spec deps/树内容/lock 一致）；③ 仍缺命中后「组合」场景（plugin+hit、source+hit 同时出现不成立，结构上不可构造）、跨 ABI、Ruby 2.7.2 覆盖。
- S5s 的 `spec_deps` 双侧为空 `[]`（path 源安装无 installed-spec 依赖），该轴为空真比对；S5p 的 `spec_deps` 非空，为实质比对。
- 平台仅 Windows `x64-mingw-ucrt` + Ruby 4.0.6 + collector `win32-process-sampling`；`--runs 1`，数字不构成性能声明，也未跨次比较绝对值（site 见 task-676 caveat B）。
- 不宣称 L168/L183 通过，`docs/roadmap.md:168`/`:183` 状态未改。

## task-688（2.7.2 profile 复跑，HEAD 46bde44）

**命令与退出**：本机 Windows（`x64-mingw-ucrt`，Ruby 4.0.6，collector `win32-process-sampling`）执行 `$env:PATH = "C:\msys64\ucrt64\bin;C:\msys64\usr\bin;" + $env:PATH; ruby script/bench_m9.rb --runs 1 --bundler-ref 2.7.2`，完整跑完（实测 59.65s），退出码 `1`，整体计数原文：`128 passed / 6 known_gap / 0 failed / 2 unexpected_pass; unmeasured: 0; overall: FAIL`（合计 136）。报告 JSON 为 `.tmp-scratch/bench-m9/bench_m9_20261209T125829Z.json`，其 `host` 字段为 `platform=x64-mingw-ucrt`、`ruby=4.0.6`、`runs=1`、`bundler_ref=2.7.2`、`git_head=46bde44562ab2d30f70a0c16877b324cc25e6852`、`collector=win32-process-sampling`；日志存 `C:\Temp\t688-bench.log`。2.7.2 lib 路径 `C:/Ruby40-x64/lib/ruby/gems/4.0.0/gems/bundler-2.7.2/lib` 跑前核实存在，未因缺 lib 失败。本轮只取证，产品代码与装具零改动。

### (a) 声明 known_gap 是否齐：否（6/8 如声明，2 条实际通过）

`script/bench_m9.rb:1081-1084` 的 2.7 profile 声明 8 条 known_gap。本次实际出现 6 条，detail 原文如下：

- `S5d.zero_rpc`: `[{"procs" => 1, "rpc" => 9}]`
- `S5d.zero_ruby_processes`: `[1]`
- `S5f.fast_path_hit`: `[["fast-path: install miss (app-cache:checksum:hello-1.0.0)", "fast-path: install record (digest=1aca4b16984d nonce=8a2aa512)"]]`
- `S5f.zero_rpc`: `[{"procs" => 1, "rpc" => 9}]`
- `S5f.zero_ruby_processes`: `[1]`
- `S7.checksum_rejected`: `[0]`

未如声明成为 known_gap 的 2 条为 `S6d.zero_procs_rpc`、`S6d.zero_ruby_processes`：两者实际满足通过条件（procs=0、rpc=0、ruby_process_count=0、hit=true），在报告中记为 unexpected_pass（见 (b)）。因此声明的 8 条没有全部按 known_gap 出现；此为本次单次实测与 profile 声明的不一致，仅记录实测，不推断根因，跨次稳定性未验证。

### (b) 超出声明的 FAIL 与 unexpected_pass

- FAIL 断言：无。`failed=0`，超出声明的 FAIL 清单为空，退出码 1 与 overall FAIL 不是由 FAIL 断言驱动。
- unexpected_pass：2 条，均属已声明的 S6d zero-* 项但实际通过，逐条原文如下：
  - `S6d.zero_procs_rpc`: `[{"seed_exit_code" => 0, "exit_code" => 0, "compat_exit_code" => 0, "bridge" => {"procs" => 0, "rpc" => 0}, "ruby_process_count" => 0, "fast_path" => {"hit" => true, "reason" => nil, "lines" => ["fast-path: install hit (digest=73c6c8891162)", "fast-path: install record (digest=73c6c8891162 nonce=10b5fa10)"]}, "install_root_unchanged" => true, "changed_paths" => []}]`（场景 S6d）
  - `S6d.zero_ruby_processes`: `[{"seed_exit_code" => 0, "exit_code" => 0, "compat_exit_code" => 0, "bridge" => {"procs" => 0, "rpc" => 0}, "ruby_process_count" => 0, "fast_path" => {"hit" => true, "reason" => nil, "lines" => ["fast-path: install hit (digest=73c6c8891162)", "fast-path: install record (digest=73c6c8891162 nonce=10b5fa10)"]}, "install_root_unchanged" => true, "changed_paths" => []}]`（场景 S6d）

### (c) parity 轴在 2.7.2 下的实际结果（JSON 样本字段）

四个场景的 parity 断言（exit/stdout/stderr/spec_deps/tree/lock）在本次 2.7.2 profile 下全部通过；计数为 passed 的部分。S6d 场景 verdict 为 FAIL 仅因上述 2 条 unexpected_pass，其 parity 断言本身通过且 `failed=0`。

- S5a（13/13 PASS，hit 场景）：`exit_codes_equal` 为 `[[0, 0]]`；`stdout_equal` 两侧同为 `"Bundle complete! 1 Gemfile dependency, 3 gems now installed.\nBundled gems are installed into `./vendor/bundle`\n"`；`stderr_equal` 两侧同为 `""`；`spec_deps_equal` 两侧同为 `["runtime:hello_dep [\">= 0\".freeze]"]`（且 `spec_deps_nonempty` 通过）；`tree_equal` 两侧 map 完全相同（8 项 size:sha256 一致，如 manifest `1268:3e23a56b6a43a5537c3e3dc9797463d6fb7b67bff8b1fda91dd4ec7ce643cd18`、`gems/hello-1.0.0/lib/hello.rb` 为 `66:21fe651d82e0a8e60a6e050d23c251670b3f2c2daa809845b7c2bf42e106ad04`）；`lock_unchanged` 三个 SHA-256 同为 `2485638f41b657543c9283e43ba204ed5eba9f3269fc3f01534957d3e7e95888`；`hit_observed` 为 `hit=true`、digest `dbd36521d028`、procs=0、rpc=0。
- S5p（13/13 PASS，measured 为 plugin-index miss）：`hit_exit=0`、`compat_exit=0`；`hit_stdout` 与 `compat_stdout` 同为 `"Bundle complete! 1 Gemfile dependency, 3 gems now installed.\nBundled gems are installed into `./vendor/bundle`\n"`；`hit_stderr=""`、`compat_stderr=""`；`tree_diff=[]`；`hit_spec_deps==compat_spec_deps==["runtime:hello_dep [\">= 0\".freeze]"]`；`seed_lock`、`hit_lock`、`compat_lock` 同为 `2485638f41b657543c9283e43ba204ed5eba9f3269fc3f01534957d3e7e95888`。
- S5s（13/13 PASS，measured 为 record miss）：`hit_exit=0`、`compat_exit=0`；两侧 stdout 同为 `"Bundle complete! 1 Gemfile dependency, 3 gems now installed.\nBundled gems are installed into `./vendor/bundle`\n"`、stderr 同为 `""`；`tree_diff=[]`；`hit_spec_deps==compat_spec_deps==[]`（双侧为空，该轴为空真比对）；`seed_lock`、`hit_lock`、`compat_lock` 同为 `4d2c23746b572a1a650d44879d611f97da6e258f4745980838359b302e64c594`。
- S6d（parity 通过，场景因 unexpected_pass 记 FAIL）：`seed_exit_code=0`、`exit_code=0`、`compat_exit_code=0`；`hit_stdout` 与 `compat_stdout` 同为 `"Bundle complete! 1 Gemfile dependency, 2 gems now installed.\nBundled gems are installed into `./vendor/bundle`\n"`；`stderr_equal` 两侧同为 `""`；`tree_diff=[]`、`changed_paths=[]`、`install_root_unchanged=true`；`hit_spec_deps==compat_spec_deps==[]`（双侧为空，该轴为空真比对）；`seed_lock`、`hit_lock`、`compat_lock` 同为 `f717c129c405921b8c91fd0f73babd6c34d20e8c681c52264122c913487d613b`；`bridge={"procs" => 0, "rpc" => 0}`、`ruby_process_count=0`、digest `73c6c8891162`。

### (d) 结论边界

- 不宣称 L168/L183 通过；`docs/roadmap.md` 状态未改。
- 跨 ABI 仍未验证。
- Windows 本机单次 `--runs 1` 非性能声明；表中耗时/CPU/RSS/IO 仅为本次单次采样记录，不作跨次、跨机性能比较。
- 本节只记录 2.7.2 profile 在 HEAD `46bde44` 的一次实测证据：6 条声明 known_gap 如期出现、S6d 2 条声明项实际通过（unexpected_pass）、4 个 parity 场景断言通过、无 FAIL 断言；整体退出码 1 的原因是 unexpected_pass，而非失败断言。profile 声明与本次 S6d 实测的不一致未在本轮修正（只取证，不修产品、不改装具），待后续裁断。

## task-689（2.7 profile S6d 声明订正，HEAD dfb6063 起）

- 前提（task-688，`dfb6063`）：2.7.2 profile 实跑 `128 passed / 6 known_gap / 0 failed / 2 unexpected_pass`，overall FAIL；两个 unexpected_pass 为 `S6d.zero_procs_rpc`、`S6d.zero_ruby_processes`（实测 hit=true、procs=0、rpc=0、digest=`73c6c8891162`），与 `TWO_SEVEN_KNOWN_GAPS` 的八条声明不一致。
- 确定性复跑（HEAD `dfb6063`，Windows `--runs 1 --bundler-ref 2.7.2`）：同为 `128 / 6 / 0 / 2`，digest 同 `73c6c8891162`（JSON `bench_m9_20261209T130223Z.json`），判定声明过期而非 flaky。
- 修改：`script/bench_m9.rb` 的 `TWO_SEVEN_KNOWN_GAPS` 删除 S6d 两条（8→6 条），注释记录 task-688/689 实测依据；`spec/m9_bench_harness_spec.cr` 的镜像 hash 同步删两条、`known_gap=8` 期望改 `known_gap=6`。其余六条声明 gap（S5d.zero_rpc/zero_ruby_processes、S5f.fast_path_hit/zero_rpc/zero_ruby_processes、S7.checksum_rejected）未动。
- 复验（本提交树）：两 bench spec 合跑 `38 examples, 0 failures`；2.7.2 bench `--runs 1` → `130 passed / 6 known_gap / 0 failed / 0 unexpected_pass; overall: PASS`，exit 0（JSON `bench_m9_20261209T130457Z.json`）；默认 profile `--runs 1` → `136 passed / 0 / 0 / 0; overall: PASS`，exit 0（JSON `bench_m9_20261209T130612Z.json`）。
- 边界与未验证：Windows 本机 `--runs 1`，非性能声明；跨 ABI、Linux/macOS 的 2.7.2 行为未验证；S6d 在无 CHECKSUMS 的 2.7 lock 下命中 fast path 的机制（种子安装 mint 路径）未在本轮深究，声明仅跟随本次两轮实测。明确不宣称 L168/L183 通过。
- 处置：gongbu-t689 在复跑时终止且工作树干净；本节与代码改动由 lead 分片亲跑复验并提交（commit 说明中披露）。

## task-690

- 背景：`S7.failure_cleanup` 文案称失败后「leave no installed hello gem/spec」，但判定只由 `installed_hello(dir).nil?`（只查 `vendor/bundle/ruby/<abi>/gems/hello-1.0.0/lib/hello.rb` 内容）决定，从不查 `specifications/hello-1.0.0.gemspec` 是否残留。属 `docs/roadmap.md:181` D5 与 `:183`④「失败清理」的已知缺口，本轮补齐检查；明确不宣称 L168/L183 通过。
- 改动点：
  - `script/bench_m9.rb:1045` 新增纯类方法 `BenchM9.hello_residue(dir, ruby_abi)`，用 `File.file?` 查 gem_file 与 spec_file 存在性，返回 `{"gem_file" => bool, "spec_file" => bool}`，不读内容、无副作用。
  - `script/bench_m9.rb:1985` 新增 Runner helper `hello_residue_clean?(dir)`（1985-1988），两项皆 false 才为 true；`installed_hello` 保持原样（retry_content 仍用内容）。
  - `run_s7` 两处 cleanup 判定改 residue-clean：checksum 篡改分支 `script/bench_m9.rb:2929` 记 `tampered["hello_residue"]`、`:2934` cleanup 判定；corrupt 分支 `:2947` 记 `corrupt["hello_residue"]`、`:2949` cleanup 判定、`:2956` 并入 samples（`"corrupt_hello_residue"`）。断言 id `S7.failure_cleanup` 与文案不变。
  - `spec/m9_bench_harness_spec.cr:524` 新增一例（紧邻 task-647 纯函数例，其注释在 :520-523）：用 `run_benchmark_ruby` 在 `Dir.mktmpdir` 暂存四状态断言——空目录两项 false 且 clean、仅 specifications 文件 spec_file=true 且不 clean、仅 gems lib 文件 gem_file=true 且不 clean、两者皆在不 clean。
- 父红/子绿：父 `5f7f5db` 脚本 + 新 spec 跑 `crystal spec spec/m9_bench_harness_spec.cr` = `25 examples, 1 failures, 0 errors, 0 pending`，失败原文主行 `-e:1:in '<main>': undefined method 'hello_residue' for module BenchM9 (NoMethodError)`（spec:565 `status.success?` expected true got false）；子（本工作树）同命令 = `25 examples, 0 failures, 0 errors, 0 pending`。`ruby -c script/bench_m9.rb` = `Syntax OK`；`crystal tool format --check src spec` exit 0。
- bench 实跑（`ruby script/bench_m9.rb --runs 1`，仅一次，exit 0）：总行 `assertions: 136 passed / 0 known_gap / 0 failed / 0 unexpected_pass; unmeasured: 0; overall: PASS`；S7 行 8/8 PASS，`S7.failure_cleanup` detail `[true, true]`。JSON `.tmp-scratch/bench-m9/bench_m9_20261209T132056Z.json` 中 S7 两样本 residue 实测同为 `{"gem_file": false, "spec_file": false}`（tampered `hello_residue` 与 corrupt `corrupt_hello_residue`）。
- 门禁：`ruby script/compat-claims-index --check` = `320 claims, index up to date`（exit 0）；`git diff --check` 空（exit 0）。
- 未验证项：真实失败路径下 residue 仅由本轮 bench 样本覆盖；POSIX 未跑；四状态覆盖由单测承担。明确不宣称 L168/L183 通过，`docs/roadmap.md` 状态未改。
