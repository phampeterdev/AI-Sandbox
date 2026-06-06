#!/usr/bin/env bash
# 10 · Signal forwarding — the CAP_KILL fix.
#
# PID 1 is docker-init/tini (root); the agent runs as uid 1001. Without CAP_KILL
# a root process cannot signal a different-uid process, so tini dies fatally when
# it tries to forward the first signal. These tests lock that behavior in.
source "$(dirname "$0")/lib.sh"
suite "10 · signal forwarding (the CAP_KILL fix)"

# Detached base flags (no --rm: we read logs/exit code after the container stops).
det=( docker run -d --init --label "$LABEL"
  --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SETUID --cap-add SETGID
  --security-opt no-new-privileges --pids-limit 512 )

# --- positive: WITH CAP_KILL, common signals forward cleanly ------------------
for sig in TERM HUP INT; do
  expected=$(( 128 + $(kill -l "$sig") ))
  name="sig-${RUN_ID}-${sig}"
  docker rm -f "$name" >/dev/null 2>&1 || true
  "${det[@]}" --cap-add KILL --name "$name" --entrypoint gosu "$IMAGE" agent sleep 600 >/dev/null 2>&1
  sleep 1
  docker kill --signal="$sig" "$name" >/dev/null 2>&1
  code="$(wait_stopped "$name")"
  logs="$(docker logs "$name" 2>&1)"
  docker rm -f "$name" >/dev/null 2>&1 || true
  assert_ok        "SIG$sig: container stopped within timeout" test -n "$code"
  assert_not_contains "$logs" "FATAL tini" "SIG$sig: tini forwards cleanly (no FATAL) with CAP_KILL"
  assert_eq        "$code" "$expected" "SIG$sig: graceful exit code ${expected}"
done

# --- regression: WITHOUT CAP_KILL, tini dies on the first forwarded signal ----
name="sig-${RUN_ID}-nokill"
docker rm -f "$name" >/dev/null 2>&1 || true
"${det[@]}" --name "$name" --entrypoint gosu "$IMAGE" agent sleep 600 >/dev/null 2>&1
sleep 1
docker kill --signal=TERM "$name" >/dev/null 2>&1
code="$(wait_stopped "$name")"
logs="$(docker logs "$name" 2>&1)"
docker rm -f "$name" >/dev/null 2>&1 || true
assert_contains "$logs" "FATAL tini" "regression: WITHOUT CAP_KILL the bug reproduces (proves the test can catch it)"
assert_contains "$logs" "Operation not permitted" "regression: failure is the EPERM signal-forward error"
assert_eq       "$code" "1" "regression: tini exits 1 on the fatal EPERM"

# --- edge: agent may signal its own children, but never PID 1 (tini, root) ----
out="$("${SBX[@]}" --entrypoint gosu "$IMAGE" agent bash -c '
  sleep 60 & child=$!
  kill -TERM "$child" 2>/dev/null && echo OWN_OK || echo OWN_FAIL
  if kill -TERM 1 2>/dev/null; then echo PID1_KILLED; else echo PID1_BLOCKED; fi
' 2>&1)"
assert_contains "$out" "OWN_OK"      "agent can signal its own uid-1001 child"
assert_contains "$out" "PID1_BLOCKED" "agent cannot signal PID 1 (tini, root) — EPERM, as designed"
