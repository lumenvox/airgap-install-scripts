#!/bin/bash
# =============================================================================
# 05_offline_uninstall_rhel9.sh  —  Run on the OFFLINE server  (RHEL 9, v8.0 + Istio)
#
# Uninstalls what 03_offline_install_infra_rhel9.sh and
# 04_offline_install_platform_rhel9.sh set up. Two levels:
#
#   platform  — undo script 04 only:
#               • lumenvox Helm release + namespace + PersistentVolumes
#               • /data host directories (platform data + model files) [optional]
#               • external services (mongo/postgres/rabbitmq/redis compose stack)
#               • Istio gateway namespace (istio-ingress)
#               • MRCP-API / MRCP-Client compose stacks
#               The Kubernetes cluster and Istio itself are left running, ready
#               for a fresh run of script 04.
#
#   full      — everything above, PLUS undo script 03:
#               • kubeadm reset (destroys the cluster)
#               • Kubernetes packages, CNI configs, kubectl config
#               • Istio (control plane, Gateway API CRDs) and istioctl, Helm binary
#               • air-gap route unit, kubelet node-ip pin
#               • registry alias in /etc/hosts, containerd registry config
#               • Docker + containerd [optional]
#
# Staged assets (the rsync'd base directory) are NEVER touched — a reinstall
# does not require a new transfer from the online server.
#
# Idempotent: safe to run on a partially installed or partially uninstalled
# system; every step tolerates already-removed components.
# =============================================================================
set -uo pipefail   # NOTE: no -e — uninstall must keep going past absent pieces

if [ -r /etc/os-release ]; then
    RELEASE_FILE="/etc/os-release"
else
    RELEASE_FILE="/etc/redhat-release"
fi
DISTRO="$(grep ^ID= "$RELEASE_FILE" | cut -d'=' -f2 | tr -d '"' | head -1)"
case "$DISTRO" in
  rhel|centos|rocky|almalinux) ;;
  *) echo "ERROR: Unsupported OS '${DISTRO}'. This script supports RHEL 9 (and compatible) only."; exit 1 ;;
esac

NAMESPACE="lumenvox"
REGISTRY_HOST="my-docker-registry.com"

prompt() {
  local var="$1" label="$2" default="$3"
  read -rp "  ${label} [${default}]: " _input
  printf -v "$var" '%s' "${_input:-$default}"
}

echo ""
echo "=============================================="
echo " 05_offline_uninstall_rhel9.sh — Configuration"
echo " Press Enter to accept the value in [brackets]"
echo "=============================================="
prompt LEVEL       "Uninstall level: 'platform' (undo 04) or 'full' (undo 04+03)" "platform"
prompt WIPE_DATA   "Delete /data (platform data + copied model files)? (yes/no)"  "yes"
REMOVE_DOCKER="no"
if [[ "$LEVEL" == "full" ]]; then
  prompt REMOVE_DOCKER "Also remove Docker + containerd? (yes/no)" "no"
fi
echo ""
echo "  Level         : $LEVEL"
echo "  Wipe /data    : $WIPE_DATA"
[[ "$LEVEL" == "full" ]] && echo "  Remove Docker : $REMOVE_DOCKER"
echo ""
read -rp "  This is DESTRUCTIVE and cannot be undone. Type YES (uppercase) to proceed: " CONFIRM
[[ "$CONFIRM" == "YES" ]] || { echo "Aborted — nothing was changed. (Exactly 'YES' in uppercase is required.)"; exit 1; }

step() { echo; echo "==== $* ===="; }
HAVE_KUBECTL=false
kubectl version --client &>/dev/null && kubectl get nodes &>/dev/null && HAVE_KUBECTL=true

# =============================================================================
# PART 1 — undo script 04 (platform)
# =============================================================================

step "1  Remove LumenVox Helm release + namespace"
if $HAVE_KUBECTL; then
  helm uninstall lumenvox -n "$NAMESPACE" 2>/dev/null && echo "  Helm release removed." \
    || echo "  Helm release not present — skipping."
  kubectl delete namespace "$NAMESPACE" --ignore-not-found --timeout=120s \
    && echo "  Namespace removed." || echo "  Namespace removal timed out or absent — continuing."
else
  echo "  Kubernetes not reachable — skipping (nothing to remove or cluster already gone)."
fi

step "2  Remove PersistentVolumes"
if $HAVE_KUBECTL; then
  for PV in backends europa-cache file-store-certs file-store-data grammarlogs \
            lang neuronmodels root tts-cache; do
    kubectl delete pv "$PV" --ignore-not-found --timeout=30s 2>/dev/null
  done
  echo "  PersistentVolumes removed."
fi

step "3  Remove the Istio gateway namespace"
# The chart-rendered Gateway lives in istio-ingress; helm uninstall normally removes
# it, this covers a failed/partial uninstall. Istio itself (istio-system) stays —
# it belongs to script 03 and is removed by the 'full' level.
if $HAVE_KUBECTL; then
  kubectl delete namespace istio-ingress --ignore-not-found --timeout=120s 2>/dev/null \
    && echo "  istio-ingress namespace removed (or absent)." \
    || echo "  istio-ingress removal timed out — continuing."
fi

step "4  Stop and remove external services (mongo/postgres/rabbitmq/redis)"
if [[ -d "$HOME/external-services" ]]; then
  # sudo: the docker group may not be active in this session
  (cd "$HOME/external-services" && sudo docker compose down -v 2>/dev/null) \
    && echo "  Compose stack + volumes removed." \
    || echo "  Compose stack not running — continuing."
  # containers write root-owned files into this tree — needs sudo
  sudo rm -rf "$HOME/external-services"
  echo "  $HOME/external-services removed."
else
  echo "  Not present — skipping."
fi

step "5  Stop and remove MRCP-API / MRCP-Client"
for D in "$HOME/mrcp-api/docker" "$HOME/mrcp-client"; do
  if [[ -d "$D" ]]; then
    (cd "$D" && sudo docker compose down -v 2>/dev/null)
  fi
done
# container logs in these trees are root-owned — needs sudo
sudo rm -rf "$HOME/mrcp-api" "$HOME/mrcp-client"
echo "  MRCP directories removed (if they existed)."

step "6  Platform data on disk (/data)"
if [[ "${WIPE_DATA,,}" == "yes" ]]; then
  sudo rm -rf /data
  echo "  /data removed."
else
  echo "  Kept /data as requested."
fi

if [[ "$LEVEL" != "full" ]]; then
  echo ""
  echo "=========================================="
  echo " Platform uninstall complete."
  echo " The Kubernetes cluster is still running — re-run"
  echo " 04_offline_install_platform_rhel9.sh to reinstall the platform."
  echo "=========================================="
  exit 0
fi

# =============================================================================
# PART 2 — undo script 03 (infrastructure) — LEVEL=full only
# =============================================================================

step "7  kubeadm reset (destroys the cluster)"
if command -v kubeadm &>/dev/null; then
  sudo kubeadm reset -f 2>/dev/null && echo "  kubeadm reset done." \
    || echo "  kubeadm reset failed or nothing to reset — continuing."
fi
sudo rm -rf /etc/kubernetes /var/lib/etcd /etc/cni/net.d /var/lib/cni "$HOME/.kube"
echo "  Kubernetes state directories removed."

step "8  Flush Kubernetes/Calico iptables rules and network interfaces"
sudo iptables -F 2>/dev/null; sudo iptables -t nat -F 2>/dev/null
sudo iptables -t mangle -F 2>/dev/null; sudo iptables -X 2>/dev/null
sudo ip link delete tunl0 2>/dev/null
for L in $(ip -o link show 2>/dev/null | awk -F': ' '/cali/{print $2}' | cut -d'@' -f1); do
  sudo ip link delete "$L" 2>/dev/null
done
echo "  iptables flushed, CNI interfaces removed."

step "9  Remove Kubernetes packages"
sudo systemctl stop kubelet 2>/dev/null
sudo dnf remove -y --disablerepo='*' kubeadm kubectl kubelet kubernetes-cni cri-tools 2>/dev/null
sudo rm -f /etc/sysconfig/kubelet
echo "  Kubernetes packages removed."

step "10  Remove Istio CLI and Helm binary"
# The cluster is already gone, so only the client binaries are left to remove
sudo rm -f /usr/local/bin/istioctl /usr/local/bin/helm
echo "  istioctl and Helm removed."

step "11  Remove air-gap network fixes"
if [[ -f /etc/systemd/system/lumenvox-airgap-routes.service ]]; then
  sudo systemctl disable lumenvox-airgap-routes.service 2>/dev/null
  sudo rm -f /etc/systemd/system/lumenvox-airgap-routes.service
  sudo systemctl daemon-reload
  echo "  Route unit removed."
fi
sudo ip route del 10.96.0.0/12 2>/dev/null
sudo ip route del 169.254.1.1 2>/dev/null
echo "  Routes removed (if present)."

step "12  Remove registry configuration"
sudo sed -i "/${REGISTRY_HOST}/d" /etc/hosts
sudo rm -rf "/etc/containerd/certs.d/${REGISTRY_HOST}:5000" 2>/dev/null
echo "  Registry alias and containerd registry config removed."

step "13  Docker + containerd"
if [[ "${REMOVE_DOCKER,,}" == "yes" ]]; then
  sudo systemctl stop docker containerd 2>/dev/null
  sudo dnf remove -y --disablerepo='*' docker-ce docker-ce-cli docker-buildx-plugin docker-compose-plugin containerd.io 2>/dev/null
  sudo rm -rf /var/lib/docker /var/lib/containerd /etc/docker /etc/containerd
  echo "  Docker and containerd removed."
else
  echo "  Docker kept as requested (registry settings in /etc/docker/daemon.json remain)."
fi

echo ""
echo "=========================================="
echo " Full uninstall complete."
echo ""
echo " NOT undone (by design):"
echo "   • staged assets in the base directory (reinstall needs no re-transfer)"
echo "   • system prereqs from 00 (swap off, kernel modules, sysctl,"
echo "     firewalld disabled, SELinux permissive, NetworkManager calico.conf)"
echo "   • staged prerequisite RPMs (container-selinux, iptables, conntrack, ...)"
echo "   • sudo/openssh/rsync base packages"
echo ""
echo " A reboot is recommended before reinstalling"
echo " (clears any lingering network/iptables state)."
echo " To reinstall: 03_offline_install_infra_rhel9.sh, then 04_offline_install_platform_rhel9.sh."
echo "=========================================="
