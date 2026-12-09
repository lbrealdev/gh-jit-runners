# Implementation guide

Implementation guide for an **ephemeral**, **one-job-at-a-time** GitHub Actions self-hosted runner. Two deployment paths: **(A)** a small Linux VM on a homelab hypervisor and **(B)** a VPS.

The reference architectures for this topic are in [architecture.md](architecture.md) — homelab host (A) and VPS (B). This guide is the implementation path.

All commands below are relative to the repository root.

**Status:** homelab path (A) validated end to end; VPS path (B) documented but not yet built.

## Goal

Register a disposable runner for each job via JIT config, run that job in a constrained container, then discard the container. The VM reaches GitHub on outbound HTTPS only. No inbound listeners, no router port-forward, no Docker socket mount.

This guide is generic. It does not assume a particular application stack.

## Step 0: prepare the host

On a **Debian or Ubuntu** hypervisor, run [scripts/host-kvm-setup.sh](../scripts/host-kvm-setup.sh) as root. It checks VT-x/AMD-V and `/dev/kvm`, installs KVM/libvirt packages, enables `libvirtd` or the modular `virtqemud` units, and starts the libvirt `default` NAT network. Safe to re-run.

```bash
sudo scripts/host-kvm-setup.sh
sudo scripts/host-kvm-setup.sh --add-user
sudo scripts/host-kvm-setup.sh --add-user <account>
```

`--add-user` without a name uses `SUDO_USER`. Group changes need a re-login.

Then drop guest-to-host and guest-to-LAN reachability with [scripts/host-nft-isolate.sh](../scripts/host-nft-isolate.sh). Replace the documentation CIDR with your LAN prefix (do not commit a real prefix).

```bash
sudo scripts/host-nft-isolate.sh --lan-cidr 192.0.2.0/24
sudo scripts/host-nft-isolate.sh --lan-cidr 192.0.2.0/24 --bridge virbr0
sudo scripts/host-nft-isolate.sh --lan-cidr 192.0.2.0/24 --persist
sudo scripts/host-nft-isolate.sh --remove
```

The script installs two chains and owns only table `inet gh_runner_isolation`:

| Chain | What it blocks |
| --- | --- |
| `input` | Everything the guest sends to the **hypervisor's own addresses** — SSH, Cockpit, an inference API, NFS, Syncthing. DHCP and DNS to the bridge address are kept so libvirt's dnsmasq still serves the guest. |
| `forward` | The LAN prefix you pass, plus `10/8`, `172.16/12`, `192.168/16` and `169.254/16`, so a guest cannot reach another VLAN or a cloud metadata endpoint even if you forget a prefix. |

The `input` chain is the part that is easy to miss: traffic from a guest to the host's own LAN address is locally delivered, so it never crosses `forward`.

DHCP is a broadcast from the guest (`0.0.0.0` to `255.255.255.255:67`), so the rule matches `udp sport 68 udp dport 67` rather than the gateway address. Matching on the destination silently breaks the guest's lease and looks like a broken guest, not a broken firewall rule.

Use `--print-only` to review the generated ruleset before applying it. `--gateway` defaults to `192.168.122.1`, the `default` network's bridge address; change it if you use another libvirt network.

Use `--persist` to install `gh-runner-isolation.service`, which reapplies the table at boot. Do **not** enable `nftables.service` for this: a stock `/etc/nftables.conf` that starts with `flush ruleset` wipes this table **and** libvirt's own NAT rules on every reload.

**VPN hypervisors.** A guest on `virbr0` follows the host's default route, so on a host with a VPN it egresses through the tunnel. That is fine — and it is the correct default. Do not try to force guest traffic out of the tunnel with a packet mark: a VPN kill switch typically `REJECT`s traffic that bypasses the tunnel, which shows up as an instant `connection refused` from inside the guest and breaks CI in a way that looks nothing like a routing problem.

**Guest to guest.** Two guests on the same bridge talk over layer 2 and no netfilter chain sees it. Isolate them in the domain XML instead — supported since libvirt 6.1.0:

```xml
<interface type='network'>
  <source network='default'/>
  <port isolated='yes'/>
</interface>
```

Egress allowlisting to GitHub is in [Host nftables](#host-nftables) below.

## 1. VM sizing

Start **small**. Grow only when jobs exit **137** (OOM killed).

| Size | Host | Container limits |
| --- | --- | --- |
| **Small** (day-1) | 4 GB RAM / 2 vCPU / 40 GB SSD | `CPUS=1` `MEMORY=3g` `SWAP=4g` |
| **Medium** | 8 GB RAM / 4 vCPU / 40 GB SSD | `CPUS=3` `MEMORY=6g` `SWAP=7g` |

The same numbers apply to path A and path B; on a VPS they are the plan size you buy.

Docker `--memory-swap` is the **total** of memory plus swap, not the extra swap alone. The env file's `SWAP` is that total and is passed through as `--memory-swap`; it must be >= `MEMORY`. Example: `MEMORY=3g` and `SWAP=4g` give the container 3 GiB RAM and 1 GiB of swap.

Leave resources for the guest OS and the Docker daemon. Size `CPUS` below the guest vCPU count on a shared hypervisor: a `CPUS` equal to the VM's vCPU count lets one job starve the daemon and everything else running on that host. On a 2 vCPU guest, use `CPUS=1` when the hypervisor does other work, or give the guest 4 vCPU and keep `CPUS=2`.

## 2. VM on KVM/libvirt

Create a cloud-init capable Linux guest. A Debian genericcloud qcow2 is used below as an **example** — any cloud-init image works.

Day-1 network is libvirt **`network=default`** (NAT on `virbr0`): outbound only. Other LAN hosts cannot initiate connections to the guest. Do not bridge the guest onto the LAN for day-1. Autostart the domain and the default network.

```bash
# Example backing image only — any cloud-init capable qcow2 works.
# https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2

# Define a pool for the images if you do not have one yet.
sudo virsh pool-define-as default-images dir --target /var/lib/libvirt/images
sudo virsh pool-build default-images
sudo virsh pool-start default-images
sudo virsh pool-autostart default-images
POOL=/var/lib/libvirt/images

# Fetch the backing image once; the guest uses it as a read-only base.
sudo curl -fL -o "$POOL/debian-13-genericcloud-amd64.qcow2" \
  https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2

sudo qemu-img create -f qcow2 -F qcow2 \
  -b "$POOL/debian-13-genericcloud-amd64.qcow2" \
  "$POOL/gh-runner.qcow2" 40G

# Build the cloud-init seed as a real file. --cloud-init builds a temporary one
# that is gone after the first shutdown, so any reboot before cloud-init has
# finished leaves a guest with no SSH key.
cat >/tmp/user-data <<EOF
#cloud-config
hostname: gh-runner
users:
  - name: debian
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat /path/to/id_ed25519.pub)
ssh_pwauth: false
EOF
printf 'instance-id: gh-runner-001\nlocal-hostname: gh-runner\n' >/tmp/meta-data
cloud-localds "$POOL/seed.iso" /tmp/user-data /tmp/meta-data

sudo virt-install \
  --name gh-runner \
  --virt-type kvm \
  --memory 4096 \
  --vcpus 2 \
  --cpu host-passthrough \
  --disk path="$POOL/gh-runner.qcow2",format=qcow2 \
  --disk path="$POOL/seed.iso",device=cdrom \
  --os-variant debian12 \
  --network network=default \
  --import \
  --noautoconsole

sudo virsh autostart gh-runner
sudo virsh net-autostart default
```

`--os-variant` only tells libvirt which virtual hardware to emulate; it does not have to match the cloud image's release. Use the newest variant your host's `osinfo-db` knows, not the newest Debian release: a Debian 12 hypervisor with a 2022-era `osinfo-db` does not know `debian12` either, and the closest entry may be `debiantesting`. Check with `virt-install --osinfo list | grep debian` and pick from what it prints — `virt-install` rejects an unknown name instead of falling back.

`--cpu host-passthrough` is worth it here: without it the guest may not see the host's CPU features, which matters for anything that probes for AVX or for nested virtualization.

**Pin the guest address.** The libvirt DHCP range hands out addresses in order, so a `~/.ssh/config` entry for the guest will point at the wrong machine after the first restart:

```bash
MAC=$(sudo virsh domiflist gh-runner | awk '/network/ {print $5}')
sudo virsh net-update default add ip-dhcp-host \
  "<host mac='$MAC' name='gh-runner' ip='192.168.122.10'/>" --live --config
```

The guest is on a private bridge, so from anywhere except the hypervisor you need a jump host: `ProxyJump` in `~/.ssh/config`.

Replace the SSH public key path with a key you control. Do not put host inventory or personal paths into this repository.

Host packages, Cockpit, and NAT vs bridge are out of scope here; see the libvirt networking documentation linked at the end of this guide.

### Proxmox equivalent

On Proxmox VE, import the same kind of cloud image as a 40G disk, enable cloud-init with an SSH public key, size the guest as in the table above, attach it to a **NAT or isolated** bridge (not a LAN-bridged NIC on day-1), and set start-at-boot. Apply the same guest-to-LAN drop on the node firewall or SDN. Host installation on Proxmox is out of scope here; this guide stays on the libvirt command path.

## 2b. Path B: VPS instead of a homelab VM

Path B skips the hypervisor. The VPS **is** the isolation boundary, so sections 1 and 2 do not apply and you start here. Everything from section 3 onward is identical, because the guest and the host are the same machine.

```text
homelab (A)                          VPS (B)
─────────────                        ─────────
hypervisor                           provider
  └─ guest VM  ← runner               └─ VPS  ← runner
       needs input + forward rules         needs a provider firewall
```

**What changes:**

| | Path A | Path B |
| --- | --- | --- |
| Isolation boundary | the guest VM | the VPS itself |
| Hypervisor to harden | yes — `input` chain, guest-to-guest | none |
| LAN reachable from the runner | yes, unless blocked | no, by construction |
| Extra exposure | none | public IP, SSH, provider console |
| Guest-to-LAN nftables rules | required | not applicable |

**1. Base system.** Debian or Ubuntu, minimal, on the size from section 1. Create a non-root user with the SSH key, and confirm `sudo` works before you close the console session. Cloud providers usually inject a key at boot; verify rather than assume.

**2. Provider firewall first, before anything else.** Deny all inbound. Allow SSH from your own address only — not `0.0.0.0/0`. If the provider has a private network or a console fallback, keep it as the way back in. Confirm outbound is unrestricted, or that only 443 is open; CI needs package registries, not just GitHub.

**3. Host nftables.** There is no bridge to isolate from, so [scripts/host-nft-isolate.sh](../scripts/host-nft-isolate.sh) does **not** apply here — leave it out. What you still want is a baseline input policy, so a mistake in the provider firewall is not the only thing between the internet and a Docker host:

```nft
# /etc/nftables.d/runner-baseline.nft — include from /etc/nftables.conf
# Do not start nftables.conf with "flush ruleset" if Docker is present:
# it deletes Docker's own NAT and filter rules.
table inet runner_baseline {
  chain input {
    type filter hook input priority filter; policy drop;
    ct state established,related accept
    iifname "lo" accept
    tcp dport 22 accept
    # Docker needs this for published ports; drop it if you publish nothing.
    iifname "docker0" accept
  }
  chain forward {
    type filter hook forward priority filter; policy accept;
    # The runner container is untrusted; keep it off link-local metadata.
    # Match the source range, not iifname: container traffic enters through a
    # veth pair and is bridged onto docker0, so iifname is not "docker0".
    ip saddr 172.17.0.0/16 ip daddr 169.254.169.254 drop
    ip saddr 172.17.0.0/16 ip daddr 169.254.0.0/16 drop
  }
}
```

The metadata line matters on a VPS in a way it does not on a homelab host: `169.254.169.254` is the cloud instance-credential endpoint, and a job running untrusted code would otherwise read it directly. If your provider uses a different metadata address, use theirs.

**4. Docker, swap, env file, loop, units.** Sections 3 through 10 apply unchanged. In `/etc/gh-runner.env`, `REPOS` or `ORG`+`GROUP_ID` behave the same way.

**5. Egress.** `api.github.com/meta` is incomplete regardless of path (see [Host nftables](#host-nftables)); on a VPS you additionally decide whether to proxy. A public host with an unrestricted egress rule is normal for CI and simpler to operate — the isolation comes from the machine, not the filter.

**What path B does not give you:** a compromised job still has the VPS. Snapshots and rebuild-from-image are your recovery path, so keep the provisioning scripted. Do not store long-lived cloud credentials on the runner — use OIDC.

### Host nftables

On the **hypervisor**, apply the guest-to-host and guest-to-LAN drops with [scripts/host-nft-isolate.sh](../scripts/host-nft-isolate.sh) (see [Step 0](#step-0-prepare-the-host)). That script creates table `inet gh_runner_isolation` and does not flush the rest of the ruleset.

Egress control is a separate decision. `https://api.github.com/meta` publishes the `actions`, `api`, `git`, `web` and `packages` arrays, but **those arrays do not cover every host a checkout needs**: `codeload.github.com` resolves outside all of them, and package registries (`files.pythonhosted.org`, `registry-1.docker.io`, `astral.sh`) are not in any array. A static allowlist built from `meta` alone breaks `actions/checkout` and every job that installs a package. These hosts also sit on rotating CDN addresses, so an IP set committed to git goes stale within days.

Pick one of these instead of a hand-maintained IP set:

1. **Domain policy** — resolve at apply time and refresh on a timer, accepting that a job running during a rotation can fail.
2. **Forward proxy** — allow the proxy host, set `HTTP_PROXY`/`HTTPS_PROXY` on the runner, and let the proxy do domain filtering.
3. **No allowlist** — keep the guest-to-LAN and guest-to-host drops (which are the ones that protect your network) and let the guest reach the public internet freely. This is what most homelab runners do, and it is the only option that does not break jobs when a CDN rotates.

Option 3 is a reasonable default for a homelab. The isolation that matters is the guest not reaching your LAN and your hypervisor; egress to the public internet is what a CI job needs to do its work.

If you do build an allowlist, keep DHCP/DNS to the libvirt gateway working (that is host INPUT, not FORWARD) and remember the set needs refreshing.

Do not publish inbound ports and do not add a router port-forward.

```nft
# Illustration only — see the options above before deploying an IP allowlist.
# Replace the placeholder elements; do not commit a real prefix.
table inet gh_runner_egress {
  set job_egress {
    type ipv4_addr
    flags interval
    # Placeholder — package registries and endpoints the jobs use
    elements = { 192.0.2.0/24 }
  }

  chain forward {
    type filter hook forward priority filter; policy accept;

    ct state established,related accept

    iifname "virbr0" tcp dport 443 ip daddr @job_egress accept

    iifname "virbr0" drop
  }
}
```

If the guest uses IPv6, add matching `ip6` rules. Fetch ranges on the host; do not bake a stale list into git. The isolate script is IPv4-only.

## 3. Inside the VM

```bash
sudo apt update
sudo apt install docker.io curl jq unattended-upgrades

sudo fallocate -l 2G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
# Persist /swapfile in /etc/fstab (defaults, priority as you prefer).
```

`/etc/docker/daemon.json`:

```json
{
  "log-driver": "local",
  "log-opts": {
    "max-size": "10m"
  }
}
```

Then `sudo systemctl restart docker`. Confirm `unattended-upgrades` is enabled so the guest OS patches itself.

## 4. GitHub organization settings

1. Create a runner group (placeholder name: **`selfhost`**). Restrict it to **selected repositories**. Disallow **public** repositories.
2. Set the default `GITHUB_TOKEN` workflow permissions to **read-only**.
3. Require approval for fork pull-request workflows on private repositories.
4. Credential to mint JIT configs:
   - **GitHub App** (preferred), organization permission **Self-hosted runners** read and write, or
   - a **fine-grained PAT** with the same organization permission **Self-hosted runners** read and write.
5. Read the group id:

```text
GET /orgs/{org}/actions/runner-groups
```

Use that numeric `id` as `GROUP_ID`. Do not commit tokens, app private keys, or a real organization name.

Jobs that talk to a cloud API must use **OIDC** (the workflow assumes a short-lived cloud role scoped to the repository and ref). Do not put static cloud keys on the runner.

### Operator account on the hypervisor

Do not run the guest's lifecycle as your personal login. Create a dedicated account:

```bash
sudo useradd --create-home --shell /bin/bash ghrunner
sudo usermod -aG kvm,libvirt ghrunner
sudo install -d -m 0700 -o ghrunner -g ghrunner /home/ghrunner/.ssh
# add the public key an operator actually uses
sudo install -m 0600 -o ghrunner -g ghrunner authorized_key /home/ghrunner/.ssh/authorized_keys
```

Group membership needs a new login to take effect. Note that `/dev/kvm` is often opened per user through an ACL rather than the `kvm` group — check with `getfacl /dev/kvm` and add an ACL if the account has no access:

```bash
sudo setfacl -m u:ghrunner:rw /dev/kvm
```

**`libvirt` group membership is equivalent to root.** That is the model libvirt documents (`qemu-monitor-command` and domain hooks run code as root), so do not hand it out more widely than you would hand out root.

For the host network rules, prefer a root-owned wrapper over putting `virsh` or `nft` in sudoers — `sudo virsh` and `sudo nft -f` both read arbitrary files and execute commands as root, so a sudoers entry for either is a sudoers entry for everything:

```
# /etc/sudoers.d/gh-runner — only fixed, root-owned scripts
ghrunner ALL=(root) NOPASSWD: /usr/local/sbin/gh-runner-net-setup
ghrunner ALL=(root) NOPASSWD: /usr/local/sbin/gh-runner-teardown
```

Install those scripts as `root:root 0755`, validate their arguments inside the script, and never make them writable by `ghrunner`. `visudo -cf /etc/sudoers.d/gh-runner` before you rely on it.

## 5. `/etc/gh-runner.env`

Owned by **root**, mode **600**. Copy [config/gh-runner.env.example](../config/gh-runner.env.example) and fill in values on the VM only.

| Variable | Role |
| --- | --- |
| `REPOS` | Space- or comma-separated `owner/repo` list. Selects **repository-level** registration, which needs no organization permission and no runner group. One loop rotates over the list; one unit per repository pins a repo instead (section 7). |
| `ORG` | Organization slug. Organization-level registration only; requires `GROUP_ID`. Runner groups need the Team plan. |
| `GH_TOKEN` | Fine-grained PAT or GitHub App installation token. In `REPOS` mode: *Administration: read and write* on those repositories. |
| `GROUP_ID` | Numeric runner group id. Only used with `ORG`. |
| `LABELS` | Custom labels, comma-separated (example: `homelab`). `self-hosted` is added automatically — a JIT config replaces the default labels, so without it `runs-on: [self-hosted, ...]` never matches. |
| `CPUS` | `docker run --cpus` |
| `MEMORY` | `docker run --memory` |
| `SWAP` | Total memory + swap, passed as `--memory-swap`; must be >= `MEMORY` |
| `ENABLE_CACHE` | Optional. `1` bind-mounts four cache directories under `CACHE_ROOT` (section 6) |
| `CACHE_ROOT` | Optional. Bind-mount root, default `/var/lib/gh-runner-cache` |
| `JOB_TIMEOUT` | Optional. Per-cycle ceiling in seconds, default `900` |

```bash
sudo install -m 0600 config/gh-runner.env.example /etc/gh-runner.env
sudo chown root:root /etc/gh-runner.env
# Edit in place on the VM. Never commit the filled file.
```

The example uses placeholders only (`my-org`, `<token>`, `<group-id>`).

## 6. Loop script

Install [scripts/gh-runner-loop.sh](../scripts/gh-runner-loop.sh) as `/usr/local/sbin/gh-runner-loop.sh` (mode `0755`).

Each cycle:

1. `docker pull ghcr.io/actions/actions-runner:latest`
2. `POST /repos/$owner/$repo/actions/runners/generate-jitconfig` (or `/orgs/...` in `ORG` mode) with a unique `name` (hostname + timestamp + random), `runner_group_id`, `labels`, and `work_folder` `_work`
3. `docker create` / `docker start` with `--cpus`, `--memory`, `--memory-swap` from the env file, `--pids-limit=1024`, `--tmpfs /tmp:size=1g,exec`, running `./run.sh`
4. `docker rm -f` the container, `docker image prune -f`, `sleep 2`, repeat

### Why the cycle is bounded

`docker start -a` blocks until the container exits. A runner that loses its broker session retries internally and **never exits**, so an unbounded `docker start -a` stops the loop from minting the next runner. The cycle therefore runs under `timeout --signal=TERM --kill-after=30 "$JOB_TIMEOUT"`, and a cycle that hits it logs `cycle hit JOB_TIMEOUT=...` before the container is removed.

Set `JOB_TIMEOUT` comfortably above your slowest job. On a single-slot machine the ceiling is also what releases the runner when a repository has nothing queued: probing the queue instead would need `Actions:read`, which a token scoped only to *Administration* does not have.

### Three cycle outcomes

| Exit | Meaning | Loop behaviour |
| --- | --- | --- |
| `0` | Job ran (or the runner exited cleanly with nothing queued) | Reset backoff, prune images, `sleep 2` |
| `2` | Nothing queued anywhere | `sleep 15`, backoff untouched — the normal resting state |
| other | API or Docker failure | Backoff 5s, doubling to 5 minutes |

### The `exec` mount on `/tmp`

`--tmpfs /tmp:size=1g,exec` is required. `mise` and `rustup` extract installers into `/tmp` and execute them; with a `noexec` mount `rustup-init` fails with `Permission denied`, which reads as a broken toolchain rather than a mount flag.

### Cache

`ENABLE_CACHE=1` bind-mounts four host directories, each one subdirectory of `CACHE_ROOT`:

| Subdir | Container path | What it saves |
| --- | --- | --- |
| `cache` | `/home/runner/.cache` | generic package managers |
| `rustup` | `/home/runner/.rustup` | extracted Rust toolchain (~1.3 GB) |
| `cargo` | `/home/runner/.cargo` | crate registry and binaries |
| `local` | `/home/runner/.local` | `mise`-installed tools |

Without the last three, every one-job container re-downloads the whole Rust toolchain. A measured deployment held 2.8 GB total across the four (`rustup` 1.7 GB, `cache` 510 MB, `cargo` 335 MB, `local` 236 MB).

Bind mounts, not a named volume: the image ships none of these directories, and Docker materialises a missing volume mountpoint as `root:root`, which the runner (uid `1001`) cannot write. A host directory created by the loop with the right owner has no such race and can be inspected with plain `ls`.

### Security

- **`GH_TOKEN` never appears on a command line.** `curl --config -` reads the `Authorization` header from stdin.
- The official runner maps `ACTIONS_RUNNER_INPUT_JITCONFIG` to `--jitconfig` (see `CommandSettings` in [actions/runner](https://github.com/actions/runner)). The script writes that variable to a mode **600** temp file and passes it with `docker --env-file`, then deletes the file after the container is created. It does not put the JIT blob on argv. The JIT config is single-use.
- **Never** mount `/var/run/docker.sock`.
- API failures back off (5s, doubling to 5 minutes). No tight retry loop.

If the container exits **137**, grow `MEMORY` / `SWAP` or move to the medium VM size.

## 7. `gh-runner@.service`

[systemd/gh-runner@.service](../systemd/gh-runner@.service) is a **template** unit — one instance per repository, so two repositories get two concurrent slots instead of one loop round-robining between them.

```bash
sudo install -m 0755 scripts/gh-runner-loop.sh /usr/local/sbin/gh-runner-loop.sh
sudo install -m 0644 systemd/gh-runner@.service /etc/systemd/system/gh-runner@.service
```

The unit reads `/etc/gh-runner.env` and then an optional instance file whose name is the repository slug with `/` replaced by `-`:

```
/etc/gh-runner-my-org-repo-a.env   ->   systemctl enable gh-runner@my-org-repo-a
```

The instance file contains one line — `REPO_ONLY=my-org/repo-a` — copied from [config/gh-runner.env.instance.example](../config/gh-runner.env.instance.example). Without it the loop rotates over `REPOS`; with it the unit serves exactly that repository. The loop refuses to start if `REPO_ONLY` is not in `REPOS`, so a typo fails loudly at unit start instead of silently serving the wrong repo.

### Restart policy

`Restart=on-failure`, not `always`: a clean exit means someone stopped the unit. `StartLimitIntervalSec=300` / `StartLimitBurst=5` cap a crash streak — a malformed env file surfaces as a failed unit instead of a loop that restarts forever.

## 8. Daily prune

[systemd/gh-runner-prune.service](../systemd/gh-runner-prune.service) and [systemd/gh-runner-prune.timer](../systemd/gh-runner-prune.timer) run `gh-runner-loop.sh prune` once a day (`OnCalendar=daily`, `Persistent=true`, `RandomizedDelaySec=1h`):

- `docker system prune -af --filter until=72h`
- if `CACHE_ROOT` exceeds **8 GB**, empty each cache subdirectory with `find -mindepth 1 -delete`

The size check is `du -sb` on the host directory — no helper container, no Docker socket.

```bash
sudo install -m 0644 systemd/gh-runner-prune.service /etc/systemd/system/gh-runner-prune.service
sudo install -m 0644 systemd/gh-runner-prune.timer /etc/systemd/system/gh-runner-prune.timer
```

## 9. Enable

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now gh-runner@my-org-repo-a gh-runner-prune.timer
```

One command per repository you pinned. A runner in the repository should appear **Idle** until a matching job is queued; after the job it is removed and the loop mints the next one.

**Throughput is one job at a time per unit.** Two units on one VM serve two repositories, not two jobs of the same repository. A measured run with seven jobs and one slot spent 9 of its 15 minutes waiting for the slot; the work itself took about 6 minutes. If a repository's CI needs parallel jobs, add a second VM — not a second unit for the same repo.

Check slots with:

```bash
systemctl list-units 'gh-runner@*' --no-legend
```

## 10. Updates

- Each cycle pulls `ghcr.io/actions/actions-runner:latest`, so the next job starts from a current image.
- Leave runner **auto-update** on (do not pass `--disableupdate`). Minimum runner version is **v2.329.0**. GitHub requires installing each new runner release within **30 days**. Enforcement of the registration minimum began **2026-09-29**.
- Keep **unattended-upgrades** enabled in the VM for guest OS patches.
- A JIT config **expires after one hour**. The loop mints a fresh one every cycle, so with sparse traffic you will see a new ephemeral runner appear in the group roughly once an hour with nothing to do. That is expected, not a leak.

## 11. Sample workflow

Copy [examples/self-hosted.yml](../examples/self-hosted.yml) into a repository's `.github/workflows/` directory. Shape:

```yaml
runs-on: [self-hosted, homelab]
timeout-minutes: 30
```

Or target the group:

```yaml
runs-on:
  group: selfhost
  labels: homelab
```

Optional fallback when the VM is offline:

```yaml
runs-on: ${{ vars.RUNNER || 'ubuntu-latest' }}
```

Steps stay neutral (checkout + a placeholder command). **Limitation: one job at a time per VM.** Queue extra jobs or add another VM; do not expect parallelism from a single guest.

The runner image is a plain Debian with the runner binary. It has **no Python, Node or Rust toolchain** beyond what base packages pull in. Jobs must install what they need (`actions/setup-python`, `actions/setup-node`, `astral-sh/setup-uv`, `dtolnay/rust-toolchain`) or use a custom runner image. A workflow that expects `python3 -m venv`, `pip` or a preinstalled `node` will fail here even though it passes on `ubuntu-latest`.

Use **OIDC** for any cloud credentials. Do not store static cloud keys on this runner.

## Day-1 checklist

1. **Path A only:** prepare the host with `host-kvm-setup.sh`, then `host-nft-isolate.sh --lan-cidr <LAN-CIDR> --persist` (documentation example: `192.0.2.0/24`). Path B skips this and starts with the provider firewall.
2. **Path A:** create the small VM (cloud image + 40G overlay, NAT `default`, autostart, `<port isolated='yes'/>`). **Path B:** provision the VPS at the size in section 1 and lock inbound down to your own address.
3. **Path B only:** apply the baseline nftables from [2b](#2b-path-b-vps-instead-of-a-homelab-vm), including the metadata drop.
4. On the machine that runs the runner: `docker.io`, `curl`, `jq`, `unattended-upgrades`, 2G swapfile, Docker `local` logs.
5. Register the runner: `REPOS` with a fine-grained PAT (*Administration: read and write* on those repos) on a Free org, or `ORG`+`GROUP_ID` on Team. Runner groups need Team.
6. **Path A only:** create the dedicated operator account and its sudoers entry; confirm `/dev/kvm` access with `getfacl`.
7. Install `/etc/gh-runner.env` (root, `600`) from the example file.
8. Install the loop script, the `gh-runner@.service` template, and the prune pair; write one `/etc/gh-runner-<owner>-<repo>.env` per repository and `enable --now gh-runner@<owner>-<repo> gh-runner-prune.timer` for each.
9. Confirm a runner appears Idle with labels `self-hosted` **and** your custom label; run the sample workflow. A runner that is online but idle forever is almost always a label mismatch.
10. **Path A:** from the guest, confirm `curl` to a host port and to the LAN prefix both fail, and that DHCP/DNS still work. **Path B:** confirm the public IP exposes only SSH.
11. Confirm this git repo still has **no** tokens, org names, hostnames, or LAN addresses.

## Out of scope

- WAN exposure on **path A** (path B has a public IP by definition and hardens it instead)
- Public DNS or router port-forwards
- Bridging the guest onto the LAN
- Mounting `/var/run/docker.sock` or Docker-in-Docker
- More than one concurrent job per machine
- Actions Runner Controller / Kubernetes
- Static cloud access keys
- Storing `/etc/gh-runner.env` or JIT configs in git

## Upstream

- Self-hosted runners: https://docs.github.com/en/actions/hosting-your-own-runners
- JIT config API: https://docs.github.com/en/rest/actions/self-hosted-runners
- Runner groups: https://docs.github.com/en/rest/actions/self-hosted-runner-groups
- GitHub meta IP ranges: https://api.github.com/meta
- actions/runner (incl. `ACTIONS_RUNNER_INPUT_*`): https://github.com/actions/runner
- Official runner image: https://github.com/actions/runner/pkgs/container/actions-runner
- Minimum version / 30-day updates: https://github.blog/changelog/2026-06-12-github-actions-minimum-version-enforcement-timeline-for-self-hosted-runners/
- Docker memory flags: https://docs.docker.com/engine/containers/resource-constraints/
- libvirt networking: https://wiki.libvirt.org/VirtualNetworking.html
