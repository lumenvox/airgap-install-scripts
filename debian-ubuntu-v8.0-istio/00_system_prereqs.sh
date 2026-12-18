#!/bin/bash
# =============================================================================
# 00_system_prereqs.sh
# Run on BOTH the online and offline servers before any other steps.
# Disables swap, loads required kernel modules, applies sysctl settings,
# and disables UFW and AppArmor.
# =============================================================================
set -euo pipefail

if [ -r /etc/os-release ]; then
    RELEASE_FILES="/etc/os-release"
else
    RELEASE_FILES="/etc/*-release"
fi
DISTRO="$(grep ^ID= $RELEASE_FILES | cut -d'=' -f2 | tr -d '"' | head -1)"
OS_CODENAME="$(grep ^VERSION_CODENAME= $RELEASE_FILES | cut -d'=' -f2 | tr -d '"' | head -1)"

case "$DISTRO" in
  ubuntu|debian) ;;
  *) echo "ERROR: Unsupported OS '${DISTRO}'. This script supports Ubuntu and Debian only."; exit 1 ;;
esac

# --- Verify sudo is present (the one manual prerequisite; see README) ---
if ! command -v sudo >/dev/null 2>&1; then
  echo "ERROR: 'sudo' is not installed — it is the one manual prerequisite."
  echo "See the 'Prerequisites' section in README.md."
  echo "Debian 12 (as root): apt-get update && apt-get install -y sudo && usermod -aG sudo <your-user>"
  exit 1
fi

echo "=========================================="
echo " System Prerequisites Setup"
echo " Run this on BOTH online and offline servers"
echo " Detected OS: ${DISTRO} (${OS_CODENAME})"
echo "=========================================="

# --- Minimum Hardware Requirements ---
MIN_CPU_CORES=8
MIN_RAM_GB=15
MIN_DISK_GB=150

echo "[0/5] Checking minimum hardware requirements..."

CPU_CORES="$(nproc --all)"
if [ "$CPU_CORES" -ge "$MIN_CPU_CORES" ]; then
  echo "      CPU OK: ${CPU_CORES} cores available (minimum ${MIN_CPU_CORES})."
else
  echo "      ERROR: Insufficient CPU cores. Required: ${MIN_CPU_CORES}, Available: ${CPU_CORES}."
  exit 1
fi

RAM_KB="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
RAM_GB=$(( RAM_KB / 1024 / 1024 ))
if [ "$RAM_GB" -ge "$MIN_RAM_GB" ]; then
  echo "      RAM OK: ${RAM_GB} GB available (minimum ${MIN_RAM_GB} GB)."
else
  echo "      ERROR: Insufficient RAM. Required: ${MIN_RAM_GB} GB, Available: ${RAM_GB} GB."
  exit 1
fi

DISK_FREE_KB="$(df --output=avail / | tail -1)"
DISK_FREE_GB=$(( DISK_FREE_KB / 1024 / 1024 ))
if [ "$DISK_FREE_GB" -ge "$MIN_DISK_GB" ]; then
  echo "      Disk OK: ${DISK_FREE_GB} GB free (minimum ${MIN_DISK_GB} GB)."
else
  echo "      ERROR: Insufficient disk space. Required: ${MIN_DISK_GB} GB, Available: ${DISK_FREE_GB} GB."
  exit 1
fi

# --- cgroup v2 (required by Kubernetes 1.35) ---
# Debian 12 and Ubuntu 24.04 boot with cgroup v2 by default; this only trips on
# hosts that were switched back to v1 (systemd.unified_cgroup_hierarchy=0 on the
# kernel cmdline).
if [[ "$(stat -fc %T /sys/fs/cgroup/ 2>/dev/null || echo unknown)" != "cgroup2fs" ]]; then
  echo "      ERROR: cgroup v2 is not active — Kubernetes 1.35 requires it."
  echo "      Fix:   remove systemd.unified_cgroup_hierarchy=0 from GRUB_CMDLINE_LINUX in /etc/default/grub,"
  echo "             sudo update-grub && sudo reboot    (then re-run this script)"
  exit 1
fi
echo "      cgroup v2 OK."

# --- Disable Swap Space ---
echo "[1/5] Disabling swap..."
sudo swapoff -a
sudo sed -i '/swap/ s/^\(.*\)$/#\1/g' /etc/fstab
echo "      Swap disabled."

# --- Configure Kernel Modules ---
echo "[2/5] Configuring required kernel modules..."
sudo tee /etc/modules-load.d/k8s.conf <<EOF
ip_tables
overlay
br_netfilter
EOF

sudo modprobe ip_tables
sudo modprobe overlay
sudo modprobe br_netfilter
echo "      Kernel modules loaded."

# --- Network & sysctl Settings ---
echo "[3/5] Applying sysctl settings for Kubernetes networking..."
sudo tee /etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-ip6tables = 1
net.bridge.bridge-nf-call-iptables  = 1
net.ipv4.ip_forward                 = 1
EOF

sudo sysctl --system > /dev/null
echo "      sysctl settings applied."

# --- Disable Firewall and AppArmor ---
echo "[4/5] Disabling UFW and AppArmor..."
sudo systemctl stop ufw         2>/dev/null || true
sudo systemctl disable ufw      2>/dev/null || true
sudo systemctl stop apparmor    2>/dev/null || true
sudo systemctl disable apparmor 2>/dev/null || true
echo "      UFW and AppArmor disabled."

echo "[5/5] Hardware check summary:"
echo "      CPU: ${CPU_CORES} cores | RAM: ${RAM_GB} GB | Disk: ${DISK_FREE_GB} GB free"

echo ""
echo "=========================================="
echo " System prerequisites complete."
echo " Reboot recommended before continuing."
echo "=========================================="
