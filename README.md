# gh-jit-runners

Reference architecture and deployment guides for **ephemeral, self-hosted GitHub Actions runners** driven by a **JIT config loop**: the loop mints a just-in-time registration, runs exactly one job in a constrained container, then destroys it.

> 🚧 Scaffolding — guides and scripts are being migrated in. See `AGENTS.md` for conventions.

## Planned layout

```text
docs/        architecture, deploy paths (homelab / VPS / bare-metal), operations, security
scripts/     executable bash only
systemd/     unit files
config/      config examples
examples/    workflow snippets for consuming repositories
```

## License

MIT — see [LICENSE](LICENSE).
