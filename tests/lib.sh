#!/usr/bin/env bash
#
# lib.sh — shared helpers for the AI-sandbox test suite.
#
# Sourced by each NN-*.sh test file. Provides:
#   * SBX / SBX_NOKILL — `docker run` flag arrays mirroring docker-compose.yml's
#     security posture (so tests exercise the real runtime, not an approximation).
#   * assertion helpers that count results and print a per-file report on exit.
#   * per-process RUN_ID + label so parallel sub-agents never clobber each other's
#     containers during cleanup.
#
# Tests run against the prebuilt image (default ai-sandbox:latest) with `docker
# run` directly — NOT `docker compose run` — so they can run concurrently without
# colliding on the shared OAuth port, the agent-home volume, or container names.
#
set -uo pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$LIB_DIR/.." && pwd)"

IMAGE="${SANDBOX_IMAGE:-ai-sandbox:latest}"
LIVE="${SBX_LIVE:-0}"
RUN_ID="${SBX_RUN_ID:-$$-${RANDOM}}"
LABEL="sbxtest=${RUN_ID}"

if [ -t 1 ]; then
  C_G=$'\e[32m'; C_R=$'\e[31m'; C_Y=$'\e[33m'; C_D=$'\e[2m'; C_0=$'\e[0m'
else
  C_G=''; C_R=''; C_Y=''; C_D=''; C_0=''
fi

PASS=0; FAIL=0; SKIP=0
declare -a FAILED=()

# --- runtime flag sets, kept in lockstep with docker-compose.yml --------------
# Security posture: drop ALL caps, re-add only what the root entrypoint / PID-1
# tini need, no-new-privileges, pids cap. KILL is the fix under test.
SBX=( docker run --rm --init --label "$LABEL"
  --cap-drop ALL
  --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SETUID --cap-add SETGID --cap-add KILL
  --security-opt no-new-privileges
  --pids-limit 512 )

# Identical but WITHOUT KILL — used to prove the regression the fix closes.
SBX_NOKILL=( docker run --rm --init --label "$LABEL"
  --cap-drop ALL
  --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SETUID --cap-add SETGID
  --security-opt no-new-privileges
  --pids-limit 512 )

# --- output / assertions ------------------------------------------------------
suite() { echo; echo "${C_D}# $*${C_0}"; }
it()    { printf '  %-68s ' "$1"; }
ok()    { PASS=$((PASS+1)); echo "${C_G}ok${C_0}"; }
no()    { FAIL=$((FAIL+1)); echo "${C_R}FAIL${C_0}"; [ -n "${1:-}" ] && echo "       ${C_R}↳ $1${C_0}"; FAILED+=("${1:-assertion failed}"); }
skip()  { SKIP=$((SKIP+1)); echo "${C_Y}skip${C_0}${1:+ ${C_D}($1)${C_0}}"; }

# assert_eq <actual> <expected> <desc>
assert_eq() {
  it "$3"
  if [ "$1" = "$2" ]; then ok; else no "$3 — expected [$2], got [${1:-<empty>}]"; fi
}
# assert_contains <haystack> <needle> <desc>
assert_contains() {
  it "$3"
  case "$1" in
    *"$2"*) ok ;;
    *)      no "$3 — substring [$2] not found in: $(printf '%s' "$1" | tr '\n' '|' | head -c 300)" ;;
  esac
}
# assert_not_contains <haystack> <needle> <desc>
assert_not_contains() {
  it "$3"
  case "$1" in
    *"$2"*) no "$3 — substring [$2] unexpectedly present" ;;
    *)      ok ;;
  esac
}
# assert_ok <desc> <cmd...>   — passes when cmd exits 0
assert_ok()   { local d="$1"; shift; it "$d"; if "$@" >/dev/null 2>&1; then ok; else no "$d — command exited nonzero: $*"; fi; }
# assert_fail <desc> <cmd...> — passes when cmd exits nonzero
assert_fail() { local d="$1"; shift; it "$d"; if "$@" >/dev/null 2>&1; then no "$d — command unexpectedly succeeded: $*"; else ok; fi; }

# --- container lifecycle helpers ----------------------------------------------
cleanup() {
  local ids; ids="$(docker ps -aq --filter "label=$LABEL" 2>/dev/null)"
  [ -n "$ids" ] && docker rm -f $ids >/dev/null 2>&1 || true
}

# wait_stopped <name> <max_halfseconds> -> echoes exit code, empty if still running
wait_stopped() {
  local name="$1" tries="${2:-16}" i st
  for ((i=0; i<tries; i++)); do
    st="$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null || echo true)"
    if [ "$st" = "false" ]; then
      docker inspect -f '{{.State.ExitCode}}' "$name" 2>/dev/null
      return 0
    fi
    sleep 0.5
  done
  echo ""
}

report() {
  local rc=0; [ "$FAIL" -gt 0 ] && rc=1
  cleanup
  echo
  echo "${C_D}── $(basename "${0:-suite}"):${C_0} ${C_G}${PASS} passed${C_0}, ${C_R}${FAIL} failed${C_0}, ${C_Y}${SKIP} skipped${C_0}"
  exit "$rc"
}

require_image() {
  # Use `image ls -q` rather than `image inspect`: with the containerd image
  # store, inspect-by-tag can miss an image that `docker run` resolves fine.
  if [ -z "$(docker image ls -q "$IMAGE" 2>/dev/null)" ]; then
    echo "${C_R}FATAL${C_0}: image '$IMAGE' not found — build it first:  ./sandbox build" >&2
    exit 2
  fi
}

require_image
trap report EXIT
