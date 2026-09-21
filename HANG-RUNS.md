# wasm-trace-watch hang test log

Run history for the `wasm-trace-watch.yml` workflow: a single, continuous
(unchunked) browser-target bench session (bypasses `bench-commit.sh`'s
fresh-browser-per-5-iterations chunking entirely, calling `./bin/runner`
directly), minimal "fast" config (`bandwidth=1000`, `protocol_latency=1`,
`upload-size=256`, `download-size=256`), used to chase the wasm thread-pool
hang/leak (tlsnotary/tlsn#1081-adjacent) that the chunking workaround
normally papers over.

## Branch under test

`mpz-executor-bump` (in `tlsnotary/tlsn`, vendored into this repo as a
same-named branch): bumps `mpz-1`/`tlsn-utils` deps, `rand` 0.9→0.10,
switches `tlsn::Session`'s executor construction to install/reuse the
mpz-1 process-wide global `ThreadPool` instead of building a fresh one per
session (the candidate fix for the leak), removes the
`tracing/release_max_level_off` workaround for issue #959, and pins
`getrandom` 0.4 with `wasm_js` for the wasm build.

`mpz-executor-bump-novendor` = same branch, minus the `tlsn-mux`
vendoring/instrumentation commit (plain git dependency instead) — used as
a control / for the exact hang-condition replication below.

## ⚠️ CURRENT HEADLINE FINDING (2026-09-18, most important)

**The `ThreadPool::global()` fix does NOT appear to resolve the hang.**
It's log-level dependent, exactly like the pattern already documented in
`NOTES.md` for stock `main` (`off`/`error`/`warn` = hang, `info`/`debug` =
pass):

- `mpz-executor-bump-novendor` at `RUST_LOG=debug` (`35359150749`, size
  `l`) — **PASSED**, all 1000 iterations, no hang.
- The exact same branch/config/size at `RUST_LOG=trace`
  (`35361093168`, a precise replication of the original hang's exact
  commit state) — **HUNG at iteration 6**. Identical signature to the
  original hang (see below): all `executor-native` threads idle,
  `tlsn-nsapp` (the real app-data connection under test) never
  established.

Working theory: what we've been seeing as "the fix works" is actually the
same debug-logging-perturbs-timing heisenbug already known from stock
`main`, not a real fix. The `ThreadPool::global()` change may be
orthogonal to the actual race. **Do not conclude the fix works based on
a debug-level pass alone** — always cross-check at `trace` (or `off`).

**Update (2026-09-19):** the missing release-build data point is now in.
`35428015243` — `mpz-executor-bump-novendor` (guard already removed,
part of the branch itself), **real release build** (`build_mode=release`,
so wasm-side logging defaults to Info regardless of the `off` input, per
the verified `cfg!(feature = "debug")` chain), size `l`, 1000 iterations
— **PASSED, full 1000/1000, no hang.** This is the direct counterpart to
`35365719927` (`main` minus the guard, same release conditions, also
passed) and goes well past where stock `main` hung in this same release
condition (`35362000649`, hung at iteration 767) — `main` *with* the
guard present (tracing fully compiled out, zero overhead) hangs in
release mode; both `main` and our branch pass once the guard is removed
and real tracing overhead exists. So under real release-build conditions
specifically, our branch and stock `main` behave the same way (both
pass), and it's `main`'s zero-overhead condition specifically that hangs
— not something distinguishing our branch. We still have not tested our
branch at genuine `trace` level in a way that isolates the fix from the
trace-specific volume/overhead effect, and have not tested `main` at
`trace` at all — those remain the open gaps.

## Runs

- **`35342076944`** (size `l`, `RUST_LOG=trace`, un-instrumented `tlsn-mux`,
  target 1000 iterations) — **HUNG at iteration 17** (14 measured + 3
  warmup). Log frozen at 12:32; checked again at 13:42 (70+ min later) —
  zero growth. Forensics:
  - `executor-native`'s 16 `mpz-pool-worker` + 8 `tokio-rt-worker` threads
    all in `futex_wait_queue` (kernel stack) — idle, not spinning.
  - `tlsn-nsapp` netns (the real app-data TLS-under-test connection) had
    **zero** established sockets — the connection under test never came up.
  - Only `tlsn_mux::*` log targets ever fired, in any iteration (hung or
    successful) — no `mpc_tls`/`tlsn`/`tls_client` target ever appeared.
    Execution never crossed the mux transport layer into the TLS/MPC
    protocol layer for the stuck stream.
  - Last log activity before the freeze: mux frame trace, a dropped-stream
    event, then silence — no visible error, no panic.

- Vendored `tlsn-mux` locally (`[patch]`, from `tlsn-utils@ed192916290f`)
  with new `debug!`-level instrumentation on the stream slot-lifecycle path
  (`Active::try_claim_slot`, `Stream::poll_activate`, `Active::on_drop_stream`,
  `Active::wake_slot_waiters`) — the leak-candidate suspected from the
  `WriteState::Init` idle-poll spam right before the freeze (a leaked slot,
  from a dropped stream whose `Arc` never actually reaches strong_count 1,
  would silently park every subsequent stream-open forever).

- **`35355222723`** (size `l`, `RUST_LOG=debug`, instrumented `tlsn-mux`,
  same "fast" config, target 1000 iterations) — **PASSED** at the time,
  full 1000 iterations, no hang, flat memory throughout. Slot
  instrumentation showed healthy claim → drop → free cycles the entire
  run (`max_num_streams=512`, active count stayed in the 2–5 range);
  `slot claim REJECTED` / `parking on slot waker` never fired.
  **Superseded by the headline finding above** — this was a debug-level
  run, and debug level appears to mask the hang regardless of the fix.
  Log volume at debug level: ~640KB/iteration vs. ~265MB/iteration at
  trace level (~400x reduction).

- **`35357878482`** (size `l`, `RUST_LOG=off`, **real upstream
  `tlsnotary/tlsn` `main`**, not our branch, debug build, same
  "fast"/unchunked config) — baseline attempt at the exact condition
  `NOTES.md`'s tally found reproduced the hang 2/2. Progressed past
  700+ iterations without hanging in observed checks (tracked via
  `metrics.csv`, since `RUST_LOG=off` silences tracing entirely).

- **`35359150749`** (size `l`, `RUST_LOG=debug`, branch
  `mpz-executor-bump-novendor` — identical to `mpz-executor-bump` but with
  the `tlsn-mux` vendoring/instrumentation commit reverted, i.e. plain git
  dependency) — control run, to isolate whether the vendoring/patch itself
  (vs. the real fix) changed behavior. **PASSED** — completed all 1000
  measured iterations cleanly, no hang (bench step itself reported
  `completed`/`success`; cancelled manually afterward, was sitting in the
  post-run SSH-inspection hold). See headline finding: this "pass" is now
  suspect, since the identical branch hangs at `trace` level (see next).

- **`35361093168`** (size `l`, `RUST_LOG=trace`, branch
  `mpz-executor-bump-novendor`) — dispatched as a **precise byte-for-byte
  replication** of the original hang's exact commit state (`8e51ad2d`,
  verified via `git diff` before dispatch) and exact same params (size,
  log level, iteration target) as `35342076944`. **HUNG at iteration 6**
  (log frozen since 15:47, checked again 16:02 — zero growth). Forensics
  identical to the original hang: `executor-native`'s 16
  `mpz-pool-worker` + 8 `tokio-rt-worker` threads all near-0% CPU/idle;
  `tlsn-nsapp` (real app-data connection under test) has zero established
  sockets. **This confirms the original hang is reproducible (not a
  fluke) and that it still occurs with the `ThreadPool::global()` fix in
  place, at trace log level.** This is the run driving the headline
  finding above.

- **`35357391719`** (size `l`, `RUST_LOG=trace`, instrumented `tlsn-mux`)
  — **not a hang repro**, an infra stall: the box hit severe memory
  pressure (15GB box, 12GB used / 183MB free, swapping) while
  `Runner.Worker` itself pegged at 110% CPU; build artifacts were already
  present (finished ~19 min prior) but the step never reported complete.
  Cancelled, redispatched as **`35360287911`** on `xl` (31GB RAM) instead.

- **`35360287911`** (size `xl`, `RUST_LOG=trace`, instrumented
  `tlsn-mux`) — stalled before ever reaching the first iteration (no
  `executor-native` process ever appeared, log frozen right after initial
  Chrome/page setup). Inconclusive — likely an infra issue rather than
  the app-level hang. Cancelled.

- **`35357878482`** (size `l`, `RUST_LOG=off`, **real upstream
  `tlsnotary/tlsn` `main`**, debug build — so `off` is a genuine
  RUST_LOG value actually read and sent as the wasm `LoggingConfig`) —
  **HUNG at iteration 743** (progressed healthily for a long time, log
  frozen for 4+ hours on recheck, `executor-native` process gone
  entirely). Confirms `main` also hangs eventually under genuinely-off
  logging, just far later than our branch does at `trace`. Cancelled.

- **`35362000649`** (size `l`, `RUST_LOG=off`, **real upstream
  `tlsnotary/tlsn` `main`**, **real release build** — `./build.sh`, no
  debug feature, so `tracing/release_max_level_off` is active and no
  `LoggingConfig` is sent to wasm at all — tracing fully compiled out,
  zero overhead) — **HUNG at iteration 767** (same pattern: long healthy
  run, then frozen for hours, `metrics.csv` stopped growing). Cancelled.

- **`35365719927`** (size `l`, `RUST_LOG=off`, branch
  `tlsn-main-no-tracing-workaround` — real upstream `tlsn` `main`
  (176294d) with **only** the `tracing/release_max_level_off` workaround
  line removed from `crates/harness/executor/Cargo.toml`, verified via
  diff to be the sole change vs. real main, real release build, so the
  wasm-side filter now genuinely fires at `LoggingLevel::Info` instead of
  being compiled out entirely) — **PASSED, full 1000/1000, no hang.**
  Isolates that removing just this compile-time tracing cap (independent
  of any mpz-1 change) is enough to avoid the hang that `35362000649`
  hit under otherwise-identical zero-overhead conditions.

- **`35428015243`** (size `l`, `RUST_LOG=off`, branch
  `mpz-executor-bump-novendor` — our fix, guard already removed as part
  of the branch's own commits, **real release build**, so wasm-side
  logging is genuinely at Info same as the run above) — **PASSED, full
  1000/1000, no hang.** Direct counterpart to `35365719927`: under real
  release-build conditions, our branch behaves the same as `main` minus
  the guard — both pass. This is the missing release-build data point
  for our branch; see the headline-finding update above for the
  synthesis.

## Progress-tracking trick

`crates/harness/metrics.csv` (relative to the harness checkout root) is
written and flushed **incrementally**, one row per completed *measured*
iteration, regardless of log level. When `RUST_LOG=off` (or trace-volume
makes grepping unreliable), `wc -l` on this file is a clean, log-independent
progress signal. Path on a runner:
`<work>/tlsn-watch/crates/harness/metrics.csv`.

## Gotcha: this repo's own working tree

Building a fresh vendor branch by wholesale-replacing this local clone's
working tree (e.g. to get a clean copy of real `tlsn` main) can silently
delete **untracked** files that were never committed — including this
file and `NOTES.md`, once. `NOTES.md`/`HANG-RUNS.md` are intentionally
untracked (kept out of git); back up their content elsewhere (or just
commit them) before doing any `git checkout --orphan` / `rm -rf .` /
`rsync --delete` dance in this working copy.
