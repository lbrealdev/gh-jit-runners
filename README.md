# gh-jit-runners

Reference architecture and deployment guides for **ephemeral, self-hosted GitHub Actions runners** driven by a **JIT config loop**: the loop mints a just-in-time registration, runs exactly one job in a constrained container, then destroys it.

Two deployment paths: **(A)** a small Linux VM on a homelab hypervisor, **(B)** a VPS.

## Why

- **Ephemeral by construction** — one container per job, discarded afterwards. No state survives a job.
- **No inbound surface** — the runner connects outbound to GitHub over HTTPS 443 only. No port-forward, no public listener, no Docker socket mount.
- **No static cloud keys** — cloud access uses GitHub OIDC scoped to the repository and ref.
- **No Kubernetes** — the loop and the units are systemd and Docker, nothing else.

## Layout

```text
docs/        architecture and the implementation guide
scripts/     executable bash only
systemd/     unit files, copied to /etc/systemd/system as-is
config/      config examples, copied to /etc with real values added on the host
examples/    workflow snippets for consuming repositories
```

## Docs

| Doc | What it covers |
| --- | --- |
| [docs/architecture.md](docs/architecture.md) | Reference architectures for A and B, components, controller options, tradeoffs, open questions |
| [docs/deployment.md](docs/deployment.md) | Step by step: host prep, VM or VPS, env file, loop, units, day-1 checklist |

Read the architecture first; the deployment guide assumes it.

## Start here

1. Decide on a path with [docs/architecture.md](docs/architecture.md).
2. Follow [docs/deployment.md](docs/deployment.md) in order, from the repository root.
3. Copy [examples/self-hosted.yml](examples/self-hosted.yml) into the consuming repository's `.github/workflows/`.

## Requirements

Debian or Ubuntu host; Docker or Podman; `curl` and `jq`; a fine-grained token with *Administration: read and write* on the target repositories (Free plan), or a GitHub App with the *Self-hosted runners* organization permission plus a runner group (Team plan).

**Runner groups are a Team-plan feature.** On a Free organization the group API returns 403; use repository-level registration.

## What a live deployment disproved

Claims marked as verified in the guides were measured against a real deployment, not assumed. The ones that cost the most to learn:

- A JIT config **replaces** the default labels instead of adding to them, so `self-hosted` must be sent explicitly or `runs-on: [self-hosted, x]` never matches — the runner shows online and idle while jobs queue forever.
- `api.github.com/meta` is **not** a complete egress allowlist: it omits `codeload.github.com` and every package registry, so an allowlist built from it breaks `actions/checkout` and any job that installs a package.
- The runner image ships **no toolchain** beyond base Debian plus the runner binary.
- A JIT config **expires after one hour**; a fresh idle runner appearing hourly is normal, not a leak.
- Guest-to-host traffic is `input`, not `forward`; guest-to-guest on one bridge is layer 2 and hits no netfilter chain at all.

## Scope

This repository is documentation, scripts, units and examples. It is **not** a fork of `actions/runner`, it holds no live secrets, and it contains no host inventory — placeholders only.

Out of scope: persistent (non-ephemeral) runners, using self-hosted runners for public repositories or forks, Kubernetes/ARC as a day-1 requirement, and static cloud credentials on the runner.

## Contributing

See [AGENTS.md](AGENTS.md) for conventions, and `shellcheck` every script you touch.

## License

MIT — see [LICENSE](LICENSE).
