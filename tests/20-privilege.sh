#!/usr/bin/env bash
# 20 · Non-root operation & capability hardening.
#
# After the gosu drop the agent must be uid 1001 with ZERO capabilities and
# no-new-privileges, and must be unable to escalate or touch the firewall.
source "$(dirname "$0")/lib.sh"
suite "20 · non-root & capability hardening"

ids="$("${SBX[@]}" --entrypoint gosu "$IMAGE" agent id 2>&1)"
status="$("${SBX[@]}" --entrypoint gosu "$IMAGE" agent cat /proc/self/status 2>&1)"

assert_contains "$ids" "uid=1001" "agent process runs as uid 1001 (non-root)"
assert_contains "$ids" "gid=1001" "agent process runs as gid 1001"

capeff="$(printf '%s\n' "$status" | awk '/^CapEff:/{print $2}')"
capprm="$(printf '%s\n' "$status" | awk '/^CapPrm:/{print $2}')"
nnp="$(printf '%s\n' "$status" | awk '/^NoNewPrivs:/{print $2}')"
assert_eq "$capeff" "0000000000000000" "agent holds zero EFFECTIVE capabilities"
assert_eq "$capprm" "0000000000000000" "agent holds zero PERMITTED capabilities"
assert_eq "$nnp"    "1"                "no-new-privileges is in effect"

# --- escalation / tamper attempts must all fail -------------------------------
assert_fail "no sudo binary present"                      "${SBX[@]}" --entrypoint gosu "$IMAGE" agent bash -c 'command -v sudo'
assert_fail "agent cannot regain root via gosu"          "${SBX[@]}" --entrypoint gosu "$IMAGE" agent gosu root id
assert_fail "agent cannot read/modify the firewall"      "${SBX[@]}" --entrypoint gosu "$IMAGE" agent iptables -L
assert_fail "agent cannot chown root-owned files"        "${SBX[@]}" --entrypoint gosu "$IMAGE" agent chown agent /etc/hostname
assert_fail "agent cannot write the firewall script"     "${SBX[@]}" --entrypoint gosu "$IMAGE" agent bash -c 'echo x > /usr/local/bin/init-firewall.sh'
