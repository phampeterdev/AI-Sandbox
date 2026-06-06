#!/usr/bin/env bash
# 50 · Home-volume persistence.
#
# Logins/config/history live in the agent-home named volume and must survive
# across container runs (the container itself is disposable). Uses a throwaway
# volume so the real agent-home is never touched.
source "$(dirname "$0")/lib.sh"
suite "50 · home-volume persistence"

vol="sbxhome-${RUN_ID}"
token="persisted-${RUN_ID}"
docker volume rm "$vol" >/dev/null 2>&1 || true
docker volume create "$vol" >/dev/null

# Run 1: write a marker into the persisted home.
"${SBX[@]}" -v "$vol":/home/agent --entrypoint gosu "$IMAGE" agent \
  bash -c "echo '$token' > /home/agent/marker.txt" >/dev/null 2>&1

# Run 2: a brand-new container on the same volume must see it.
got="$("${SBX[@]}" -v "$vol":/home/agent --entrypoint gosu "$IMAGE" agent \
  cat /home/agent/marker.txt 2>&1)"

docker volume rm "$vol" >/dev/null 2>&1 || true

assert_eq "$got" "$token" "a file written in run 1 is readable in run 2 via the home volume"
