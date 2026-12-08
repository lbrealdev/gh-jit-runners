#!/usr/bin/env bash
# Isolate a libvirt guest bridge from the host and the LAN.
# Owns only table inet gh_runner_isolation. Never flushes the whole ruleset.
# Egress allowlisting to GitHub is documented in docs/deployment.md; this
# script enforces reachability, not destination allowlists.
set -euo pipefail

TABLE=gh_runner_isolation
FAMILY=inet
DEFAULT_BRIDGE=virbr0
DEFAULT_GATEWAY=192.168.122.1
UNIT_NAME=gh-runner-isolation.service
UNIT_FILE=/etc/systemd/system/${UNIT_NAME}
SELF=$(readlink -f -- "$0")

# Every RFC1918 range a guest must not reach. The LAN prefix is separate so the
# operator can validate it, but these cover networks that get forgotten
# (other VLANs, VPN peer addresses, link-local metadata endpoints).
PRIVATE_V4="10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16"

usage() {
  echo "Usage: $0 --lan-cidr CIDR [--bridge NAME] [--gateway IP]" >&2
  echo "       $0 --remove" >&2
  echo "Must run as root. Example CIDR (documentation range only): 192.0.2.0/24" >&2
  echo "  --lan-cidr CIDR    IPv4 prefix the guest must not reach (required unless --remove)" >&2
  echo "  --bridge NAME      libvirt bridge (default: ${DEFAULT_BRIDGE})" >&2
  echo "  --gateway IP       libvirt bridge address, kept reachable for DHCP/DNS" >&2
  echo "                     (default: ${DEFAULT_GATEWAY})" >&2
  echo "  --print-only       print the nft ruleset and exit without applying" >&2
  echo "  --persist          install a systemd unit that reapplies the table at boot" >&2
  echo "  --remove           delete table ${FAMILY} ${TABLE} and its unit" >&2
  echo "Do not run nft flush ruleset, and do not enable nftables.service with a" >&2
  echo "/etc/nftables.conf that starts with it: that wipes libvirt's own rules." >&2
  exit 2
}

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "Run as root." >&2
    exit 1
  fi
}

valid_ipv4_cidr() {
  local cidr=$1 ip prefix
  local a b c d
  if [[ ! "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]; then
    return 1
  fi
  ip=${cidr%/*}
  prefix=${cidr#*/}
  IFS=. read -r a b c d <<<"$ip"
  for oct in "$a" "$b" "$c" "$d"; do
    if ((oct < 0 || oct > 255)); then
      return 1
    fi
  done
  if ((prefix < 0 || prefix > 32)); then
    return 1
  fi
}

valid_ipv4() {
  local ip=$1
  local a b c d
  if [[ ! "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    return 1
  fi
  IFS=. read -r a b c d <<<"$ip"
  for oct in "$a" "$b" "$c" "$d"; do
    if ((oct < 0 || oct > 255)); then
      return 1
    fi
  done
}

valid_bridge() {
  local name=$1
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,14}$ ]]
}

table_exists() {
  nft list table "$FAMILY" "$TABLE" >/dev/null 2>&1
}

need_nft() {
  if ! command -v nft >/dev/null 2>&1; then
    echo "nft is required. Install nftables (see host-kvm-setup.sh)." >&2
    exit 1
  fi
}

remove_table() {
  if table_exists; then
    nft delete table "$FAMILY" "$TABLE"
    echo "Removed table ${FAMILY} ${TABLE}."
  else
    echo "Table ${FAMILY} ${TABLE} is not present."
  fi
  if [[ -f "$UNIT_FILE" ]]; then
    systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
    rm -f -- "$UNIT_FILE"
    systemctl daemon-reload
    echo "Removed ${UNIT_NAME}."
  fi
}

# A dedicated unit instead of nftables.service: a stock /etc/nftables.conf that
# starts with "flush ruleset" would wipe libvirt's own NAT rules on every
# reload. This unit only adds our table, ordered after the bridge exists.
install_unit() {
  local cidr=$1 bridge=$2 gateway=$3
  mkdir -p "$(dirname "$UNIT_FILE")"
  cat >"$UNIT_FILE" <<EOF
[Unit]
Description=Isolate libvirt guest bridge from the host and LAN (${TABLE})
After=libvirtd.service virtqemud.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF} --lan-cidr ${cidr} --bridge ${bridge} --gateway ${gateway}

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "$UNIT_FILE"
  systemctl daemon-reload
  systemctl enable "$UNIT_NAME" >/dev/null
  echo "Installed and enabled ${UNIT_NAME}."
}

# Emit the table definition on stdout so --print-only can be reviewed first.
render_table() {
  local bridge=$1 cidr=$2 gateway=$3
  echo "table ${FAMILY} ${TABLE} {"

  # Guest -> host is INPUT, not FORWARD. Without this chain the guest keeps
  # reaching every service the hypervisor listens on (SSH, Cockpit, an inference
  # API on 8080, NFS, Syncthing). DHCP and DNS to the bridge address stay
  # reachable, because libvirt's dnsmasq serves them there.
  echo "  chain input {"
  echo "    type filter hook input priority filter; policy accept;"
  echo "    iifname \"${bridge}\" ct state established,related accept"
  # DHCP from a guest is a broadcast (0.0.0.0 -> 255.255.255.255:67), so it never
  # matches the gateway address. Match the port, not the destination.
  echo "    iifname \"${bridge}\" udp sport 68 udp dport 67 accept"
  echo "    iifname \"${bridge}\" ip daddr ${gateway} udp dport 53 accept"
  echo "    iifname \"${bridge}\" ip daddr ${gateway} tcp dport 53 accept"
  echo "    iifname \"${bridge}\" drop"
  echo "  }"
  echo

  echo "  chain forward {"
  echo "    type filter hook forward priority filter; policy accept;"
  echo "    ct state established,related accept"
  echo "    iifname \"${bridge}\" ip daddr ${cidr} drop"
  echo "    iifname \"${bridge}\" ip daddr { ${PRIVATE_V4} } drop"
  echo "  }"
  echo "}"
}

apply_table() {
  local bridge=$1 cidr=$2 gateway=$3
  if table_exists; then
    nft delete table "$FAMILY" "$TABLE"
  fi
  render_table "$bridge" "$cidr" "$gateway" | nft -f -
  echo "Applied table ${FAMILY} ${TABLE}:"
  echo "  guest -> host services: dropped (DHCP/DNS to ${gateway} kept)"
  echo "  guest -> ${cidr} and every RFC1918 range: dropped"
  echo "This change is in the live ruleset only."
  if [[ "$PERSIST" -eq 1 ]]; then
    install_unit "$cidr" "$bridge" "$gateway"
  else
    echo "Re-run with --persist to install ${UNIT_NAME} and survive a reboot."
    echo "Do not enable nftables.service if /etc/nftables.conf starts with"
    echo "'flush ruleset': that wipes this table and libvirt's own rules."
  fi
}

lan_cidr=""
bridge=$DEFAULT_BRIDGE
gateway=$DEFAULT_GATEWAY
remove=0
print_only=0
PERSIST=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --lan-cidr)
      lan_cidr=${2:?missing CIDR}
      shift 2
      ;;
    --bridge)
      bridge=${2:?missing NAME}
      shift 2
      ;;
    --gateway)
      gateway=${2:?missing IP}
      shift 2
      ;;
    --remove)
      remove=1
      shift
      ;;
    --print-only)
      print_only=1
      shift
      ;;
    --persist)
      PERSIST=1
      shift
      ;;
    -h | --help) usage ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      ;;
  esac
done

if ! valid_bridge "$bridge"; then
  echo "Invalid --bridge value." >&2
  exit 1
fi

if [[ "$remove" -eq 1 ]]; then
  require_root
  need_nft
  remove_table
  exit 0
fi

if [[ -z "$lan_cidr" ]]; then
  echo "--lan-cidr is required (documentation example: 192.0.2.0/24)." >&2
  usage
fi
if ! valid_ipv4_cidr "$lan_cidr"; then
  echo "Invalid --lan-cidr. Use an IPv4 prefix such as 192.0.2.0/24." >&2
  exit 1
fi
if ! valid_ipv4 "$gateway"; then
  echo "Invalid --gateway. Use the libvirt bridge address, e.g. ${DEFAULT_GATEWAY}." >&2
  exit 1
fi

if [[ "$print_only" -eq 1 ]]; then
  render_table "$bridge" "$lan_cidr" "$gateway"
  exit 0
fi

require_root
need_nft
apply_table "$bridge" "$lan_cidr" "$gateway"
