# AI Agent Docker Sandbox

Run Claude Code, OpenAI Codex, or Gemini CLI in their **autonomous / "dangerously
bypass permissions" modes** without putting your Mac at risk. The agent runs
inside a Docker container that:

- can only read/write the local **`workspace/`** folder — the rest of macOS is invisible;
- has a **default-deny network egress firewall** — it can reach the AI providers,
  package registries, and GitHub, and **nothing else** (no data exfiltration to
  arbitrary hosts);
- runs as a **non-root user with no `sudo`** and almost all Linux capabilities dropped.

Put your project inside `workspace/`, let the agent loose, and the blast radius
stays in the container.

---

## Requirements

- Docker Desktop (running). Tested with Docker 29.x on Apple Silicon.

## Quick start

```bash
# 1. Build the image (first time, ~a few minutes)
./sandbox build

# 2. Log in to the tools once (creds persist across runs)
./sandbox login

# 3. Drop your code into ./workspace, then open a sandboxed shell
./sandbox
# inside the container:
#   claude        # = claude --dangerously-skip-permissions
#   codex         # = codex --dangerously-bypass-approvals-and-sandbox
#   gemini        # = gemini --yolo
```

Or launch a tool directly:

```bash
./sandbox claude        # starts Claude Code in skip-permissions mode
./sandbox codex
./sandbox gemini
```

## `./sandbox` commands

| Command            | What it does |
|--------------------|--------------|
| `./sandbox build`  | Build / update the image |
| `./sandbox rebuild`| Rebuild from scratch (no cache) |
| `./sandbox`        | Open a firewalled shell in `/workspace` (default) |
| `./sandbox login`  | Open a shell with the OAuth port published + login hints |
| `./sandbox claude` | Run Claude Code in `--dangerously-skip-permissions` |
| `./sandbox codex`  | Run Codex in `--dangerously-bypass-approvals-and-sandbox` |
| `./sandbox gemini` | Run Gemini in `--yolo` |
| `./sandbox clean`  | Stop and **delete** the persistent volume (logins + history) |
| `./sandbox <cmd>`  | Run any command inside the sandbox |

## Authentication

Primary method is interactive OAuth / subscription login, done once via
`./sandbox login`. Credentials are written to a persistent Docker volume
(`agent-home`) and reused on every later run.

The login flow opens a browser **on your Mac** and redirects to
`http://localhost:54545` (configurable via `OAUTH_PORT`). The sandbox publishes
that port on `127.0.0.1` so the redirect reaches the container. If a tool offers
to **paste a code** instead of using a redirect, that works too and needs no port.

**API-key fallback.** If OAuth is awkward for any tool, copy `.env.example` to
`.env` and set that tool's key (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`,
`GEMINI_API_KEY`). Keys in `.env` are passed into the container; `.env` is gitignored.

## Configuration (`.env`)

| Variable        | Default | Meaning |
|-----------------|---------|---------|
| `SANDBOX_MEM`   | `4g`    | Container memory limit |
| `SANDBOX_CPUS`  | `2`     | Container CPU limit |
| `OAUTH_PORT`    | `54545` | Localhost port for the OAuth redirect |
| `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` / `GEMINI_API_KEY` | empty | Optional API-key auth |

## How the sandboxing works

- **Filesystem:** only `./workspace` is bind-mounted (at `/workspace`). No host
  home, no SSH keys, no Docker socket. A separate named volume holds the agent's
  config/credentials so the rest of the container stays disposable.
- **Network:** at startup the root entrypoint runs `scripts/init-firewall.sh`,
  which sets egress policy to DROP and allows outbound only to the resolved IPs
  of an allowlist (see the top of that file). The container is **dual-stack**
  (`enable_ipv6` on its Docker network), and IPv4 (`iptables`) and IPv6
  (`ip6tables`) are firewalled identically — v6 egress works but is held to the
  same allowlist, so it can't be used to slip past the filter. It verifies on
  boot that an allowed host connects and a blocked host (`example.com`) is
  unreachable over **both v4 and v6** — if the block fails, the container
  **refuses to start**.
- **Privilege:** the entrypoint sets up the firewall as root, then drops to the
  non-root `agent` user via `gosu`. `agent` has no `sudo`, so it cannot alter the
  firewall. `cap_drop: ALL` + `no-new-privileges` + a PID limit further contain it.

### Allowing another domain

Edit the `ALLOWED_DOMAINS` array at the top of `scripts/init-firewall.sh`, then
`./sandbox rebuild` (or just restart — the firewall re-runs each start).

### Updating the AI CLIs

The three CLIs and the base image are **version-pinned** in the `Dockerfile`
(via `CLAUDE_CODE_VERSION` / `CODEX_VERSION` / `GEMINI_CLI_VERSION` and a
digest-pinned `node:22-bookworm-slim`) so builds are reproducible and no
surprise upstream release silently enters the sandbox. To update, bump those
values at the top of the `Dockerfile` and run `./sandbox rebuild`. To pin a new
base image digest: `docker buildx imagetools inspect node:22-bookworm-slim` and
copy the `Digest:` line. You can also override per-build without editing:

```bash
docker compose build --build-arg CLAUDE_CODE_VERSION=2.1.170
```

## Known limitations

- **CDN IP drift:** the firewall allowlists IPs resolved at container start. If a
  provider rotates to a new IP mid-session you may see a connection blocked;
  restart the sandbox to re-resolve. The major API endpoints used here are stable
  in practice.
- **ipset:** if the Docker VM kernel lacks `ipset`, the firewall automatically
  falls back to per-IP `iptables` rules — same protection, slightly slower start.
- **Stale credential volume:** `./sandbox clean` wipes the persistent volume
  (you'll need to log in again). Use it if a login gets into a bad state.

## Files

```
Dockerfile                     # image: Node + Python + the three AI CLIs, non-root user
docker-compose.yml             # hardening, mounts, resource caps, OAuth port
sandbox                        # host wrapper script
scripts/entrypoint.sh          # root: firewall + perms -> drop to agent
scripts/init-firewall.sh       # iptables/ipset egress allowlist
.env.example                   # config template
workspace/                     # YOUR code goes here (the only mounted dir)
docs/superpowers/specs/        # design spec
```
