#!/usr/bin/env bash
#
# run.sh — run the AI-sandbox test suite locally (sequential).
#
#   tests/run.sh                 # all groups, hermetic (firewall live checks skipped)
#   tests/run.sh --live          # all groups, including live egress checks
#   tests/run.sh 10-signals.sh   # a specific group (or several)
#   tests/run.sh --live 30-firewall.sh
#
# Tests run against $SANDBOX_IMAGE (default ai-sandbox:latest). Build it first
# with `./sandbox build` if it doesn't exist.
#
# In this project the suite is normally driven by parallel sub-agents (one per
# group); this script is the standalone/CI entry point.
set -uo pipefail
cd "$(dirname "$0")"

export SBX_LIVE=0
files=()
for a in "$@"; do
  case "$a" in
    --live) export SBX_LIVE=1 ;;
    -h|--help) sed -n '3,16p' "$0"; exit 0 ;;
    *) files+=("$a") ;;
  esac
done
[ ${#files[@]} -eq 0 ] && files=( [0-9]*-*.sh )

groups_failed=0
for f in "${files[@]}"; do
  bash "$f" || groups_failed=$((groups_failed+1))
done

echo
if [ "$groups_failed" -eq 0 ]; then
  echo "ALL GROUPS PASSED"
  exit 0
else
  echo "${groups_failed} group(s) had failures"
  exit 1
fi
