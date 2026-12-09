#!/usr/bin/env bash
# Install KVM/libvirt packages and the default NAT network on Debian or Ubuntu.
# Run as root. Safe to re-run. Does not create guests and does not change nftables.
set -euo pipefail

usage() {
  echo "Usage: $0 [--add-user [NAME]]"
  echo "Debian/Ubuntu only. Must run as root."
  echo "  --add-user [NAME]  add NAME (or SUDO_USER if NAME is omitted) to libvirt and kvm."
}

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "Run as root." >&2
    exit 1
  fi
}

require_debian_ubuntu() {
  local id like word
  if [[ ! -f /etc/os-release ]]; then
    echo "Missing /etc/os-release. This script supports Debian and Ubuntu only." >&2
    exit 1
  fi
  # shellcheck source=/dev/null
  . /etc/os-release
  id=${ID:-}
  like=${ID_LIKE:-}
  if [[ "$id" == debian || "$id" == ubuntu ]]; then
    return 0
  fi
  for word in $like; do
    if [[ "$word" == debian || "$word" == ubuntu ]]; then
      return 0
    fi
  done
  echo "This script supports Debian and Ubuntu only (found ID=${id:-unknown})." >&2
  exit 1
}

unit_exists() {
  systemctl cat "$1" >/dev/null 2>&1
}

qemu_system_pkg() {
  local machine pkg
  machine=$(uname -m)
  case "$machine" in
    x86_64 | amd64 | i686 | i386) pkg=qemu-system-x86 ;;
    aarch64 | arm64 | armv7l | armv6l | armhf) pkg=qemu-system-arm ;;
    ppc64le | ppc64 | ppc) pkg=qemu-system-ppc ;;
    s390x) pkg=qemu-system-s390x ;;
    riscv64) pkg=qemu-system-riscv ;;
    *) pkg=qemu-system ;;
  esac
  if apt-cache show "$pkg" >/dev/null 2>&1; then
    printf '%s\n' "$pkg"
    return 0
  fi
  if apt-cache show qemu-system >/dev/null 2>&1; then
    printf '%s\n' qemu-system
    return 0
  fi
  echo "No qemu-system package is available for this architecture (${machine})." >&2
  exit 1
}

virt_install_pkg() {
  if apt-cache show virtinst >/dev/null 2>&1; then
    printf '%s\n' virtinst
    return 0
  fi
  if apt-cache show virt-install >/dev/null 2>&1; then
    printf '%s\n' virt-install
    return 0
  fi
  echo "Neither virtinst nor virt-install is available." >&2
  exit 1
}

ensure_kvm() {
  local machine kvm_mod
  machine=$(uname -m)
  case "$machine" in
    x86_64 | amd64 | i686 | i386)
      if grep -qw vmx /proc/cpuinfo; then
        kvm_mod=kvm_intel
      elif grep -qw svm /proc/cpuinfo; then
        kvm_mod=kvm_amd
      else
        echo "CPU virtualization flag (vmx or svm) not found. Enable VT-x/AMD-V in firmware." >&2
        exit 1
      fi
      modprobe kvm >/dev/null 2>&1 || true
      modprobe "$kvm_mod" >/dev/null 2>&1 || true
      if [[ ! -e /dev/kvm ]]; then
        echo "/dev/kvm is not present after loading ${kvm_mod}. Enable VT-x/AMD-V in firmware and reboot." >&2
        exit 1
      fi
      ;;
    *)
      # Non-x86 (e.g. arm64) has no vmx/svm flags. Require /dev/kvm only.
      modprobe kvm >/dev/null 2>&1 || true
      if [[ ! -e /dev/kvm ]]; then
        echo "/dev/kvm is not present after loading kvm. Enable virtualization in firmware (or nested KVM on the host) and reboot." >&2
        exit 1
      fi
      ;;
  esac
}

install_packages() {
  local qemu_pkg virt_pkg
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  qemu_pkg=$(qemu_system_pkg)
  virt_pkg=$(virt_install_pkg)
  # dnsmasq-base: Ubuntu LTS lists it as Recommends of libvirt-daemon-system
  # (noble/jammy Packages). --no-install-recommends would skip it and net-start
  # fails without DHCP/DNS on virbr0. Debian trixie already Depends on it via
  # libvirt-daemon-driver-network; listing it here is a no-op there.
  # NAT firewall: Ubuntu Depends iptables|firewalld; Debian driver Depends
  # iptables|nftables. nftables is already installed below.
  apt-get install -y --no-install-recommends \
    "$qemu_pkg" \
    qemu-utils \
    libvirt-daemon-system \
    libvirt-clients \
    "$virt_pkg" \
    cloud-image-utils \
    nftables \
    dnsmasq-base
}

enable_libvirt() {
  local unit
  if unit_exists libvirtd.service; then
    systemctl enable --now libvirtd.service
    return 0
  fi
  for unit in virtqemud.socket virtqemud.service virtnetworkd.socket virtnetworkd.service; do
    if unit_exists "$unit"; then
      systemctl enable --now "$unit"
    fi
  done
  if ! unit_exists virtqemud.socket && ! unit_exists virtqemud.service; then
    echo "Neither libvirtd.service nor virtqemud is available." >&2
    exit 1
  fi
}

wait_for_virsh() {
  local _
  for _ in $(seq 1 20); do
    if virsh net-list --all >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  echo "virsh is not ready after enabling libvirt." >&2
  exit 1
}

ensure_default_network() {
  local xml=/usr/share/libvirt/networks/default.xml
  if ! virsh net-list --all --name | grep -qx default; then
    if [[ ! -f "$xml" ]]; then
      echo "libvirt default network is not defined and ${xml} is missing." >&2
      exit 1
    fi
    virsh net-define "$xml"
  fi
  if [[ "$(virsh net-info default | awk '/^Active:/{print $2}')" != yes ]]; then
    virsh net-start default
  fi
  if [[ "$(virsh net-info default | awk '/^Autostart:/{print $2}')" != yes ]]; then
    virsh net-autostart default
  fi
}

in_group() {
  local user=$1 group=$2
  id -nG "$user" | tr ' ' '\n' | grep -qx "$group"
}

add_operator() {
  local user=$1 group added=0
  if ! getent passwd "$user" >/dev/null; then
    echo "User ${user} does not exist." >&2
    exit 1
  fi
  for group in libvirt kvm; do
    if ! getent group "$group" >/dev/null; then
      echo "Group ${group} does not exist; skipping." >&2
      continue
    fi
    if in_group "$user" "$group"; then
      echo "${user} is already in ${group}."
      continue
    fi
    usermod -aG "$group" "$user"
    echo "Added ${user} to ${group}."
    added=1
  done
  if [[ "$added" -eq 1 ]]; then
    echo "Re-login (or open a new session) for group membership to apply."
  fi
}

print_summary() {
  echo
  echo "Host KVM/libvirt setup is complete."
  echo "  /dev/kvm: present"
  echo "  default network: defined, started, autostart"
  echo "  Next: create the runner guest, then isolate it with host-nft-isolate.sh."
  if command -v virt-host-validate >/dev/null 2>&1; then
    virt-host-validate qemu || true
  fi
}

add_user=""
add_user_flag=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --add-user)
      add_user_flag=1
      if [[ $# -ge 2 && "$2" != -* ]]; then
        add_user=$2
        shift 2
      else
        shift
      fi
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$add_user_flag" -eq 1 && -z "$add_user" ]]; then
  add_user=${SUDO_USER:-}
  if [[ -z "$add_user" ]]; then
    echo "--add-user needs a name, or run via sudo so SUDO_USER is set." >&2
    exit 1
  fi
fi

require_root
require_debian_ubuntu
ensure_kvm
install_packages
enable_libvirt
wait_for_virsh
ensure_default_network
if [[ "$add_user_flag" -eq 1 ]]; then
  add_operator "$add_user"
fi
print_summary
