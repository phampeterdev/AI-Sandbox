# AI-Sandbox test suite

Behavioral/integration tests that verify the sandbox's safety contract against
the **built image** (`ai-sandbox:latest`). They use `docker run` directly (not
`docker compose run`) with flags mirroring `docker-compose.yml`, so groups can run
concurrently without colliding on the OAuth port, the `agent-home` volume, or
container names.

## Running

```bash
./sandbox build          # ensure the image exists first
tests/run.sh             # all groups, hermetic
tests/run.sh --live      # also run live egress checks (needs internet)
tests/run.sh 10-signals.sh 20-privilege.sh   # selected groups
```

Each group is an independent script and exits non-zero if any assertion fails, so
they can also be fanned out across parallel sub-agents.

## Groups

| File | Verifies |
|------|----------|
| `10-signals.sh`     | tini forwards SIGTERM/HUP/INT to the non-root agent (the **CAP_KILL fix**); graceful exit codes; **regression guard** that the bug reproduces without `KILL`; agent can signal its own children but not PID 1. |
| `20-privilege.sh`   | agent is uid/gid 1001 with **zero** capabilities, `NoNewPrivs=1`; no sudo; cannot regain root, read/modify the firewall, chown root files, or overwrite the firewall script. |
| `30-firewall.sh`    | default-DENY egress, allowlist ipset populated, DNS allowed, IPv6 mirrors IPv4; compose still grants `CAP_KILL` + drops ALL (drift guard); **fail-closed** when firewall setup errors; `[live]` allowlisted reachable / others blocked. |
| `40-filesystem.sh`  | only `/workspace` + `/home/agent` writable; `/`, `/etc`, `/usr` read-only; no host paths or docker socket leak in; bind mount surfaces files on the host. |
| `50-persistence.sh` | a file written in one run is readable in the next via the home volume (throwaway volume; real `agent-home` untouched). |
| `60-resources.sh`   | `pids_limit` / `mem_limit` / `cpus` reflected in cgroup v2 and `pids_limit` blocks a fork storm; PID-1 tini reaps orphaned zombies. |

## Notes / environment assumptions

- Targets **cgroup v2** and **Docker Desktop on macOS** (bind-mount writability,
  cgroup paths). `60-resources.sh` skips the cpu-quota check if the engine doesn't
  enforce it.
- IPv6 rule checks **skip** when the default bridge has no v6 stack; the firewall
  script applies identical v6 rules when one is present.
- Live egress checks (`--live` / `SBX_LIVE=1`) need outbound internet and can be
  sensitive to CDN IP drift — they're opt-in for that reason.
- `lib.sh` keeps the `SBX` run-flags in lockstep with `docker-compose.yml`;
  `30-firewall.sh` additionally asserts the compose file itself still carries the
  hardening, so drift between the two is caught.
