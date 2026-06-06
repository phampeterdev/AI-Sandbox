#!/usr/bin/env bash
# 30 · Egress firewall (default-deny + allowlist).
#
# Rule inspection runs the REAL init-firewall.sh as root (reading iptables needs
# CAP_NET_ADMIN). Live egress assertions (allowlisted reachable / others blocked)
# run as the agent and are gated behind SBX_LIVE=1.
source "$(dirname "$0")/lib.sh"
suite "30 · egress firewall"

# --- rule inspection: run the real script as root, then dump the state --------
fw="$("${SBX[@]}" --entrypoint bash "$IMAGE" -c '
  /usr/local/bin/init-firewall.sh >/tmp/fw.log 2>&1; echo "INIT_RC=$?"
  echo "=== iptables ==="; iptables -S 2>&1
  echo "=== ipset ===";    ipset list allowed-domains 2>&1 | grep -E "Name:|Type:|Number of entries:"
  echo "=== ip6 ===";      ip6tables -S 2>&1
  echo "=== end ==="
' 2>&1)"

assert_contains "$fw" "INIT_RC=0"      "init-firewall.sh completes (fails closed otherwise)"
assert_contains "$fw" "-P OUTPUT DROP" "default egress policy is DROP"
assert_contains "$fw" "-P FORWARD DROP" "FORWARD policy is DROP"
assert_contains "$fw" "-P INPUT ACCEPT" "INPUT left permissive (published-port/OAuth path)"
assert_contains "$fw" "--dport 53"     "DNS egress is allowed"
assert_contains "$fw" "Name: allowed-domains" "allowlist ipset is created"
members="$(printf '%s\n' "$fw" | awk '/Number of entries:/{print $4; exit}')"
assert_ok "allowlist ipset is populated (>0 resolved IPs)" test "${members:-0}" -gt 0

# IPv6 mirror — only when the test network actually has a v6 stack.
ip6="$(printf '%s\n' "$fw" | sed -n '/=== ip6 ===/,/=== end ===/p')"
it "IPv6 egress policy is DROP (mirrors IPv4)"
if printf '%s\n' "$ip6" | grep -q -- '-P OUTPUT DROP'; then ok
else skip "no IPv6 stack on the default bridge"; fi

# --- compose-config drift guard (hermetic; protects the prod posture) ---------
cfg="$(cd "$PROJECT_DIR" && docker compose config 2>/dev/null)"
assert_contains "$cfg" "KILL"               "compose grants CAP_KILL (guards the fix against regression)"
assert_contains "$cfg" "no-new-privileges"  "compose sets no-new-privileges"
caps_dropped="$(printf '%s\n' "$cfg" | sed -n '/cap_drop:/,/cap_add:/p')"
assert_contains "$caps_dropped" "ALL"       "compose drops ALL capabilities by default"

# --- fail-closed: if firewall setup fails, the container must NOT start --------
stub="$(mktemp)"
printf '#!/bin/sh\necho "[fake-firewall] simulated failure"; exit 1\n' > "$stub"
chmod +x "$stub"
fc="$("${SBX[@]}" -v "$stub":/usr/local/bin/init-firewall.sh:ro "$IMAGE" bash -c 'echo SHOULD_NOT_REACH' 2>&1)"
rm -f "$stub"
assert_contains     "$fc" "refusing to start unprotected" "fail-closed: entrypoint aborts when firewall setup fails"
assert_not_contains "$fc" "SHOULD_NOT_REACH"              "fail-closed: agent command never runs if the firewall is down"

# --- live egress (gated): allowlisted reachable, others blocked ---------------
if [ "$LIVE" = "1" ]; then
  allow="$("${SBX[@]}" "$IMAGE" bash -c 'curl -sS -o /dev/null -w "http=%{http_code}" --max-time 20 https://api.anthropic.com/; echo " rc=$?"' 2>&1)"
  assert_contains "$allow" "rc=0" "[live] allowlisted api.anthropic.com is reachable"
  block="$("${SBX[@]}" "$IMAGE" bash -c 'curl -sS -o /dev/null --max-time 8 https://example.com/; echo "rc=$?"' 2>&1)"
  assert_not_contains "$block" "rc=0" "[live] non-allowlisted example.com is blocked"
else
  it "[live] allowlisted reachable / non-allowlisted blocked"; skip "set SBX_LIVE=1 (or run.sh --live)"
fi
