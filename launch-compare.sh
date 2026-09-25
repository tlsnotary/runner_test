#!/bin/bash
# Re-exec under bash if invoked via sh/dash (script needs bash arrays, [[ ]]).
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# Launch Regression Detection (SSH) comparing two branches in this repo.
# This repo (runner_test) is synced with tlsn main; instrumented branches
# (e.g. mux-syn-trial) are parked here and compared against main.
#
# Usage:
#   ./launch-compare.sh [--commit1 REF] [--commit2 REF] [--mode quick|precise|confirm]
#                       [--target all|native|browser|wasm]
#                       [--yes] [--no-wait] [--dry-run] [--list]
#                       [--attach [RUN_ID]] [--print-only]
#
# Interactive by default. Defaults: commit1=main, commit2=newest branch,
# mode=quick. Newest = most recently committed branch in this repo
# (excluding main, gh-pages and ci-scratch/* scratch branches).
#
# --attach reuses an already-launched run (newest active by default) instead
# of dispatching a new one, then waits for SSH access like normal.
#
# After dispatch/attach it waits for ci-scratch/<run_id>, prints the SSH
# command, and SSHes in when interactive (unless --print-only).

set -euo pipefail

cd "$(dirname "$0")"

WORKFLOW="Regression Detection (SSH)"
TLSN_REPO="tlsnotary/runner_test"
export TLSN_REPO
# Explicit repo for all gh calls: never rely on the local checkout's
# remotes/defaults (script also works copied outside a git clone).
R_FLAG=(-R "$TLSN_REPO")
WAIT_TIMEOUT=600

COMMIT1=""
COMMIT2=""
MODE=""
TARGET=""
SIZE=""
ASSUME_YES=0
NO_WAIT=0
DRY_RUN=0
ATTACH=0
ATTACH_ID=""
PRINT_ONLY=0
KEYFILE=""

usage() {
  echo "Usage: ./launch-compare.sh [options]"
  echo ""
  echo "Options:"
  echo "  --commit1 REF       Baseline ref in this repo (default: main)"
  echo "  --commit2 REF       Comparison ref in this repo (default: newest branch)"
  echo "  --mode MODE         quick|precise|confirm (default: quick)"
  echo "  --target TARGET     all|native|browser|wasm (default: all;"
  echo "                      browser = wasm-in-Chrome, wasm is an alias)"
  echo "  --runner-size SIZE  s|m|l|xl (default: l)"
  echo "  --attach [RUN_ID]   Reuse already-launched run (default: newest active)"
  echo "                      instead of dispatching a new one"
  echo "  --print-only        Print SSH command, don't ssh in"
  echo "  --yes, -y           Skip confirmation prompts (ssh in directly if tty)"
  echo "  --no-wait           Dispatch and exit (don't wait for SSH info)"
  echo "  --dry-run           Show what would run, dispatch nothing"
  echo "  --list              List branches + newest, then exit"
  echo "  --help, -h          Show this help"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --commit1) COMMIT1="${2:-}"; shift 2 ;;
    --commit2) COMMIT2="${2:-}"; shift 2 ;;
    --mode) MODE="${2:-}"; shift 2 ;;
    --target) TARGET="${2:-}"; shift 2 ;;
    --runner-size|--size) SIZE="${2:-}"; shift 2 ;;
    --attach)
      ATTACH=1
      if [[ "${2:-}" =~ ^[0-9]+$ ]]; then ATTACH_ID="$2"; shift 2; else shift; fi ;;
    --print-only) PRINT_ONLY=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --no-wait) NO_WAIT=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --list) LIST_ONLY=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage >&2; exit 1 ;;
  esac
done

# --- shared: wait for scratch branch + ssh -----------------------------------
wait_for_scratch() {
  local rid="$1" start status
  echo ""
  echo "Waiting for ci-scratch/$rid (timeout ${WAIT_TIMEOUT}s)..."
  start=$(date +%s)
  while true; do
    if git ls-remote --heads origin "ci-scratch/$rid" 2>/dev/null | grep -q .; then
      break
    fi
    if (( $(date +%s) - start > WAIT_TIMEOUT )); then
      echo "Timed out waiting for scratch branch. Runner may still be queued." >&2
      echo "Check: $RUN_URL" >&2
      exit 1
    fi
    status=$(gh run view "$rid" "${R_FLAG[@]}" --json status -q .status 2>/dev/null || echo "?")
    echo "  ... status=$status, waiting 15s"
    sleep 15
  done
}

finish_with_run() {
  RUN_ID="$1"
  RUN_URL=$(gh run view "$RUN_ID" "${R_FLAG[@]}" --json url -q .url)
  echo ""
  echo "Run: $RUN_URL (id $RUN_ID)"

  if [[ "$NO_WAIT" -eq 1 ]]; then
    echo "Skipping SSH wait (--no-wait)."
    exit 0
  fi

  wait_for_scratch "$RUN_ID"

  git fetch origin "ci-scratch/$RUN_ID" -q 2>/dev/null || true
  IP=$(git show FETCH_HEAD:tailscale-ip.txt 2>/dev/null || echo "?")
  RUSER=$(git show FETCH_HEAD:ssh-user.txt 2>/dev/null || git log --format=%s -n1 FETCH_HEAD | sed -n 's/.*user=\([^ ]*\).*/\1/p')
  KEYFILE=$(mktemp /tmp/ssh-runner-key-XXXXXX)
  git show FETCH_HEAD:ssh-runner-key > "$KEYFILE" 2>/dev/null || KEYFILE=""
  [[ -n "$KEYFILE" ]] && chmod 600 "$KEYFILE"
  echo ""
  echo "✅ Runner ready"
  echo "🔗 Tailscale IP: $IP"
  if [[ -n "$KEYFILE" ]]; then
    echo "📋 SSH: ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i $KEYFILE $RUSER@$IP"
  else
    echo "📋 SSH: ssh -o StrictHostKeyChecking=no $RUSER@$IP  (no key in scratch branch)"
  fi
  echo "🌐 Run:  $RUN_URL"

  if [[ "$PRINT_ONLY" -eq 1 || -z "$KEYFILE" || ! -t 0 ]]; then
    return 0
  fi
  local ans="Y"
  if [[ "$ASSUME_YES" -eq 0 ]]; then
    read -rp "SSH in now? [Y/n]: " ans
    ans="${ans:-Y}"
  fi
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    # shellcheck disable=SC2029
    ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i "$KEYFILE" "$RUSER@$IP"
  fi
}

pick_newest_active_run() {
  gh run list "${R_FLAG[@]}" --workflow "$WORKFLOW" --limit 20 \
    --json databaseId,status,createdAt \
    -q '[.[] | select(.status=="in_progress" or .status=="queued")] | sort_by(.createdAt) | reverse | .[0].databaseId // ""'
}

# --- attach mode: reuse an already-launched run, dispatch nothing ------------
if [[ "$ATTACH" -eq 1 ]]; then
  if [[ -n "$COMMIT1$COMMIT2$MODE$TARGET$SIZE" ]]; then
    echo "Note: --attach ignores --commit1/--commit2/--mode/--target/--runner-size." >&2
  fi
  if [[ -z "$ATTACH_ID" ]]; then
    echo "Looking for active \"$WORKFLOW\" runs..." >&2
    ATTACH_ID=$(pick_newest_active_run)
    if [[ -z "$ATTACH_ID" ]]; then
      echo "No in_progress/queued runs found. Drop --attach to launch a new one." >&2
      exit 1
    fi
  fi
  RSTAT=$(gh run view "$ATTACH_ID" "${R_FLAG[@]}" --json status,conclusion,url,createdAt \
    -q '"\(.status)/\(.conclusion // "-") \(.url) \(.createdAt)"' 2>/dev/null || echo "")
  if [[ -z "$RSTAT" ]]; then
    echo "Run $ATTACH_ID not found." >&2
    exit 1
  fi
  echo "Attaching to run $ATTACH_ID ($RSTAT)"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] attach to $ATTACH_ID, no dispatch"
    exit 0
  fi
  if [[ "$ASSUME_YES" -eq 0 && -t 0 ]]; then
    read -rp "Attach? [Y/n]: " ans
    if [[ "${ans:-Y}" =~ ^[Nn]$ ]]; then echo "Aborted."; exit 0; fi
  fi
  finish_with_run "$ATTACH_ID"
  exit 0
fi

# --- interactive: offer to attach when active runs already exist -------------
if [[ -t 0 && "$ASSUME_YES" -eq 0 && -z "$COMMIT1$COMMIT2$TARGET$SIZE" && "${LIST_ONLY:-0}" -ne 1 && "$DRY_RUN" -eq 0 ]]; then
  EXISTING=$(gh run list "${R_FLAG[@]}" --workflow "$WORKFLOW" --limit 10 \
    --json databaseId,status,createdAt \
    -q '[.[] | select(.status=="in_progress" or .status=="queued")] | sort_by(.createdAt) | reverse | .[] | "\(.databaseId) \(.status) \(.createdAt)"')
  if [[ -n "$EXISTING" ]]; then
    echo ""
    echo "Active \"$WORKFLOW\" runs detected:"
    echo "$EXISTING" | while read -r id st when; do echo "  $id  $st  $when"; done
    echo ""
    read -rp "Attach to newest active run instead of launching? [A]ttach / [L]aunch new (default: Launch): " ans
    if [[ "$ans" =~ ^[Aa]$ ]]; then
      ATTACH_ID=$(echo "$EXISTING" | head -n1 | awk '{print $1}')
      finish_with_run "$ATTACH_ID"
      exit 0
    fi
  fi
fi

echo "Fetching branches from $TLSN_REPO (excluding ci-scratch/*)..." >&2
BRANCHES_JSON=$(gh api "repos/$TLSN_REPO/branches" --paginate | jq '[.[] | select(.name | startswith("ci-scratch/") | not)]')

if [[ -z "$BRANCHES_JSON" || "$BRANCHES_JSON" == "[]" ]]; then
  echo "Failed to fetch branches" >&2
  exit 1
fi

echo "Resolving commit dates (most recent first)..." >&2
TMPDATES=$(mktemp)
TMPSORTED=$(mktemp)
trap 'rm -f "${TMPDATES:-}" "${TMPSORTED:-}" "${KEYFILE:-}"' EXIT
# name|sha per branch -> date|name, empty dates sort last via 0000 fallback
echo "$BRANCHES_JSON" | jq -r '.[] | "\(.name)|\(.commit.sha)"' \
  | xargs -P10 -n1 bash -c '
      pair="$0"; name="${pair%%|*}"; sha="${pair##*|}"
      date=$(gh api "repos/$TLSN_REPO/commits/$sha" -q .commit.committer.date 2>/dev/null || echo "")
      [[ -z "$date" || "$date" == "null" ]] && date="0000-00-00T00:00:00Z"
      printf "%s\t%s\n" "$date" "$name"
    ' > "$TMPDATES" 2>/dev/null || true
sort -r "$TMPDATES" > "$TMPSORTED"
# Indexed arrays only (bash 3 compatible, no mapfile/assoc arrays).
BRANCHES=()
BRANCH_DATES=()
while IFS="$(printf '\t')" read -r d n; do
  BRANCHES+=("$n")
  BRANCH_DATES+=("$d")
done < "$TMPSORTED"

branch_date() {
  local want="$1" i
  for i in "${!BRANCHES[@]}"; do
    if [[ "${BRANCHES[$i]}" == "$want" ]]; then
      echo "${BRANCH_DATES[$i]}"
      return 0
    fi
  done
  echo "?"
}

if [[ ${#BRANCHES[@]} -eq 0 ]]; then
  echo "Failed to fetch branches" >&2
  exit 1
fi

NEWEST=$(awk -F'\t' '$2 != "main" && $2 != "gh-pages" {print $2; exit}' "$TMPSORTED")

if [[ -z "$NEWEST" ]]; then
  echo "Warning: could not resolve newest branch, falling back to first non-main branch" >&2
  NEWEST=$(printf '%s\n' "${BRANCHES[@]}" | grep -vx -e main -e gh-pages | head -n1)
fi

if [[ "${LIST_ONLY:-0}" -eq 1 ]]; then
  echo ""
  echo "branches in $TLSN_REPO, most recent first (${#BRANCHES[@]}):"
  for b in "${BRANCHES[@]}"; do
    bd=$(branch_date "$b")
    if [[ "$b" == "$NEWEST" ]]; then
      echo "  $bd  $b   <-- newest (default --commit2)"
    elif [[ "$b" == "main" ]]; then
      echo "  $bd  $b   <-- default --commit1"
    else
      echo "  $bd  $b"
    fi
  done
  exit 0
fi

# --- interactive selection -------------------------------------------------
resolve_ref() {
  local input="$1"
  # number -> branch name, else pass through (allows SHAs/tags)
  if [[ "$input" =~ ^[0-9]+$ ]] && (( input >= 1 && input <= ${#BRANCHES[@]} )); then
    echo "${BRANCHES[$((input-1))]}"
  else
    echo "$input"
  fi
}

if [[ -z "$COMMIT1" && -t 0 && "$ASSUME_YES" -eq 0 ]]; then
  echo ""
  echo "branches in $TLSN_REPO, most recent first:"
  for i in "${!BRANCHES[@]}"; do
    marker=""
    [[ "${BRANCHES[$i]}" == "main" ]] && marker="  <-- default"
    [[ "${BRANCHES[$i]}" == "$NEWEST" ]] && marker="$marker (newest)"
    printf "  %3d) %s  %s%s\n" "$((i+1))" "${BRANCH_DATES[$i]}" "${BRANCHES[$i]}" "$marker"
  done
  echo ""
  read -rp "Baseline [commit1] number or name (default: main): " ans
  ans="${ans:-main}"
  COMMIT1=$(resolve_ref "$ans")
fi
COMMIT1="${COMMIT1:-main}"

if [[ -z "$COMMIT2" && -t 0 && "$ASSUME_YES" -eq 0 ]]; then
  read -rp "Comparison [commit2] number or name (default: $NEWEST): " ans
  ans="${ans:-$NEWEST}"
  COMMIT2=$(resolve_ref "$ans")
fi
COMMIT2="${COMMIT2:-$NEWEST}"

if [[ -z "$MODE" && -t 0 && "$ASSUME_YES" -eq 0 ]]; then
  echo ""
  echo "Mode:"
  echo "  1) quick   (bench.toml, 3 samples)"
  echo "  2) precise (all sweeps, 5 samples)"
  echo "  3) confirm (bench_confirm_outliers.toml only, 20 samples)"
  read -rp "Mode (default: quick): " ans
  case "${ans:-1}" in
    2|precise) MODE="precise" ;;
    3|confirm) MODE="confirm" ;;
    *) MODE="quick" ;;
  esac
fi
MODE="${MODE:-quick}"

if [[ "$MODE" != "quick" && "$MODE" != "precise" && "$MODE" != "confirm" ]]; then
  echo "Invalid mode: $MODE (use quick|precise|confirm)" >&2
  exit 1
fi

if [[ -z "$TARGET" && -t 0 && "$ASSUME_YES" -eq 0 ]]; then
  echo ""
  echo "Target:"
  echo "  1) all     (native + browser)"
  echo "  2) native  (host executor only)"
  echo "  3) browser (wasm-in-Chrome only)"
  read -rp "Target (default: all): " ans
  case "${ans:-1}" in
    2|native) TARGET="native" ;;
    3|browser) TARGET="browser" ;;
    wasm) TARGET="wasm" ;;
    *) TARGET="all" ;;
  esac
fi
TARGET="${TARGET:-all}"

if [[ "$TARGET" != "all" && "$TARGET" != "native" && "$TARGET" != "browser" && "$TARGET" != "wasm" ]]; then
  echo "Invalid target: $TARGET (use all|native|browser|wasm)" >&2
  exit 1
fi

if [[ -z "$SIZE" && -t 0 && "$ASSUME_YES" -eq 0 ]]; then
  echo ""
  echo "Runner size:"
  echo "  1) s"
  echo "  2) m"
  echo "  3) l"
  echo "  4) xl"
  read -rp "Runner size (default: l): " ans
  case "${ans:-3}" in
    1|s) SIZE="s" ;;
    2|m) SIZE="m" ;;
    4|xl) SIZE="xl" ;;
    *) SIZE="l" ;;
  esac
fi
SIZE="${SIZE:-l}"

if [[ "$SIZE" != "s" && "$SIZE" != "m" && "$SIZE" != "l" && "$SIZE" != "xl" ]]; then
  echo "Invalid size: $SIZE (use s|m|l|xl)" >&2
  exit 1
fi

# warn on refs not in branch list (still allowed: SHA/tag)
for ref in "$COMMIT1" "$COMMIT2"; do
  if ! printf '%s\n' "${BRANCHES[@]}" | grep -qx "$ref"; then
    echo "Note: '$ref' is not a branch in $TLSN_REPO (assuming SHA/tag)." >&2
  fi
done

echo ""
echo "Will launch:"
echo "  workflow: $WORKFLOW"
echo "  commit1:  $COMMIT1 (baseline)"
echo "  commit2:  $COMMIT2 (comparison)"
echo "  mode:     $MODE"
echo "  target:   $TARGET"
echo "  size:     $SIZE"
echo ""

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] gh workflow run \"$WORKFLOW\" --ref main -f commit1=\"$COMMIT1\" -f commit2=\"$COMMIT2\" -f mode=\"$MODE\" -f target=\"$TARGET\" -f runner_size=\"$SIZE\""
  exit 0
fi

if [[ "$ASSUME_YES" -eq 0 && -t 0 ]]; then
  read -rp "Dispatch? [Y/n]: " ans
  if [[ "${ans:-Y}" =~ ^[Nn]$ ]]; then
    echo "Aborted."
    exit 0
  fi
fi

echo "Dispatching..."
gh workflow run "${R_FLAG[@]}" "$WORKFLOW" --ref main \
  -f commit1="$COMMIT1" -f commit2="$COMMIT2" -f mode="$MODE" -f target="$TARGET" -f runner_size="$SIZE"

sleep 8
RUN_ID=$(gh run list "${R_FLAG[@]}" --workflow "$WORKFLOW" --limit 5 \
  --json databaseId,createdAt \
  -q 'sort_by(.createdAt) | reverse | .[0].databaseId')

if [[ -z "$RUN_ID" || "$RUN_ID" == "null" ]]; then
  echo "Could not find new run. Check: gh run list --workflow \"$WORKFLOW\"" >&2
  exit 1
fi

finish_with_run "$RUN_ID"
