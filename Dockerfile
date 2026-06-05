# syntax=docker/dockerfile:1

# --- Base image (pinned by digest for reproducible builds) -----------------
# Multi-arch index digest for node:22-bookworm-slim (covers linux/amd64 +
# linux/arm64/v8), captured 2026-06-05. Pinning the digest means the base never
# silently drifts between builds. To refresh:
#   docker buildx imagetools inspect node:22-bookworm-slim   # copy "Digest:"
ARG NODE_IMAGE=node:22-bookworm-slim@sha256:7af03b14a13c8cdd38e45058fd957bf00a72bbe17feac43b1c15a689c029c732
FROM ${NODE_IMAGE}

# --- System packages -------------------------------------------------------
# iptables/ipset/dnsutils: egress firewall. gosu: drop root -> agent.
# Note: sudo is intentionally NOT installed — the agent must not be able to escalate.
RUN apt-get update && apt-get install -y --no-install-recommends \
        git \
        ripgrep \
        curl \
        ca-certificates \
        jq \
        python3 \
        python3-pip \
        python3-venv \
        iptables \
        ipset \
        dnsutils \
        iproute2 \
        gosu \
        less \
        vim-tiny \
        procps \
        tini \
    && rm -rf /var/lib/apt/lists/*

# --- AI agent CLIs (global, version-pinned) --------------------------------
# Pinned to exact versions so builds are reproducible and a surprise upstream
# release never silently enters the sandbox. Bump these (and rebuild) to update;
# override at build time with e.g. --build-arg CLAUDE_CODE_VERSION=x.y.z.
ARG CLAUDE_CODE_VERSION=2.1.165
ARG CODEX_VERSION=0.137.0
ARG GEMINI_CLI_VERSION=0.45.1
RUN npm install -g \
        @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION} \
        @openai/codex@${CODEX_VERSION} \
        @google/gemini-cli@${GEMINI_CLI_VERSION} \
    && npm cache clean --force

# --- Non-root user ---------------------------------------------------------
ARG AGENT_UID=1001
ARG AGENT_GID=1001
RUN groupadd -g ${AGENT_GID} agent \
    && useradd -m -u ${AGENT_UID} -g ${AGENT_GID} -s /bin/bash agent \
    && mkdir -p /home/agent/.claude /home/agent/.codex /home/agent/.gemini /home/agent/.config \
    && chown -R agent:agent /home/agent
# These credential/config dirs are created here so they seed the persistent
# home volume on first run already owned by the agent — the entrypoint then
# needs no mkdir/chown into the volume (and thus no DAC_OVERRIDE/CHOWN caps).

# --- Shell ergonomics + bypass-mode aliases --------------------------------
# Placed in /etc/bash.bashrc (sourced by interactive non-login bash) so they
# always reflect the current image even if the home volume is older.
# The bypass flags are safe here precisely BECAUSE this is the sandbox.
RUN cat >> /etc/bash.bashrc <<'EOF'

# ===== AI sandbox =====
alias claude='claude --dangerously-skip-permissions'
alias codex='codex --dangerously-bypass-approvals-and-sandbox'
alias gemini='gemini --yolo'
# Use the raw, un-flagged binary with: command claude / command codex / command gemini
export PS1='\[\e[1;32m\]sandbox\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\]\$ '
if [ -t 1 ]; then
  cd /workspace 2>/dev/null || true
  echo "AI sandbox ready (egress-firewalled, non-root)."
  echo "Tools: claude / codex / gemini  — already aliased to their bypass/yolo modes."
  if [ -n "${SANDBOX_LOGIN:-}" ]; then
    echo
    echo "LOGIN MODE: authenticate each tool once (creds persist across runs):"
    echo "  claude   -> on first run it prompts to log in (/login)"
    echo "  codex login"
    echo "  gemini   -> prompts Google login"
    echo "  A browser opens on your Mac and redirects to http://localhost:${OAUTH_PORT:-54545}"
    echo "  If a tool offers to paste a code instead, use that."
  fi
fi
EOF

# --- Entrypoint / firewall scripts -----------------------------------------
COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY scripts/init-firewall.sh /usr/local/bin/init-firewall.sh
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/init-firewall.sh

WORKDIR /workspace

# PID 1 is provided by Compose's `init: true` (docker-init). The entrypoint runs
# as root (firewall + perms) then drops to the agent user.
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["bash"]
