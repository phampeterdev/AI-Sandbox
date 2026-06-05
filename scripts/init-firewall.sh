#!/usr/bin/env bash
#
# init-firewall.sh — default-DENY egress firewall with a domain allowlist.
#
# Runs once, as root, from the entrypoint. After this runs the container can
# only open outbound connections to the allowlisted domains below (plus DNS and
# loopback), over BOTH IPv4 and IPv6. Everything else is dropped, so an
# autonomous agent cannot exfiltrate data to, or pull payloads from, an
# arbitrary host. The IPv4 (iptables) and IPv6 (ip6tables) stacks are
# firewalled identically; if the kernel exposes no IPv6 stack the v6 rules are
# skipped (there is then nothing to exfiltrate over).
#
# INPUT is left permissive on purpose: nothing from the internet can reach the
# container (Docker only forwards explicitly-published ports), and keeping INPUT
# open avoids breaking the OAuth-callback port. The protection that matters for
# blast radius is the OUTPUT allowlist.
#
# IMPORTANT: only the *filter* table is flushed (for both iptables and
# ip6tables). Docker's embedded DNS (127.0.0.11) and published-port forwarding
# live in the *nat* table and must be left intact, or name resolution and the
# OAuth port break.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Editable allowlist. Add a domain here and restart to permit it.
# ---------------------------------------------------------------------------
ALLOWED_DOMAINS=(
  # Anthropic / Claude
  api.anthropic.com
  claude.ai
  console.anthropic.com
  statsig.anthropic.com
  # OpenAI / Codex
  api.openai.com
  auth.openai.com
  chatgpt.com
  # Google / Gemini
  generativelanguage.googleapis.com
  cloudcode-pa.googleapis.com
  accounts.google.com
  oauth2.googleapis.com
  # Package registries
  registry.npmjs.org
  pypi.org
  files.pythonhosted.org
  deb.debian.org
  security.debian.org
  # GitHub
  github.com
  api.github.com
  codeload.github.com
  objects.githubusercontent.com
  raw.githubusercontent.com
)

log() { echo "[firewall] $*"; }

# ---------------------------------------------------------------------------
# 1. Resolve the allowlist FIRST, while networking is fully intact.
# ---------------------------------------------------------------------------
log "resolving allowlist (A + AAAA)..."
declare -a ALLOW_IPS_V4=()
declare -a ALLOW_IPS_V6=()
resolved_any=0
for domain in "${ALLOWED_DOMAINS[@]}"; do
  v4="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u || true)"
  # AAAA records; drop any IPv4-mapped (::ffff:…) entries getent may emit, as
  # those are not valid members of an inet6 ipset.
  v6="$(getent ahostsv6 "$domain" 2>/dev/null | awk '{print $1}' | grep -v '^::ffff:' | sort -u || true)"
  if [ -z "$v4" ] && [ -z "$v6" ]; then
    log "WARNING: could not resolve $domain"
    continue
  fi
  while read -r ip; do
    [ -z "$ip" ] && continue
    ALLOW_IPS_V4+=("$ip"); resolved_any=1
  done <<< "$v4"
  while read -r ip; do
    [ -z "$ip" ] && continue
    ALLOW_IPS_V6+=("$ip"); resolved_any=1
  done <<< "$v6"
done

if [ "$resolved_any" = "0" ]; then
  log "FATAL: resolved zero allowlist domains (DNS broken?)"
  exit 1
fi

# ---------------------------------------------------------------------------
# 2. Apply rules. Flush ONLY the filter table (never nat/mangle).
# ---------------------------------------------------------------------------
log "applying egress allowlist (IPv4: ${#ALLOW_IPS_V4[@]}, IPv6: ${#ALLOW_IPS_V6[@]})..."

# Is there an IPv6 stack to firewall? enable_ipv6 on the compose network gives
# the container a v6 address; a kernel without IPv6 makes ip6tables unusable.
# When usable we MUST lock it down (fail-closed); when absent there is no v6
# path to exfiltrate over, so skipping is safe.
HAVE_IP6=1
if ! command -v ip6tables >/dev/null 2>&1 || ! ip6tables -S >/dev/null 2>&1; then
  HAVE_IP6=0
  log "ip6tables unusable — no IPv6 stack, applying IPv4 rules only"
fi

iptables -F
iptables -X 2>/dev/null || true
if [ "$HAVE_IP6" = "1" ]; then
  ip6tables -F
  ip6tables -X 2>/dev/null || true
fi

# ipset: one set per address family, with graceful fallback to per-IP rules.
USE_IPSET=1
USE_IPSET6=0
ipset destroy allowed-domains 2>/dev/null || true
ipset destroy allowed-domains-v6 2>/dev/null || true
if ! command -v ipset >/dev/null 2>&1 \
   || ! ipset create allowed-domains hash:ip family inet hashsize 4096 maxelem 65536 2>/dev/null; then
  USE_IPSET=0
  log "ipset unavailable — falling back to per-IP rules"
fi
if [ "$USE_IPSET" = "1" ] && [ "$HAVE_IP6" = "1" ]; then
  if ipset create allowed-domains-v6 hash:ip family inet6 hashsize 4096 maxelem 65536 2>/dev/null; then
    USE_IPSET6=1
  fi
fi

allow_ip4() {
  local ip="$1"
  if [ "$USE_IPSET" = "1" ]; then
    ipset add allowed-domains "$ip" 2>/dev/null || true
  else
    iptables -A OUTPUT -p tcp -d "$ip" --dport 443 -j ACCEPT 2>/dev/null || true
    iptables -A OUTPUT -p tcp -d "$ip" --dport 80  -j ACCEPT 2>/dev/null || true
  fi
}
allow_ip6() {
  local ip="$1"
  if [ "$USE_IPSET6" = "1" ]; then
    ipset add allowed-domains-v6 "$ip" 2>/dev/null || true
  else
    ip6tables -A OUTPUT -p tcp -d "$ip" --dport 443 -j ACCEPT 2>/dev/null || true
    ip6tables -A OUTPUT -p tcp -d "$ip" --dport 80  -j ACCEPT 2>/dev/null || true
  fi
}
for ip in "${ALLOW_IPS_V4[@]}"; do allow_ip4 "$ip"; done
if [ "$HAVE_IP6" = "1" ]; then
  for ip in "${ALLOW_IPS_V6[@]}"; do allow_ip6 "$ip"; done
fi

# --- Baseline allows (IPv4) ---
iptables -A INPUT  -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT                                  # covers DNS at 127.0.0.11
iptables -A INPUT  -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT                      # DNS
iptables -A OUTPUT -p tcp --dport 53 -j ACCEPT
if [ "$USE_IPSET" = "1" ]; then
  iptables -A OUTPUT -p tcp -m set --match-set allowed-domains dst --dport 443 -j ACCEPT
  iptables -A OUTPUT -p tcp -m set --match-set allowed-domains dst --dport 80  -j ACCEPT
fi

# Default policies: deny egress, allow inbound (see header note).
iptables -P INPUT ACCEPT
iptables -P FORWARD DROP
iptables -P OUTPUT DROP

# --- Baseline allows (IPv6), mirroring IPv4 ---
if [ "$HAVE_IP6" = "1" ]; then
  ip6tables -A INPUT  -i lo -j ACCEPT
  ip6tables -A OUTPUT -o lo -j ACCEPT
  ip6tables -A INPUT  -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  ip6tables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  # ICMPv6 is mandatory on IPv6: Neighbor Discovery, Router Advertisements and
  # Path-MTU Discovery all ride on it. Without these allows, OUTPUT DROP kills
  # link-layer reachability and IPv6 silently stops working.
  ip6tables -A INPUT  -p ipv6-icmp -j ACCEPT
  ip6tables -A OUTPUT -p ipv6-icmp -j ACCEPT
  ip6tables -A OUTPUT -p udp --dport 53 -j ACCEPT                   # DNS
  ip6tables -A OUTPUT -p tcp --dport 53 -j ACCEPT
  if [ "$USE_IPSET6" = "1" ]; then
    ip6tables -A OUTPUT -p tcp -m set --match-set allowed-domains-v6 dst --dport 443 -j ACCEPT
    ip6tables -A OUTPUT -p tcp -m set --match-set allowed-domains-v6 dst --dport 80  -j ACCEPT
  fi

  ip6tables -P INPUT ACCEPT
  ip6tables -P FORWARD DROP
  ip6tables -P OUTPUT DROP
fi

# ---------------------------------------------------------------------------
# 3. Verify the safety contract.
# ---------------------------------------------------------------------------
log "verifying..."

# Positive: an allowed endpoint must be reachable (TLS connect; 401/403 is fine).
if curl -sS --max-time 10 -o /dev/null https://api.anthropic.com/ 2>/dev/null; then
  log "OK: api.anthropic.com reachable"
else
  log "WARNING: api.anthropic.com not reachable right now (CDN IP drift or transient)"
fi

# Negative: a non-allowed endpoint MUST be blocked. This is the safety contract.
if curl -sS --max-time 5 -o /dev/null https://example.com/ 2>/dev/null; then
  log "ERROR: example.com is reachable but should be blocked — failing closed."
  exit 1
fi
log "OK: example.com correctly blocked"

# Negative (IPv6): if a v6 stack exists, a non-allowlisted host MUST be blocked
# over IPv6 too. A failed connect (firewall OR no v6 route) counts as blocked;
# only an actual success means the v6 allowlist has a hole, so fail closed.
if [ "$HAVE_IP6" = "1" ]; then
  if curl -6 -sS --max-time 5 -o /dev/null https://example.com/ 2>/dev/null; then
    log "ERROR: example.com reachable over IPv6 but should be blocked — failing closed."
    exit 1
  fi
  log "OK: IPv6 egress firewalled (example.com blocked over v6)"
fi

log "active."
