#!/bin/bash
# =============================================================================
# 00_system_prereqs_rhel9.sh  (RHEL 9 variant)
# Run on BOTH the online and offline servers before any other steps.
# Disables swap, loads required kernel modules, applies sysctl settings,
# disables firewalld, sets SELinux to permissive, and tells NetworkManager
# to leave Calico's interfaces alone.
# =============================================================================
set -euo pipefail

if [ -r /etc/os-release ]; then
    RELEASE_FILE="/etc/os-release"
else
    RELEASE_FILE="/etc/redhat-release"
fi
DISTRO="$(grep ^ID= "$RELEASE_FILE" | cut -d'=' -f2 | tr -d '"' | head -1)"
VERSION_ID="$(grep ^VERSION_ID= "$RELEASE_FILE" | cut -d'=' -f2 | tr -d '"' | head -1)"
RHEL_MAJOR="${VERSION_ID%%.*}"

case "$DISTRO" in
  rhel|centos|rocky|almalinux) ;;
  *) echo "ERROR: Unsupported OS '${DISTRO}'. This script supports RHEL 9 (and compatible) only."; exit 1 ;;
esac
if [[ "$RHEL_MAJOR" != "9" ]]; then
  echo "ERROR: This script targets RHEL 9. Detected major version: ${RHEL_MAJOR}."
  exit 1
fi

# --- Verify sudo is present (the one manual prerequisite; see README) ---
if ! command -v sudo >/dev/null 2>&1; then
  echo "ERROR: 'sudo' is not installed — it is the one manual prerequisite."
  echo "See the 'Prerequisites' section in README.md."
  echo "RHEL 9 (as root): dnf install -y sudo && usermod -aG wheel <your-user>"
  exit 1
fi

echo "=========================================="
echo " System Prerequisites Setup"
echo " Run this on BOTH online and offline servers"
echo " Detected OS: ${DISTRO} ${VERSION_ID}"
echo "=========================================="

# --- Minimum Hardware Requirements ---
MIN_CPU_CORES=8
MIN_RAM_GB=15
MIN_DISK_GB=150

echo "[0/6] Checking minimum hardware requirements..."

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
# RHEL 9 boots with cgroup v2 by default; this only trips on hosts that were
# switched back to v1 (systemd.unified_cgroup_hierarchy=0 on the kernel cmdline).
if [[ "$(stat -fc %T /sys/fs/cgroup/ 2>/dev/null || echo unknown)" != "cgroup2fs" ]]; then
  echo "      ERROR: cgroup v2 is not active — Kubernetes 1.35 requires it."
  echo "      Fix:   sudo grubby --update-kernel=ALL --args=\"systemd.unified_cgroup_hierarchy=1\""
  echo "             sudo reboot    (then re-run this script)"
  exit 1
fi
echo "      cgroup v2 OK."

# --- Disable Swap Space ---
echo "[1/6] Disabling swap..."
sudo swapoff -a
sudo sed -i '/^[^#].*\bswap\b/ s/^/#/' /etc/fstab
echo "      Swap disabled."

# --- Configure Kernel Modules ---
echo "[2/6] Configuring required kernel modules..."
sudo tee /etc/modules-load.d/k8s.conf <<EOF
ip_tables
overlay
br_netfilter
EOF

# ip_tables is deprecated on RHEL 9 (iptables-nft is the default) and may be absent.
sudo modprobe ip_tables || echo "      WARNING: ip_tables module not available — continuing (iptables-nft is used on RHEL 9)."
sudo modprobe overlay
sudo modprobe br_netfilter
echo "      Kernel modules loaded."

# --- Network & sysctl Settings ---
echo "[3/6] Applying sysctl settings for Kubernetes networking..."
sudo tee /etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-ip6tables = 1
net.bridge.bridge-nf-call-iptables  = 1
net.ipv4.ip_forward                 = 1
EOF

sudo sysctl --system > /dev/null
echo "      sysctl settings applied."

# --- Disable firewalld and set SELinux to permissive ---
echo "[4/6] Disabling firewalld and setting SELinux to permissive..."
sudo systemctl stop firewalld    2>/dev/null || true
sudo systemctl disable firewalld 2>/dev/null || true

if command -v getenforce &>/dev/null && [[ "$(getenforce)" == "Enforcing" ]]; then
  sudo setenforce 0
fi
if [[ -f /etc/selinux/config ]]; then
  sudo sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config
fi
echo "      firewalld disabled; SELinux is $(getenforce 2>/dev/null || echo 'not installed')."

# --- NetworkManager: don't manage Calico interfaces ---
# Without this, NetworkManager can interfere with Calico's routing on cali*/tunl* devices.
echo "[5/6] Configuring NetworkManager to ignore Calico interfaces..."
sudo mkdir -p /etc/NetworkManager/conf.d
sudo tee /etc/NetworkManager/conf.d/calico.conf > /dev/null <<EOF
[keyfile]
unmanaged-devices=interface-name:cali*;interface-name:tunl*;interface-name:vxlan.calico;interface-name:vxlan-v6.calico;interface-name:wireguard.cali;interface-name:wg-v6.cali
EOF
sudo systemctl reload NetworkManager 2>/dev/null || true
echo "      NetworkManager configured."

echo "[6/6] Hardware check summary:"
echo "      CPU: ${CPU_CORES} cores | RAM: ${RAM_GB} GB | Disk: ${DISK_FREE_GB} GB free"

echo ""
echo "=========================================="
echo " System prerequisites complete."
echo " Reboot recommended before continuing."
echo "=========================================="
