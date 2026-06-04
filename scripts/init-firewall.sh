#!/usr/bin/env bash
#
# init-firewall.sh — default-DENY egress firewall with a domain allowlist.
#
# Runs once, as root, from the entrypoint. After this runs the container can
# only open outbound connections to the allowlisted domains below (plus DNS and
# loopback). Everything else is dropped, so an autonomous agent cannot exfiltrate
# data to, or pull payloads from, an arbitrary host.
#
# INPUT is left permissive on purpose: nothing from the internet can reach the
# container (Docker only forwards explicitly-published ports), and keeping INPUT
# open avoids breaking the OAuth-callback port. The protection that matters for
# blast radius is the OUTPUT allowlist.
#
# IMPORTANT: only the *filter* table is flushed. Docker's embedded DNS
# (127.0.0.11) and published-port forwarding live in the *nat* table and must be
# left intact, or name resolution and the OAuth port break.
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
log "resolving allowlist..."
declare -a ALLOW_IPS=()
resolved_any=0
for domain in "${ALLOWED_DOMAINS[@]}"; do
  ips="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u || true)"
  if [ -z "$ips" ]; then
    log "WARNING: could not resolve $domain"
    continue
  fi
  while read -r ip; do
    [ -z "$ip" ] && continue
    ALLOW_IPS+=("$ip")
    resolved_any=1
  done <<< "$ips"
done

if [ "$resolved_any" = "0" ]; then
  log "FATAL: resolved zero allowlist domains (DNS broken?)"
  exit 1
fi

# ---------------------------------------------------------------------------
# 2. Apply rules. Flush ONLY the filter table (never nat/mangle).
# ---------------------------------------------------------------------------
log "applying egress allowlist (${#ALLOW_IPS[@]} IPs)..."
iptables -F
iptables -X 2>/dev/null || true

# ipset (with graceful fallback to per-IP iptables rules)
USE_IPSET=1
ipset destroy allowed-domains 2>/dev/null || true
if ! command -v ipset >/dev/null 2>&1 \
   || ! ipset create allowed-domains hash:ip family inet hashsize 4096 maxelem 65536 2>/dev/null; then
  USE_IPSET=0
  log "ipset unavailable — falling back to per-IP iptables rules"
fi

allow_ip() {
  local ip="$1"
  if [ "$USE_IPSET" = "1" ]; then
    ipset add allowed-domains "$ip" 2>/dev/null || true
  else
    iptables -A OUTPUT -p tcp -d "$ip" --dport 443 -j ACCEPT 2>/dev/null || true
    iptables -A OUTPUT -p tcp -d "$ip" --dport 80  -j ACCEPT 2>/dev/null || true
  fi
}
for ip in "${ALLOW_IPS[@]}"; do allow_ip "$ip"; done

# Baseline allows.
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

log "active."
