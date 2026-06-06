#!/usr/bin/env bash
# 60 · Resource limits & zombie reaping.
#
# pids_limit / mem_limit / cpus contain a runaway agent, and PID-1 tini reaps
# orphaned processes (the reason for `init: true`).
source "$(dirname "$0")/lib.sh"
suite "60 · resource limits & reaping"

# cgroup v2 values reflect the configured limits. Use a small mem cap (512m) so
# the test never bumps into the host VM's capacity; we're testing the mechanism.
rflags=( --init --label "$LABEL" --cap-drop ALL
  --security-opt no-new-privileges --pids-limit 512 --memory 512m --cpus 2 )
vals="$(docker run --rm "${rflags[@]}" --entrypoint bash "$IMAGE" -c '
  echo "pids=$(cat /sys/fs/cgroup/pids.max 2>/dev/null)"
  echo "mem=$(cat /sys/fs/cgroup/memory.max 2>/dev/null)"
  echo "cpu=$(cat /sys/fs/cgroup/cpu.max 2>/dev/null)"
' 2>&1)"

assert_contains "$vals" "pids=512"      "pids_limit applied (cgroup pids.max)"
assert_contains "$vals" "mem=536870912" "mem_limit applied (cgroup memory.max = 512m)"
it "cpus applied (cgroup cpu.max)"
if printf '%s\n' "$vals" | grep -q "cpu=200000 100000"; then ok
elif printf '%s\n' "$vals" | grep -q "cpu=max"; then skip "cpu quota not enforced by this engine"
else no "expected cpu=200000 100000, got: $(printf '%s' "$vals" | grep '^cpu=')"; fi

# --- functional: pids_limit actually blocks a fork storm ----------------------
# Let the fork errors flow to the container's stderr and count them on the HOST.
# Counting inside the container can't work: at the pids cap there are no free
# slots, so the counting process (grep/wc) can't fork either — it would always
# report zero. The host has no such limit.
storm="$(docker run --rm --init --label "$LABEL" --cap-drop ALL \
  --security-opt no-new-privileges --pids-limit 32 --entrypoint bash "$IMAGE" \
  -c 'for i in $(seq 1 300); do sleep 5 & done' 2>&1)"
fails="$(printf '%s\n' "$storm" | grep -ciE 'resource temporarily|cannot allocate|fork')"
assert_ok "pids_limit blocks a fork storm (fork failures observed at limit 32)" test "${fails:-0}" -gt 0

# --- reaping: orphaned children are reaped by PID 1 (tini), no zombies linger --
zomb="$(docker run --rm --init --label "$LABEL" --cap-drop ALL \
  --security-opt no-new-privileges --pids-limit 512 --entrypoint bash "$IMAGE" -c '
    for i in 1 2 3 4 5; do ( sleep 0.2 & ) ; done   # double-fork → orphan reparented to PID 1
    sleep 1.5
    ps -eo stat= 2>/dev/null | grep -c "^Z"
' 2>&1)"
assert_eq "$(printf '%s' "$zomb" | tr -d '[:space:]')" "0" "tini (PID 1) reaps orphaned zombies — none linger"
