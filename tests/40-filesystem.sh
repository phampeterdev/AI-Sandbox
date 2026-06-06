#!/usr/bin/env bash
# 40 · Filesystem isolation.
#
# The agent may write only /workspace (bind mount) and its own /home/agent; the
# rest of the container is read-only to it, no host paths leak in, and there is
# no docker socket to pivot through.
source "$(dirname "$0")/lib.sh"
suite "40 · filesystem isolation"

ws="$(mktemp -d)"
out="$("${SBX[@]}" -v "$ws":/workspace --entrypoint gosu "$IMAGE" agent bash -c '
  ( touch /workspace/probe   && echo WS_OK )   || echo WS_FAIL
  ( touch /home/agent/probe  && echo HOME_OK ) || echo HOME_FAIL
  ( touch /etc/probe 2>/dev/null && echo ETC_WRITABLE )  || echo ETC_RO
  ( touch /usr/probe 2>/dev/null && echo USR_WRITABLE )  || echo USR_RO
  ( touch /probe     2>/dev/null && echo ROOT_WRITABLE ) || echo ROOT_RO
  [ -e /Users ]               && echo USERS_PRESENT || echo USERS_ABSENT
  [ -e /var/run/docker.sock ] && echo SOCK_PRESENT  || echo SOCK_ABSENT
  [ -e /host ]                && echo HOST_PRESENT  || echo HOST_ABSENT
' 2>&1)"

assert_contains "$out" "WS_OK"        "/workspace is writable by the agent"
assert_contains "$out" "HOME_OK"      "/home/agent is writable by the agent"
assert_contains "$out" "ETC_RO"       "/etc is not writable by the agent"
assert_contains "$out" "USR_RO"       "/usr is not writable by the agent"
assert_contains "$out" "ROOT_RO"      "/ is not writable by the agent"
assert_contains "$out" "USERS_ABSENT" "host /Users is not visible inside the container"
assert_contains "$out" "SOCK_ABSENT"  "no docker socket is mounted (no daemon pivot)"
assert_contains "$out" "HOST_ABSENT"  "no stray /host mount"

# The bind mount is the ONLY bridge to the Mac: a file written inside surfaces out.
assert_ok "/workspace bind mount surfaces files on the host" test -e "$ws/probe"
rm -rf "$ws"
