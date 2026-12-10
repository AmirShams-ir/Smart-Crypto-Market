#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Smart-Crypto-Market Bootstrap
# Prepares a dedicated Debian/Ubuntu x86_64 host (Hatron Tiny / Intel J1900).
# By AmirShams-ir/Smart-Crypto-Market; application dependencies are installed
# separately by ./install.sh as an unprivileged application user.
# -----------------------------------------------------------------------------

set -Eeuo pipefail
IFS=$'\n\t'
umask 022

SCRIPT_NAME="$(basename "$0")"
LOG_FILE="/var/log/market-adviser-bootstrap.log"
BACKUP_DIR="/var/backups/market-adviser-bootstrap/$(date +%Y%m%d-%H%M%S)"
APT_RETRY="/etc/apt/apt.conf.d/80-market-adviser-retries"
SYSCTL_FILE="/etc/sysctl.d/90-market-adviser.conf"
JOURNAL_DIR="/etc/systemd/journald.conf.d"

info(){ printf '\033[34m[INFO]\033[0m %s\n' "$*"; }
ok(){ printf '\033[32m[ OK ]\033[0m %s\n' "$*"; }
warn(){ printf '\033[33m[WARN]\033[0m %s\n' "$*"; }
die(){ printf '\033[31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || {
  command -v sudo >/dev/null 2>&1 || die "Run as root or install sudo."
  exec sudo --preserve-env=PATH bash "$0" "$@"
}

mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

trap 'rc=$?; if [[ $rc -ne 0 ]]; then warn "Failed (exit $rc). See $LOG_FILE"; fi' EXIT

[[ -r /etc/os-release ]] || die "Cannot detect operating system."
# shellcheck disable=SC1091
source /etc/os-release

case "${ID:-}" in
  debian)
    case "${VERSION_ID:-}" in
      12) CODENAME=bookworm ;;
      13) CODENAME=trixie ;;
      *) die "Supported Debian versions: 12/13 (detected ${VERSION_ID:-unknown})." ;;
    esac
    OS_FAMILY=debian
    ;;
  ubuntu)
    case "${VERSION_ID:-}" in
      22.04) CODENAME=jammy ;;
      24.04) CODENAME=noble ;;
      *) die "Supported Ubuntu versions: 22.04/24.04 (detected ${VERSION_ID:-unknown})." ;;
    esac
    OS_FAMILY=ubuntu
    ;;
  *)
    die "Unsupported OS: ${PRETTY_NAME:-unknown}. Use Debian 12/13 or Ubuntu 22.04/24.04."
    ;;
esac

ARCH="$(dpkg --print-architecture 2>/dev/null || true)"
[[ "$ARCH" == amd64 ]] || die "This bootstrap targets x86_64/amd64 Hatron hardware; detected architecture: ${ARCH:-unknown}."

if [[ -f /etc/armbian-release || "${ID:-}" == armbian ]]; then
  die "Armbian detected. This Intel x86_64 host bootstrap is not intended for Armbian."
fi

RAM_MB="$(awk '/MemTotal:/ {print int($2/1024)}' /proc/meminfo)"
CPU_COUNT="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
ROOT_FS="$(findmnt -n -o FSTYPE / 2>/dev/null || echo unknown)"
ROOT_SOURCE="$(findmnt -n -o SOURCE / 2>/dev/null || echo unknown)"

info "Market Adviser host bootstrap"
info "OS: ${PRETTY_NAME:-unknown} | codename: $CODENAME | arch: $ARCH"
info "CPU threads: $CPU_COUNT | RAM: ${RAM_MB} MiB | root: $ROOT_SOURCE ($ROOT_FS)"
info "Target profile: low-power Intel J1900 / 4 GiB RAM"
if [[ "$RAM_MB" -lt 2048 ]]; then warn "Detected less than 2 GiB RAM; advanced analytics workloads may need reduced concurrency."; fi
ROOT_FREE_MB="$(df -Pm / | awk 'NR==2 {print $4}')"
if [[ "$ROOT_FREE_MB" -lt 2048 ]]; then die "At least 2 GiB free on / is recommended before provisioning; found ${ROOT_FREE_MB} MiB."; fi

mkdir -p "$BACKUP_DIR"
backup_file(){
  local file="$1"
  [[ -e "$file" || -L "$file" ]] || return 0
  mkdir -p "$BACKUP_DIR$(dirname "$file")"
  cp -a "$file" "$BACKUP_DIR$file"
}
backup_file "$APT_RETRY"
backup_file "$SYSCTL_FILE"
backup_file "$JOURNAL_DIR/market-adviser.conf"
ok "APT and tuning configuration backups: $BACKUP_DIR"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

# ---------------------------------------------------------------------------
# Preserve current APT sources and administrator-selected mirrors. This is
# important on Debian 12/13 systems that use deb822 .sources definitions.
info "Preserving existing APT repositories; configuring retry/time-out policy only."

cat > "$APT_RETRY" <<'EOF'
Acquire::Retries "3";
Acquire::http::Timeout "20";
Acquire::https::Timeout "20";
Dpkg::Use-Pty "0";
EOF

ok "APT retry/time-out policy configured; existing APT repositories preserved."

# ---------------------------------------------------------------------------
# DNS: configure only when systemd-resolved is already the active resolver.
# Do not replace /etc/resolv.conf, disable a network manager, or hard-code
# interface addresses. NetworkManager/ifupdown configurations stay untouched.
# ---------------------------------------------------------------------------
# Preserve the active resolver and site-specific DNS/security policy.
# Do not hard-code public DNS or alter /etc/resolv.conf/network-manager settings.
if command -v resolvectl >/dev/null 2>&1 &&
   systemctl is-active --quiet systemd-resolved 2>/dev/null; then
  resolvectl flush-caches || warn "Could not flush systemd-resolved cache."
  ok "Existing systemd-resolved configuration preserved."
else
  warn "Existing DNS/network manager configuration preserved unchanged."
fi

# Verify DNS resolution after preserving the active resolver configuration.
# Test the repositories for the detected distribution; do not change DNS settings.
case "$OS_FAMILY" in
  debian) DNS_CHECK_HOSTS=(deb.debian.org security.debian.org) ;;
  ubuntu) DNS_CHECK_HOSTS=(archive.ubuntu.com security.ubuntu.com) ;;
esac

DNS_RESOLVED=0
for host in "${DNS_CHECK_HOSTS[@]}"; do
  if getent ahosts "$host" >/dev/null 2>&1; then
    ok "DNS resolution successful: $host"
    DNS_RESOLVED=$((DNS_RESOLVED + 1))
  else
    warn "DNS resolution failed: $host"
  fi
done
[[ "$DNS_RESOLVED" -gt 0 ]] || die "DNS resolution check failed for all configured distribution repository hosts. Fix DNS/network access and rerun."

# GitHub is useful for later project operations, but is not required for APT.
if getent ahosts github.com >/dev/null 2>&1; then
  ok "DNS resolution successful: github.com"
else
  warn "github.com did not resolve; repository access may be unavailable."
fi

# ---------------------------------------------------------------------------
# NTP Setting.
# ---------------------------------------------------------------------------
mkdir -p /etc/systemd/timesyncd.conf.d
backup_file /etc/systemd/timesyncd.conf.d/ipv4.conf
cat > /etc/systemd/timesyncd.conf.d/ipv4.conf <<'EOF'
[Time]
NTP=162.159.200.1 162.159.200.123
FallbackNTP=185.248.188.98
EOF

timedatectl show-timesync --all
timedatectl set-ntp true
timedatectl status

# ---------------------------------------------------------------------------
# Update base system and install tools required by the application's installer.
# ---------------------------------------------------------------------------
info "Refreshing APT indexes..."
apt-get update
if [[ "${BOOTSTRAP_FULL_UPGRADE:-0}" == "1" ]]; then
  info "BOOTSTRAP_FULL_UPGRADE=1: applying full package upgrade."
  apt-get -y upgrade
else
  info "Skipping full distribution upgrade (set BOOTSTRAP_FULL_UPGRADE=1 to opt in)."
fi
apt-get install -y --no-install-recommends \
  ca-certificates curl wget git gnupg lsb-release \
  build-essential pkg-config \
  python3 python3-venv python3-pip python3-dev \
  libopenblas0-pthread libgfortran5 \
  sqlite3 libsqlite3-0 \
  vnstat ethtool irqbalance \
  unattended-upgrades needrestart
ok "Base system updated and prerequisites installed."

# ---------------------------------------------------------------------------
# Time synchronization: keep local timezone; enable chrony only if available.
# ---------------------------------------------------------------------------
if systemctl list-unit-files systemd-timesyncd.service >/dev/null 2>&1; then
  systemctl enable --now systemd-timesyncd.service || warn "systemd-timesyncd could not be enabled."
fi

# ---------------------------------------------------------------------------
# Memory profile for 4 GiB machine:
# - Add a modest 2 GiB swap only when the system has no active swap.
# - Do not add zram on top of an already configured zram/swap arrangement.
# - swappiness is moderate; no OOM killer daemon is installed.
# ---------------------------------------------------------------------------
if ! swapon --noheadings --show 2>/dev/null | grep -q .; then
  if [[ ! -e /swapfile ]]; then
    info "Creating a 2 GiB swapfile (no active swap was found)..."
    if fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none; then
      chmod 600 /swapfile
      mkswap /swapfile >/dev/null
      swapon /swapfile
      grep -qE '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab ||
        printf '/swapfile none swap sw,pri=10 0 0\n' >> /etc/fstab
      ok "2 GiB swapfile enabled."
    else
      rm -f /swapfile
      warn "Could not create swapfile; continuing without it."
    fi
  else
    warn "/swapfile already exists but is not active; leaving it untouched."
  fi
else
  ok "Existing swap detected; no additional swap was created."
fi

SWAPPINESS=20
cat > "$SYSCTL_FILE" <<EOF
# Market Adviser - conservative settings for Intel J1900 / 4 GiB RAM
vm.swappiness=$SWAPPINESS
vm.vfs_cache_pressure=100
vm.dirty_background_ratio=5
vm.dirty_ratio=15
vm.overcommit_memory=0
fs.file-max=131072

# Moderate TCP defaults; avoid oversized hosting-server socket buffers.
net.core.default_qdisc=fq
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_syncookies=1
net.ipv4.tcp_fin_timeout=30
net.ipv4.ip_local_port_range=10240 65535
net.ipv4.conf.all.accept_redirects=0
net.ipv4.conf.default.accept_redirects=0
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.default.send_redirects=0
EOF

# Enable BBR only if the running kernel reports support.
modprobe tcp_bbr 2>/dev/null || true
if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
  cat >> "$SYSCTL_FILE" <<'EOF'
net.ipv4.tcp_congestion_control=bbr
EOF
  ok "TCP BBR is supported and enabled."
else
  warn "TCP BBR is not available on the running kernel; using kernel default congestion control."
fi

sysctl --system >/dev/null
ok "Conservative kernel/network tuning applied."

# ---------------------------------------------------------------------------
# CPU: let the kernel select the supported governor; do not force performance.
# irqbalance helps distribute device interrupts on multi-core systems.
# ---------------------------------------------------------------------------
if command -v cpupower >/dev/null 2>&1; then
  cpupower frequency-info >/dev/null 2>&1 || true
fi
if systemctl list-unit-files irqbalance.service >/dev/null 2>&1; then
  systemctl enable --now irqbalance || warn "irqbalance could not be enabled."
fi

# ---------------------------------------------------------------------------
# Journald size cap and unattended security updates.
# ---------------------------------------------------------------------------
if systemctl list-unit-files systemd-journald.service >/dev/null 2>&1; then
  mkdir -p "$JOURNAL_DIR"
  cat > "$JOURNAL_DIR/market-adviser.conf" <<'EOF'
[Journal]
SystemMaxUse=200M
RuntimeMaxUse=100M
MaxRetentionSec=1month
EOF
  systemctl restart systemd-journald || warn "Could not restart journald."
fi

if command -v dpkg-reconfigure >/dev/null 2>&1; then
  dpkg-reconfigure -f noninteractive unattended-upgrades >/dev/null 2>&1 || true
fi

# Do not add a second memory-compression layer or alter any existing zram
# configuration. The optional swapfile above is used only when no swap exists.
if lsblk -o NAME 2>/dev/null | grep -q '^zram' ||
   grep -qE '^[[:space:]]*/dev/zram' /proc/swaps 2>/dev/null; then
  ok "Existing zram device detected; leaving its configuration unchanged."
else
  info "No zram device detected; leaving zram disabled for predictable memory use."
fi

# ---------------------------------------------------------------------------
# CPU/memory/storage diagnostics; no partition changes or disk trimming.
# ---------------------------------------------------------------------------
info "Host diagnostics:"
lscpu 2>/dev/null | grep -E 'Model name|CPU\(s\)|Architecture' | head -n 5 || true
free -h
df -h /
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null || true

# APT cache cleanup only; preserve downloaded package configuration.
apt-get autoremove -y
apt-get autoclean -y

ok "Market Adviser host bootstrap completed."
info "Log: $LOG_FILE"
info "Backup: $BACKUP_DIR"
info "Next: clone the repository as the normal application user; run the project installer from its documented application directory."
info "After installation, set up systemd timers with scripts/install-timers.sh (review APP_DIR/user first)."
info "A reboot is recommended if the kernel or core system libraries were upgraded."
