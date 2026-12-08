# Reference architectures

Reference architectures for an ephemeral, self-hosted GitHub Actions runner: **(A) a homelab host** and **(B) a VPS**. Documentation only — not a fork, not secrets, not environment-specific inventory.

**Status:** homelab path (A) validated end to end on 2026-10-27; VPS path (B) documented in the [deployment guide](deployment.md) but not yet built.

The implementation path — host prep, VM or VPS, env file, loop, units, day-1 checklist — is in [deployment.md](deployment.md).

## Goal

Provide generic reference architectures for an ephemeral GitHub Actions self-hosted runner on (A) a homelab host and (B) a VPS.

## Architecture

Common design: the runner connects outbound to GitHub over **HTTPS 443** only, one job per runner, registered with JIT config or `--ephemeral`, and destroyed after each job.

Facts verified **2026-10-26**: self-hosted runner minutes remain free (the announced per-minute fee was postponed); minimum runner version **v2.329.0** with updates required within **30 days** (enforced since **2026-09-29**), so keep auto-update on; Node 20 removed, **Node 24 only**; **no ARM32**.

Verified by execution **2026-10-27** (homelab path A, Debian 12 hypervisor, Debian 13 cloud-image guest):

- **A JIT config replaces the default labels; it does not add to them.** Registering with `labels: ["homelab"]` produces a runner that lacks `self-hosted`, so `runs-on: [self-hosted, homelab]` never matches. The runner shows **online and idle** while jobs queue forever, which looks like a GitHub problem rather than a label problem. Always send `self-hosted` explicitly.
- **Runner groups need the GitHub Team plan.** On a Free organization the runner-group API returns 403 and the feature is unavailable, so the "restrict the group to selected repositories" step cannot be followed. Use repository-level registration instead, or upgrade.
- **The repository-level JIT endpoint also requires `runner_group_id`**; the repository default group is always id `1`. Omitting it returns HTTP 422.
- **`api.github.com/meta` is not a complete egress allowlist.** `codeload.github.com` resolves outside every array it publishes, and package registries (`files.pythonhosted.org`, `registry-1.docker.io`, `astral.sh`) are in none of them. An allowlist built from `meta` alone breaks `actions/checkout` and every job that installs a package. These hosts also sit on rotating CDN addresses.
- **A JIT config expires after one hour.** A loop minting one per cycle shows a new idle runner in the group roughly hourly with nothing to do; that is normal, not a leak.
- **The runner image ships no toolchain.** `ghcr.io/actions/actions-runner` is Debian plus the runner binary: no `python3`/`pip`, no Node, no Rust. Workflows that rely on preinstalled tools pass on `ubuntu-latest` and fail here.
- **`virt-install --os-variant` must come from `--osinfo list`**, not from the guest's Debian release. A hypervisor with an older `osinfo-db` may not know `debian12` at all.

### A) Homelab host

```mermaid
flowchart LR
  GH[GitHub Actions] <-- "HTTPS 443, outbound only" --> CTL
  subgraph LAB[Homelab]
    FW[Firewall: egress allowlist] --- VM
    subgraph VM["Dedicated Linux VM, own VLAN"]
      CTL["Controller: JIT loop or scale set client"] --> J1["Ephemeral runner container (1 job)"]
      J1 --> SVC["Service containers the job needs"]
      CACHE[("Host volume: shared dependency/tool cache")] -.-> J1
    end
  end
  J1 -- OIDC --> CLOUD["Cloud STS role: repo + ref scoped"]
```

### B) VPS

```mermaid
flowchart LR
  GH[GitHub Actions] <-- "HTTPS 443, outbound only" --> CTL
  subgraph VPS["VPS: Linux, provider firewall"]
    CTL["Controller: JIT loop or scale set client"] --> J1["Ephemeral runner container (1 job)"]
    J1 --> SVC["Service containers the job needs"]
    CACHE[("Local volume: shared dependency/tool cache")] -.-> J1
  end
  J1 -- OIDC --> CLOUD["Cloud STS role: repo + ref scoped"]
```

## Components

| Piece | Role |
| --- | --- |
| **Runner controller** | JIT / `--ephemeral` loop, runner scale set client, or ARC. Mints one ephemeral runner per job. |
| **Ephemeral runner container** | One container, one job; discarded after the job. |
| **Service containers** | Service containers the job needs. |
| **Cache volume** | A shared dependency/tool cache volume mounted into each job container. |
| **Firewall / egress allowlist** | Outbound HTTPS 443 only. No inbound, no port forwarding. **Do not build the allowlist from `api.github.com/meta` alone** — it omits `codeload.github.com` and every package registry, so checkout and installs fail. Either allow the public internet from the guest (the LAN and hypervisor blocks are what actually protect you), or filter per domain through a proxy. |
| **Guest isolation (A)** | Two separate things, easy to conflate: (1) guest → **hypervisor** traffic is locally delivered and hits the `input` hook, never `forward`; (2) guest → **guest** on the same bridge is layer 2 and hits no netfilter chain at all. Block the first with an `input` rule and the second with `<port isolated='yes'/>` in the domain XML (libvirt 6.1.0+). |
| **OIDC role** | No static cloud keys. GitHub OIDC assumes a cloud STS role trusted only for the repo + ref. Privileged/deploy jobs get a separate runner group and role. |

## Approaches compared

### Controller: JIT / ephemeral loop vs scale set client vs ARC

| Approach | What it is | Pros | Cons |
| --- | --- | --- | --- |
| **JIT / ephemeral loop** | Simple loop: JIT config or `--ephemeral`, one job, then destroy. Typical under systemd. | Simple; no Kubernetes; enough to start. | You operate the loop yourself. |
| **Runner scale set client** | Scale set client that mints ephemeral runners. **Public preview**; no Kubernetes. | Same ephemeral model; still no cluster. | Public preview. |
| **ARC (Actions Runner Controller)** | Kubernetes controller for ephemeral runners. | Use if a cluster already exists. | Needs Kubernetes. Not worth it on one VPS. |

Start with the JIT loop or the scale set client. Use ARC only when Kubernetes already exists.

### A) Homelab host vs B) VPS

#### A) Homelab host

**Prerequisites:** Linux server with a hypervisor (dedicated runner VM); Docker or Podman in the VM; separate VLAN/firewall zone with egress filtering; a GitHub App or fine-grained token to mint JIT registrations; cloud OIDC provider + role (for example AWS IAM).

**Key notes:**

1. **Isolation:** VM in its own VLAN, no LAN access. Egress allowlist only — read the components table above before copying the `meta` ranges, because they are incomplete. No inbound, no port forwarding. Block guest → hypervisor on the `input` chain and guest → guest with `<port isolated='yes'/>`; neither is covered by a `forward` drop.
2. **Ephemeral:** one container per job, discarded. Start with a simple JIT loop under systemd or the scale set client (preview, no Kubernetes). ARC only if Kubernetes already exists.
3. **Updates:** runner auto-update on; minimum v2.329.0, update within 30 days; Node 24 only. Rebuild the runner image on a schedule; unattended OS patching on the VM.
4. **Caching:** a shared dependency/tool cache volume mounted into each job container.
5. **Secrets:** no static cloud keys. GitHub OIDC assumes a role trusted only for the repo + ref. Privileged/deploy jobs get a separate runner group and role.

**Tradeoffs:** free compute, fast disk/cache; you own hardware, power, network and isolation; uptime = home uplink.

#### B) VPS

**Prerequisites:** Linux VPS (x86_64 or ARM64; no 32-bit ARM) sized for the test suite + service containers; Docker or Podman; provider firewall + host nftables; same GitHub App/token and OIDC setup as A.

**Key notes:**

1. **Isolation:** single-purpose VPS, no path to any home network. Provider firewall denies all inbound except admin over a private path (for example a VPN/overlay). Same egress allowlist via nftables.
2. **Ephemeral:** same controller choice; Kubernetes not worth it on one VPS.
3. **Updates:** same as A; snapshot before major upgrades.
4. **Caching:** local volume; smaller/slower disk, so prune caches on a schedule.
5. **Secrets:** same OIDC model; public host, never store long-lived secrets.

**Tradeoffs:** isolated from home by design, datacenter uptime; monthly cost, limited CPU/RAM/disk, public IP to harden, provider handles your data.

#### Side by side

| | A) Homelab | B) VPS |
| --- | --- | --- |
| Cost | Existing hardware + power | Monthly fee |
| Isolation effort | Higher (VM, VLAN, egress) | Lower (separate by design) |
| Exposure | Outbound only, behind NAT | Public IP to harden |
| Performance / cache | Usually more CPU/RAM, faster disk | Bound by plan size |
| Uptime | Home power and uplink | Datacenter |
| Upkeep | Hypervisor, network, VM OS | VPS OS only |
| Blast radius of a compromised job | Whatever network the hypervisor sits on — the hypervisor's own services are the valuable target | Isolated from home by design |
| GitHub side (both) | Ephemeral/JIT, OIDC, `self-hosted` in the label set, `permissions: id-token: write` only where OIDC is needed | Same |

GitHub-side settings (both): runners never used by public repos/forks; require approval for fork PR workflows; workflow default `GITHUB_TOKEN` read-only.

**Runner groups are a Team-plan feature.** On a Free organization they are unavailable and the group API returns 403. The workable Free-tier setup is repository-level JIT registration: a fine-grained token scoped to the target repositories with **Administration: read and write** and no organization permission at all. One loop can rotate over several repositories, still one job at a time. Move to a runner group when the organization is on Team and you need a single boundary across many repositories.

## LAN-only scenario

Architecture **A (homelab)**. The runner is reachable from nothing: no inbound listeners, no LAN access, no port forwarding. The dedicated VM sits in its own VLAN/firewall zone. The only path is **outbound HTTPS 443** to the egress allowlist (GitHub, package registries, cloud endpoints). Jobs talk to cloud APIs through OIDC, not through the home LAN.

## Open-world scenario

Architecture **B (VPS)**. The host has a public IP. Isolation from any home network is built in; the remaining work is hardening that public address. Deny all inbound except admin over a private path (for example a VPN/overlay). Keep the same outbound-only runner design and nftables egress allowlist. Never store long-lived secrets on the public host. Tradeoffs: datacenter uptime and simpler isolation versus monthly cost, smaller/slower disk, and a public IP you must harden; the provider handles your data.

## Recommendation

Choose **A** when a hypervisor and a separate network zone already exist; otherwise **B**. The runner design is the same in both, so moving later is cheap.

Add one condition found the hard way: **a homelab host that already runs other services is not a neutral choice.** The runner itself is contained, but the traffic the guest must not reach lives on that same machine — an inference server, SSH, NFS. A guest with an unmodified `forward`-only firewall reaches all of them. Budget for the `input` chain and the guest-to-guest isolation before you count path A as cheap; if that work is not acceptable, path B gives isolation for free.

The VPS path also removes a second problem that A does not: on A, guest egress follows the hypervisor's default route, so on a host with a VPN the CI traffic leaves through the tunnel. That works, but it means CI egress and your personal traffic share an exit.

## Open questions

- **Answered 2026-10-27 for path A:** sizing that works is a 4 GB / 2 vCPU guest with `CPUS=1` when the hypervisor does other work; `CPUS` equal to the guest's vCPU count lets one job starve the Docker daemon and everything else on the host. A 40 GB overlay on a cloud image is ample (604 MB used after a full bootstrap).
- **Answered 2026-10-27:** egress filtering by IP set is not practical — see the components table. Decide between "guest may reach the public internet" and "per-domain proxy", not between two IP lists.
- **Answered 2026-10-27:** runner groups need Team. On Free, repository-level registration is the path; plan tier decides which model you can use before anything else.
- **Still open:** hardware sizing for a test suite that runs service containers (path A measured CPU-only jobs only).
- **Still open:** whether privileged/deploy jobs should run on self-hosted runners at all. If yes, they need their own boundary and role, not the same runner as pull-request jobs.
- **Still open (B):** VPS plan size and whether the provider firewall can express the same guest-level rules.

## Out of scope

- Persistent / non-ephemeral self-hosted runners
- Day-1 router port-forwards or inbound listeners on the runner
- Using these runners for public repositories or forks
- Kubernetes as a day-1 requirement on a single host or VPS
- Storing tokens, cloud keys, or live env files in git

## Upstream

- Self-hosted runners: https://docs.github.com/en/actions/hosting-your-own-runners
- About self-hosted runners: https://docs.github.com/en/actions/hosting-your-own-runners/managing-self-hosted-runners/about-self-hosted-runners
- Autoscaling self-hosted runners: https://docs.github.com/en/actions/hosting-your-own-runners/managing-self-hosted-runners/autoscaling-with-self-hosted-runners
- Runner project: https://github.com/actions/runner
- Actions Runner Controller: https://github.com/actions/actions-runner-controller
- OIDC hardening: https://docs.github.com/en/actions/security-for-github-actions/security-hardening-your-deployments/about-security-hardening-with-openid-connect
- GitHub meta ranges: https://docs.github.com/en/rest/meta/meta

## Files

| File | Role |
| --- | --- |
| [deployment.md](deployment.md) | Implementation path: host prep, VM or VPS, env file, loop, units, day-1 checklist |
| [../scripts/gh-runner-loop.sh](../scripts/gh-runner-loop.sh) | The runner loop and the daily prune |
| [../systemd/gh-runner@.service](../systemd/gh-runner@.service) | Template unit — one instance per repository |
| [../config/gh-runner.env.example](../config/gh-runner.env.example) | Shared env file, placeholders only |
| [../config/gh-runner.env.instance.example](../config/gh-runner.env.instance.example) | Per-unit `REPO_ONLY` override |
| [../systemd/gh-runner-prune.service](../systemd/gh-runner-prune.service) / [.timer](../systemd/gh-runner-prune.timer) | Daily Docker and cache prune |
| [../scripts/host-kvm-setup.sh](../scripts/host-kvm-setup.sh) | Path A host preparation |
| [../scripts/host-nft-isolate.sh](../scripts/host-nft-isolate.sh) | Path A guest isolation |
| [../examples/self-hosted.yml](../examples/self-hosted.yml) | Sample workflow |
