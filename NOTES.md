# Project notes — runner_test

## Runner fleet (measured, not documented)

Self-hosted runners are operated externally (reportedly EF infra).
Labels are the operator's private scheme; names (`ghr-<random>`) are
ephemeral per job and encode nothing. Select size via the label list —
a single label gets any idle match, the double selector pins the size.

| selector | CPU | RAM | Swap | nodes seen |
|----------|-----|-----|------|------------|
| `ubuntu-latest` (GitHub-hosted) | 4 vCPU (stock image) | ~16 GiB | — | `github-runnervmlun5p-*` |
| `[self-hosted-ghr]` (any) | arbitrary idle match | — | — | — |
| `[self-hosted-ghr, size-s-x64]` | 3× Xeon Gold 6230R @ 2.10GHz | 3.8 GiB | 4 GiB | `ghr-nicoline-…`, `ghr-honoria-…` |
| `[self-hosted-ghr, size-m-x64]` | 4× Xeon Gold 6548N | 7.8 GiB | 4 GiB | `ghr-alley-…` |
| `[self-hosted-ghr, size-l-x64]` | 8× Xeon Gold 6548N | 15 GiB | 4 GiB | `ghr-adie-…` |
| `[self-hosted-ghr, size-xl-x64]` | 16× Xeon Gold 6548N | 31 GiB | 4 GiB | `ghr-nataline-…` |

Sizes double cleanly (s=3c/3.8G on older 6230R; m/l/xl=4/8/16c on 6548N).
`size-xxl-x64` confirmed NOT to exist (queued 10+ min, no runner, cancelled).

## SSH access to debug runs

This machine runs `tailscaled --tun=userspace-networking` (no TUN
device), so kernel TCP to `100.x` goes nowhere — route SSH through
tailscaled:

```
ssh -o ProxyCommand="tailscale nc %h %p" -i <key> runner@<tailscale-ip>
```

Connection material per run lives in `ci-scratch/<run_id>`:
`tailscale-ip.txt`, `ssh-user.txt`, `ssh-runner-key`,
plus `ssh-status.txt` (ss/iptables/ufw dump, no SSH needed to read).
Tailscale SSH (`tailscale ssh`) is NOT granted by the tailnet ACL;
port 22 via the ProxyCommand above is the way in.

## CI budget (2026-09-16)

GitHub-hosted minutes exhausted: 2,000 / 2,000 used, reset in ~15 days.
Long `hold_minutes` on hosted runners burned most of it — keep holds
short there, use self-hosted (free) for hang-watch. All workflows
fail at scheduling (zero steps, no runner) until minutes reset or the
limit is raised.

## Hang-hunt status (tlsn#1182)

Status of the `mpz-executor-bump` / `wasm-trace-watch.yml` hang runs
(the mpz-1 ThreadPool fix investigation) is tracked in a dedicated file:
see [`HANG-RUNS.md`](HANG-RUNS.md), not inline here.

- Inventory: `sdk_core`, `proxy`, `mpc`.
- Traced (`debug + RUST_LOG=debug`): 9/9 green — 5/5 GH-hosted
  (ubuntu-latest) + 4/4 self-hosted, one per size s/m/l/xl,
  all `3 passed, 0 failed`. Hang is size-independent when traced.
- **Untraced (`RUST_LOG=off`): HANG REPRODUCED 2/2** (2026-09-16,
  self-hosted s-boxes, debug 35068536284 + release 35069021727):
  `sdk_core` + `proxy` passed, then 20+ min silence, `mpc` never starts,
  runner+chrome alive but idle (~1% CPU).
- **Log-level gradient (debug build, size-s, 2026-09-16):**
  `off`/`error`/`warn` = HANG (fresh Chrome spawns for mpc then idles at
  ~2% CPU, zero `mpc` log lines, byte-frozen logs);
  `info`/`debug` = PASS (`3 passed, 0 failed`); `trace` pending.
  Threshold sits between `warn` and `info`.
- **Wedge location (live forensics, stuck `off` box 35081696524):**
  harness alive w/ RPC control conn to executor (10.250.0.5:8000);
  `executor-native` threads ALL `futex_wait_queue`, 0 CPU in 30 min;
  relay listeners 10.250.0.2:8000 + 10.250.0.3:8000 UP with empty accept
  queues (Recv-Q 0 — browser never dialed); Chrome alive, CDP-connected,
  page `index.html` LOADED, renderers futex-waiting at 0% CPU.
  Verdict: page loads but its wasm/JS never initiates the MPC handshake;
  every side waits, nobody spins — distributed deadlock pre-first-byte.
- `test.exitcode` + final `Verdict` step: green job ⟺ tests passed.
- **Running tally, untraced (`RUST_LOG=off`) `mpc` outcome (2026-09-17):**
  - Byte-stock (`harness_patch=none`): **8 pass / 10 hang.**
    Hang: 5/5 s (`35211048701` et al., load 0.00, frozen 14+ min,
    SSH-verified), 1/5 m (`824`), 3/6 l (`908` 70+ min specimen,
    `243/003` ~28 min, same pre-first-byte deadlock, SSH-dissected).
    Pass: 4/5 m, 4/6 l (per-box `3 passed, 0 failed`).
  - Any eprintln instrumentation (all variants): **19/19 pass, 0 hang**
    (s-control 5, l-control 5, page-debug 3, page-release 5, wasm 1;
    s/l re-runs in flight). Browser-restart cycle excluded from tally:
    different failure (tab setup, test #1, 0/7) — not the `mpc` hang.
- Falsified deciders (counterexamples both ways): restart cycle,
  runner size, log level. Standing theory: intermittent race in the
  `mpc` handshake masked by print timing (heisenfix).
- **New batch, self-hosted (2026-09-17, ~12:12-12:23 dispatch):**
  - `instrumented-only` (10 dispatched, all self-hosted, all reached
    Hold): 3 SSH-sampled (`35219994403`, `35219953118`, `35219805257`)
    — **3/3 `mpc: passed`**, `3 passed, 0 failed`, exit 0. Consistent
    with the standing eprintln-instrumentation tally above (still 0
    hangs seen for any instrumented variant).
  - `main` (byte-stock, `harness_patch=none`, 10 dispatched): checked
    ~35 min after dispatch — **3 confirmed wedged live** (`35220762397`,
    `35220742219`, `35220720424`: log frozen at `proxy: passed`, every
    runner/chrome/executor process 0.0% CPU) **vs 6 already sitting in
    Hold** (test step exited, outcome not yet SSH-verified) + 1 not yet
    past `proxy` at check time. So **3 wedged / 6 unverified / 1
    pending** out of 10 — outcome of the 6 held ones still to confirm.
