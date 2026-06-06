# Docker AI Sandbox — Design

**Date:** 2026-06-03
**Status:** Approved
**Goal:** Turn this folder into a Docker-based sandbox so that AI coding agents (Claude Code, OpenAI Codex CLI, Gemini CLI) can be run in their "dangerously bypass permissions" / autonomous modes while keeping the blast radius contained inside the container — protecting the host macOS machine.

## Problem

Running an AI agent with `--dangerously-skip-permissions` (Claude Code), `--dangerously-bypass-approvals-and-sandbox` (Codex), or `--yolo` (Gemini) lets the agent execute arbitrary commands without approval. On the host that is dangerous: the agent could delete files, read secrets, or exfiltrate data over the network. The fix is to run the agent inside a container that:

1. Can only touch a single designated workspace directory on the host.
2. Cannot reach arbitrary network destinations (data-exfiltration protection).
3. Runs as a non-root user with no capability to escalate or tamper with the sandbox itself.

## Chosen approach: single container + in-container egress firewall

One Docker image. At container start the entrypoint runs **as root** and:
1. Builds an `iptables` + `ipset` **default-DENY egress firewall** with a domain allowlist.
2. Fixes ownership of the mounted workspace and the persistent home volume.
3. Drops privileges to a non-root `agent` user (via `gosu`) to run the AI tools.

Because the `agent` user is non-root and has **no `sudo`**, it cannot modify the firewall or use the `NET_ADMIN` capability even though the container holds it — only the root entrypoint uses it, once, at startup. Claude Code also refuses to run `--dangerously-skip-permissions` as root, so non-root operation is required regardless.

### Rejected alternative: two-container gateway

A separate firewall/gateway container holding `NET_ADMIN`, with the agent container routed through it and holding zero extra capabilities. Marginally stronger isolation on paper, but more moving parts, more fragile OAuth callback handling, and little real gain because in the chosen approach the agent is already root-less and capability-less.

## Architecture

### Image (`Dockerfile`)
- Base: `node:22-bookworm-slim` (Node needed for all three CLIs).
- System packages: `git`, `ripgrep`, `curl`, `ca-certificates`, `jq`, `python3`, `python3-pip`, `iptables`, `ipset`, `dnsutils`, `gosu`, `less`, `vim-tiny`. `sudo` is intentionally **not** installed so the agent cannot escalate.
- Global npm installs: `@anthropic-ai/claude-code`, `@openai/codex`, `@google/gemini-cli`.
- Creates non-root user `agent` (home `/home/agent`), working dir `/workspace`.
- Bakes convenience shell aliases into the agent's `.bashrc`:
  - `claude` → `claude --dangerously-skip-permissions`
  - `codex` → `codex --dangerously-bypass-approvals-and-sandbox`
  - `gemini` → `gemini --yolo`
  - (raw binaries remain reachable via their full paths if the unflagged form is wanted.)

### Isolation / hardening (`docker-compose.yml`)
- `cap_drop: ALL`, then `cap_add: [NET_ADMIN, NET_RAW, SETUID, SETGID, KILL]`. `NET_ADMIN`/`NET_RAW` (firewall) and `SETUID`/`SETGID` (`gosu`'s privilege drop) are used only by the root entrypoint during init. `KILL` is held for the container's lifetime by PID 1 (docker-init/tini, see `init: true`): tini stays root while the agent runs as uid 1001, and without `CAP_KILL` a root process may not signal a different-uid process — so the first signal tini forwards (terminal resize, `SIGTERM` on shutdown, child reaping) fails with `EPERM` and tini dies fatally (`[FATAL tini (1)] Unexpected error when forwarding signal: 'Operation not permitted'`), killing the container. The agent still drops to **zero** capabilities after the `gosu` switch (verified: `CapEff: 0000000000000000`), and `no-new-privileges` prevents regaining any.
- `security_opt: ["no-new-privileges:true"]`.
- `pids_limit: 512`.
- Memory limit 4 GB, CPU limit 2 (configurable via `.env`).
- `init: true` for correct PID 1 / zombie reaping.
- `restart: "no"`.
- Mounts:
  - `./workspace → /workspace` (bind mount — the **only** host path exposed; the agent's code and outputs live here and persist on the Mac).
  - `agent-home` (named volume) → `/home/agent` (persists OAuth logins, CLI config, shell history across runs; Docker seeds it from the image contents on first run).
- **Not** mounted: host home directory, SSH keys, the Docker socket, or any other host path.
- Optional published port for the OAuth callback (default `54545`, configurable).

### Egress firewall (`scripts/init-firewall.sh`)
Default policy: DROP all outbound. Then allow:
- Loopback and established/related return traffic.
- DNS (UDP/TCP 53) to the container's resolver.
- HTTPS (443) only to the resolved IPs of an allowlist of domains, loaded into an `ipset`:
  - **Anthropic:** `api.anthropic.com`, `claude.ai`, `console.anthropic.com`, `statsig.anthropic.com`
  - **OpenAI / Codex:** `api.openai.com`, `auth.openai.com`, `chatgpt.com`
  - **Google / Gemini:** `generativelanguage.googleapis.com`, `cloudcode-pa.googleapis.com`, `accounts.google.com`, `oauth2.googleapis.com`
  - **Package registries:** `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org`, Debian mirrors (`deb.debian.org`, `security.debian.org`)
  - **GitHub:** `github.com`, `api.github.com`, `codeload.github.com`, `objects.githubusercontent.com`, `raw.githubusercontent.com`
- The allowlist is defined as an editable array at the top of the script so domains can be added later.
- The script verifies the firewall is active (a positive reachability test to an allowed host and a negative test to a blocked host) and fails loudly if misconfigured.

### Entrypoint (`scripts/entrypoint.sh`)
Runs as root:
1. Run `init-firewall.sh`.
2. `chown` `/workspace` and `/home/agent` to `agent` (best-effort; bind-mount ownership on macOS is handled by Docker Desktop).
3. Ensure credential/config dirs exist under `/home/agent`.
4. `exec gosu agent <command>` (default command: an interactive `bash`).

### Host wrapper (`sandbox`)
A small shell script for ergonomics (delegates to `docker compose`):
- `./sandbox build` — build/rebuild the image.
- `./sandbox` or `./sandbox shell` — open a firewalled interactive shell (cwd `/workspace`).
- `./sandbox login` — run the OAuth login flows with the callback port published; credentials persist in the `agent-home` volume.
- `./sandbox claude` / `./sandbox codex` / `./sandbox gemini` — launch a tool directly in bypass mode.
- `./sandbox rebuild` / `./sandbox clean` — convenience for image/volume lifecycle.

### Configuration (`.env` / `.env.example`)
- `SANDBOX_MEM` (default `4g`), `SANDBOX_CPUS` (default `2`).
- `OAUTH_PORT` (default `54545`).
- Optional API keys (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`) as a fallback to OAuth — passed through only if set. `.env` is gitignored.

## Authentication flow (OAuth, persisted)

Primary method is interactive OAuth login per tool, run once via `./sandbox login`; credentials are written into the `agent-home` named volume and reused on every subsequent run.

The wrinkle: OAuth flows open a browser on the Mac and redirect to `localhost:<port>`. The compose service publishes a fixed port (`OAUTH_PORT`) so that redirect reaches the container. The README documents the exact steps. If any tool's flow proves awkward in a container, the fallback is that tool's API key in `.env`. Both paths are wired so either works.

## File layout

```
AI-Sandbox/
├── Dockerfile
├── docker-compose.yml
├── sandbox                     # host wrapper (chmod +x)
├── .env.example
├── .env                        # gitignored, user-created
├── .gitignore
├── .dockerignore
├── scripts/
│   ├── entrypoint.sh           # root: firewall + perms → drop to agent
│   └── init-firewall.sh        # iptables/ipset egress allowlist
├── workspace/                  # the only host dir mounted into the container
│   └── .gitkeep
├── docs/superpowers/specs/
│   └── 2026-06-03-docker-ai-sandbox-design.md
└── README.md
```

## Security properties (summary)

- **Filesystem:** agent can only modify `./workspace`; the rest of macOS is invisible.
- **Network:** default-deny egress; only the AI providers, package registries, and GitHub are reachable. Exfiltration to an arbitrary host is blocked.
- **Privilege:** agent runs non-root, no `sudo`, `no-new-privileges`, all capabilities dropped except the few the root entrypoint needs during init (firewall + privilege drop) plus `KILL` for PID-1 tini's signal forwarding; the agent process itself holds none of them.
- **No host trust handoff:** no Docker socket, no SSH keys, no host home mounted.
- **Persistence:** logins and config persist (named volume); work persists (workspace bind mount); the container itself is disposable.

## Out of scope (YAGNI)

- `aider` (not requested).
- Read-only root filesystem (adds friction with package installs; can be added later).
- A separate gateway container (rejected above).
- Seccomp/AppArmor custom profiles beyond Docker defaults (can be layered on later).

## Verification plan

1. `./sandbox build` succeeds.
2. Inside the container: `whoami` → `agent`; `id` shows non-root; `sudo -n true` fails.
3. Firewall: `curl https://api.anthropic.com` connects (TLS handshake), `curl https://example.com` times out / is rejected.
4. `/workspace` is writable; attempting to write outside (e.g. `/etc`, host paths) is not possible.
5. `./sandbox login` completes an OAuth flow and the login survives a container restart.
6. Each CLI launches in its bypass mode.
