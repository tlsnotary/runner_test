#!/usr/bin/env python3
"""Autonomous sweep monitor: keeps <= --max-running compare runs in flight,
downloads artifacts when runs finish, and rolls into the next sweep.

Usage:
    ./watch-sweeps.py --adopt <run>:<sweep>:<size> [...] [--sweeps latency,download]
                       [--sizes s,m,l,xl] [--mode precise] [--interval 60]
                       [--results-dir ./sweep-results] [--once] [--max-running 4]
                       [--workflow NAME]

State lives in <results-dir>/state/ (one file per run: "sweep size status").
Run it under nohup and tail the log:
    nohup ./watch-sweeps.py --adopt ... > sweep-watch.log 2>&1 &

Requires: gh (authed). Stdlib only.
"""

import argparse
import datetime
import shutil
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_WORKFLOW = "Regression Detection (upstream, sized runner)"
TLSN_REPO = "tlsnotary/runner_test"
COMMIT1 = "base-sym-handshake"
COMMIT2 = "mux-fix-clean"


def log(msg):
    print(f"{datetime.datetime.now(datetime.timezone.utc):%F %T} {msg}", flush=True)


def gh(*args):
    """Run gh, return stdout (stripped). Raises on failure."""
    p = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args)} failed: {p.stderr.strip()[:200]}")
    return p.stdout.strip()


def run_status(rid):
    try:
        out = gh("api", f"repos/{TLSN_REPO}/actions/runs/{rid}",
                 "--jq", '"\\(.status)/\\(.conclusion // "-")"')
        return out.strip().strip('"')
    except RuntimeError:
        return "unknown/?"


def read_state(state_dir):
    """{rid: [sweep, size, rep, status]} (rep defaults to 1 for old files)"""
    state = {}
    for f in state_dir.iterdir():
        if f.is_file() and f.name.isdigit():
            parts = f.read_text().split()
            if len(parts) == 3:
                sweep, size, status = parts
                state[f.name] = [sweep, size, "1", status]
            elif len(parts) >= 4:
                state[f.name] = parts[:4]
    return state


def active_count(state):
    return sum(1 for v in state.values() if v[2] == "active")


def build_queue(state, sweeps, sizes, reps):
    taken = {(v[0], v[1], v[2]) for v in state.values()}
    return [(s, z, r) for r in range(1, reps + 1)
            for s in sweeps for z in sizes if (s, z, str(r)) not in taken]


def dispatch_one(state_dir, sweep, size, rep, mode, workflow):
    before = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    time.sleep(1)
    gh("workflow", "run", "-R", TLSN_REPO, workflow, "--ref", "main",
       "-f", f"repo={TLSN_REPO}", "-f", f"commit1={COMMIT1}", "-f", f"commit2={COMMIT2}",
       "-f", f"mode={mode}", "-f", f"runner_size={size}", "-f", f"sweep={sweep}")
    time.sleep(10)
    rid = gh("run", "list", "-R", TLSN_REPO, "--workflow", workflow, "--limit", "10",
             "--json", "databaseId,createdAt",
             "-q", f'[.[] | select(.createdAt > "{before}") | .databaseId] | first // empty')
    rid = rid.strip()
    if not rid:
        log(f"ERROR: dispatched {sweep}/{size} but found no new run")
        return None
    (state_dir / rid).write_text(f"{sweep} {size} {rep} active\n")
    log(f"dispatched {rid} ({sweep}/{size}/rep{rep})")
    return rid


def fetch_results(rid, sweep, size, rep, results_dir):
    d = results_dir / sweep / size / f"rep{rep}"
    d.mkdir(parents=True, exist_ok=True)
    dl = d / "dl"
    try:
        gh("run", "download", rid, "-R", TLSN_REPO, "-n", "benchmark-results",
           "-D", str(dl))
    except RuntimeError:
        log(f"WARN: no benchmark-results artifact for {rid}")
        return
    n = 0
    for f in dl.glob("*.csv"):
        f.rename(d / f"{f.stem}-{size}.csv")
        n += 1
    shutil.rmtree(dl, ignore_errors=True)
    log(f"results {rid} -> {d} ({n} csvs)")


def poll_once(args, state_dir, results_dir):
    state = read_state(state_dir)
    for rid, (sweep, size, rep, st) in sorted(state.items()):
        if st != "active":
            continue
        status = run_status(rid)
        if status.startswith("completed/"):
            conclusion = status.split("/", 1)[1]
            (state_dir / rid).write_text(f"{sweep} {size} {rep} done-{conclusion}\n")
            log(f"finished {rid} ({sweep}/{size}/rep{rep}): {conclusion}")
            fetch_results(rid, sweep, size, rep, results_dir)
        elif status.split("/")[0] in ("queued", "in_progress", "waiting",
                                      "requested", "unknown", "pending"):
            pass
        else:
            log(f"WARN: {rid} odd status {status}")
    state = read_state(state_dir)
    queue = build_queue(state, args.sweeps, args.sizes, args.reps)
    while active_count(state) < args.max_running and queue:
        sweep, size, rep = queue.pop(0)
        if dispatch_one(state_dir, sweep, size, rep, args.mode, args.workflow) is None:
            break
        state = read_state(state_dir)
    state = read_state(state_dir)
    queue = build_queue(state, args.sweeps, args.sizes, args.reps)
    log(f"active={active_count(state)} queued-left={len(queue)}")
    return len(queue), active_count(state)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--adopt", action="append", default=[],
                    help="<run>:<sweep>:<size> (repeatable)")
    ap.add_argument("--sweeps", default="latency,download")
    ap.add_argument("--sizes", default="s,m,l,xl")
    ap.add_argument("--mode", default="precise")
    ap.add_argument("--interval", type=int, default=60)
    ap.add_argument("--results-dir", default="./sweep-results")
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--max-running", type=int, default=4)
    ap.add_argument("--workflow", default=DEFAULT_WORKFLOW)
    ap.add_argument("--reps", type=int, default=1,
                    help="repeat the whole sweep×size set N times")
    args = ap.parse_args()
    args.sweeps = [s for s in args.sweeps.split(",") if s]
    args.sizes = [s for s in args.sizes.split(",") if s]

    results_dir = (HERE / args.results_dir).resolve()
    state_dir = results_dir / "state"
    state_dir.mkdir(parents=True, exist_ok=True)

    for spec in args.adopt:
        parts = spec.split(":")
        if len(parts) == 3:
            rid, sweep, size = parts
            rep = "1"
        elif len(parts) == 4:
            rid, sweep, size, rep = parts
        else:
            sys.exit(f"bad --adopt spec (want run:sweep:size[:rep]): {spec}")
        f = state_dir / rid
        if not f.exists():
            f.write_text(f"{sweep} {size} {rep} active\n")
            log(f"adopted {rid} ({sweep}/{size}/rep{rep})")

    if args.once:
        poll_once(args, state_dir, results_dir)
        return

    log(f"watching {args.workflow} ({COMMIT1} vs {COMMIT2}, {args.mode}), "
        f"max {args.max_running}, results in {results_dir}")
    while True:
        left, active = poll_once(args, state_dir, results_dir)
        if left == 0 and active == 0:
            log("all done")
            return
        time.sleep(args.interval)


if __name__ == "__main__":
    main()
