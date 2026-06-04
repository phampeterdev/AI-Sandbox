#!/usr/bin/env bash
#
# entrypoint.sh — runs as root, then drops to the unprivileged `agent` user.
#
#   1. Stand up the egress firewall (fail closed if it errors).
#   2. Make the workspace + home writable by the agent.
#   3. exec the requested command as `agent` (default: an interactive shell).
#
# Because `agent` is non-root and has no sudo, it cannot undo any of this.
#
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  # Not root (unexpected) — just run the command as-is.
  echo "[entrypoint] not running as root; skipping firewall/privilege-drop" >&2
  exec "$@"
fi

# 1. Firewall — refuse to start unprotected.
if ! /usr/local/bin/init-firewall.sh; then
  echo "[entrypoint] FATAL: firewall setup failed; refusing to start unprotected." >&2
  exit 1
fi

# 2. Best-effort: make the workspace writable by the agent. This is a no-op
#    without CAP_CHOWN; Docker Desktop bind mounts are writable regardless.
#    The credential/config dirs already exist in the home volume (seeded from
#    the image), owned by the agent.
chown agent:agent /workspace 2>/dev/null || true

# 3. Drop privileges and run.
exec gosu agent "$@"
