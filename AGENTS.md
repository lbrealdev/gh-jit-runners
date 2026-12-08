# AGENTS.md

Guidance for coding agents working in this repository. Humans: see `README.md`.

## What this repo is

Reference architecture and deployment guides for **ephemeral, self-hosted GitHub Actions runners** driven by a **JIT config loop** (one container per job, discarded after the job).

- Generic and reusable: homelab VM, VPS, and bare-metal paths
- Docs, scripts, systemd units, and config examples only — no application code
- **Not** personal inventory: no hostnames, LAN prefixes, org names, tokens, or live env files

## Layout

```text
README.md                 # What this is, when (not) to use it, quickstart
LICENSE                   # MIT
docs/                     # One guide per concern; one deploy path per file
scripts/                  # Executable bash only (#!/usr/bin/env bash) — nothing else
systemd/                  # Unit files, copied to /etc/systemd/system as-is
config/                   # Config examples, copied to /etc with real values added on the host
examples/                 # Workflow snippets to copy into a consuming repository
```

## Rules

- **English only** in all docs, comments, and commit/PR text.
- **Zero PII and zero secrets** — placeholders only in anything committed (`my-org`, `<token>`, `192.0.2.0/24`-style documentation IPs). Real values live on the host, never in git.
- Scripts: `#!/usr/bin/env bash`, `set -euo pipefail`, `--help` supported and exits **0**, pass `shellcheck`. Nothing non-executable belongs in `scripts/`.
- Keep claims verifiable: mark measured facts with the measurement; mark untested paths as untested.

## Git

- Branch from `main`: `feat/`, `fix/`, `docs/`, `chore/`
- Conventional Commits
- Use `gh` for issues and PRs; squash merge; delete the remote branch after merge
- Do not commit or push directly to `main` after the initial scaffold

## Before finishing

- `shellcheck` every new or edited script in `scripts/`
- Re-read diffs for PII, secrets, and hostnames
- Docs: check every internal link resolves and every script referenced in a guide exists
