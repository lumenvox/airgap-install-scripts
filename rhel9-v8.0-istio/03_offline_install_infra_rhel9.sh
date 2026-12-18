#!/bin/bash
# =============================================================================
# 03_offline_install_infra_rhel9.sh  —  Run on the OFFLINE server  (RHEL 9, v8.0 + Istio)
#
# Installs and configures all infrastructure components:
#   • Docker + containerd (from local .rpm packages)
#   • Containerd configured for the private registry
#   • crictl
#   • Kubernetes (kubelet, kubeadm, kubectl)
#   • Loads all K8s and Calico images via ctr
#   • kubeadm init — initializes the control plane
#   • kubectl configured for the current user
#   • Node untainted for single-node workloads
#   • Calico CNI installed
#   • Istio service mesh + Gateway API CRDs installed (images pulled from the
#     private registry)
#   • Helm installed
#
# Prerequisites:
#   • 00_system_prereqs_rhel9.sh already run on this server
#   • Base directory rsynced from the online server
#   • /etc/hosts already contains the offline server hostname and registry entry
#
# IMPORTANT: the staged .rpm packages must come from the same RHEL 9 minor
# release (or older) as this server — newer packages may need newer libraries.
#
# Edit the CONFIG section before running.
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
echo "Detected OS: ${DISTRO} ${VERSION_ID}"

# Kubernetes 1.35 refuses to start the kubelet on cgroup v1 (RHEL 9 defaults to v2)
if [[ "$(stat -fc %T /sys/fs/cgroup/ 2>/dev/null || echo unknown)" != "cgroup2fs" ]]; then
  echo "ERROR: cgroup v2 is not active — Kubernetes 1.35 requires it."
  echo "       sudo grubby --update-kernel=ALL --args=\"systemd.unified_cgroup_hierarchy=1\""
  echo "       sudo reboot    (then re-run this script)"
  exit 1
fi

# =============================================================================
# CONFIG  (hardcoded — change only if your registry hostname differs)
# =============================================================================
REGISTRY_HOST="my-docker-registry.com"
REGISTRY_PORT="5000"
REGISTRY="${REGISTRY_HOST}:${REGISTRY_PORT}"

K8S_PATCH_VERSION="v1.35.10"
HELM_VERSION="v3.19.2"
ISTIO_VERSION="1.32.1"
GATEWAY_API_VERSION="v1.7.0"
# =============================================================================

# ---------------------------------------------------------------------------
# Helper: prompt with visible default
# ---------------------------------------------------------------------------
prompt() {
  local var="$1" label="$2" default="$3"
  read -rp "  ${label} [${default}]: " _input
  printf -v "$var" '%s' "${_input:-$default}"
}

# ---------------------------------------------------------------------------
# Helper: install local .rpm files offline, skipping packages already installed.
# One dnf transaction so dependencies between the files resolve correctly;
# --disablerepo='*' stops dnf from trying to reach repos on the air-gapped host.
# ---------------------------------------------------------------------------
install_local_rpms() {
  local TO_INSTALL=() UPGRADES=() rpmfile name
  for rpmfile in "$@"; do
    [[ -e "$rpmfile" ]] || continue
    name="$(rpm -qp --qf '%{NAME}' "$rpmfile" 2>/dev/null || true)"
    if [[ -n "$name" ]] && rpm -q --quiet "$name"; then
      echo "  $name already installed — skipping."
      UPGRADES+=("$rpmfile")
    else
      TO_INSTALL+=("$rpmfile")
    fi
  done
  # An installed package is upgraded from the bundle only when a package being
  # installed requires a newer version of it (e.g. container-selinux requires a
  # newer selinux-policy than an unpatched host has).
  local unmet provides changed=1 i
  while [[ ${#TO_INSTALL[@]} -gt 0 && ${#UPGRADES[@]} -gt 0 && $changed -eq 1 ]]; do
    changed=0
    unmet="$( { sudo rpm -U --test "${TO_INSTALL[@]}" 2>&1 || true; } | awk '/ is needed by / {print $1}' | sort -u)"
    [[ -n "$unmet" ]] || break
    for i in "${!UPGRADES[@]}"; do
      provides="$(rpm -qp --provides "${UPGRADES[$i]}" 2>/dev/null | awk '{print $1}')"
      if grep -qxF -f <(printf '%s\n' "$unmet") <<< "$provides"; then
        echo "  $(rpm -qp --qf '%{NAME}' "${UPGRADES[$i]}"): upgrading to the bundled version (required by the packages being installed)."
        TO_INSTALL+=("${UPGRADES[$i]}")
        unset 'UPGRADES[i]'
        changed=1
      fi
    done
  done
  if [[ ${#TO_INSTALL[@]} -gt 0 ]]; then
    echo "  Installing: ${TO_INSTALL[*]##*/}"
    sudo dnf install -y --disablerepo='*' "${TO_INSTALL[@]}"
  else
    echo "  All packages already installed."
  fi
}

# ---------------------------------------------------------------------------
# Interactive configuration
# ---------------------------------------------------------------------------
echo ""
echo "=============================================="
echo " 03_offline_install_infra_rhel9.sh — Configuration"
echo " Press Enter to accept the value in [brackets]"
echo "=============================================="
# Defaults come from this machine: kubeadm registers the node under its real
# hostname, which must resolve via /etc/hosts on an air-gapped host.
THIS_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
prompt BASE_DIR          "Base directory for all assets"        "/lumenvox"
prompt ONLINE_SERVER_IP  "Online server IP (hosts the registry)" "${THIS_IP:-192.168.1.10}"
prompt OFFLINE_SERVER_IP "Offline server IP (this machine)"      "${THIS_IP:-192.168.1.11}"
prompt OFFLINE_HOSTNAME  "Offline server hostname"               "$(hostname)"
echo ""
echo "  Base dir  : ${BASE_DIR}"
echo "  Registry  : http://${REGISTRY} -> ${ONLINE_SERVER_IP}"
echo "  This host : ${OFFLINE_HOSTNAME} (${OFFLINE_SERVER_IP})"
echo "=============================================="
echo ""

step() { echo; echo "==== $* ===="; }

# ==============================================================================
step "0/10  Verify /etc/hosts"
# ==============================================================================
add_hosts_entry() {
  local IP="$1" HOST="$2" CURRENT TMP
  CURRENT="$(awk -v h="$HOST" '!/^[[:space:]]*#/ {for (i=2;i<=NF;i++) if ($i==h) {print $1; exit}}' /etc/hosts)"
  if [[ "$CURRENT" == "$IP" ]]; then
    echo "  /etc/hosts entry for $HOST already present ($IP)."
    return
  fi
  if [[ -n "$CURRENT" ]]; then
    # Wrong IP (e.g. a default accepted on an earlier run): drop HOST from its
    # current line(s), keeping any other names there, then add the right entry.
    TMP="$(mktemp)"
    awk -v h="$HOST" '
      /^[[:space:]]*(#|$)/ { print; next }
      { keep=$1; n=0; hit=0
        for (i=2;i<=NF;i++) { if ($i==h) hit=1; else { keep=keep" "$i; n++ } }
        if (!hit) print; else if (n>0) print keep }' /etc/hosts > "$TMP"
    sudo tee /etc/hosts < "$TMP" > /dev/null
    rm -f "$TMP"
    echo "  Replaced $HOST -> $CURRENT with $IP"
  fi
  echo "$IP $HOST" | sudo tee -a /etc/hosts > /dev/null
  echo "  Added $HOST -> $IP"
}
add_hosts_entry "$OFFLINE_SERVER_IP" "$OFFLINE_HOSTNAME"
# kubeadm uses the machine's real hostname, whatever was typed above
[[ "$(hostname)" == "$OFFLINE_HOSTNAME" ]] || add_hosts_entry "$OFFLINE_SERVER_IP" "$(hostname)"
add_hosts_entry "$ONLINE_SERVER_IP"  "$REGISTRY_HOST"

if command -v getenforce &>/dev/null && [[ "$(getenforce)" == "Enforcing" ]]; then
  echo "  WARNING: SELinux is Enforcing — hostPath volumes will be denied."
  echo "           Run 00_system_prereqs_rhel9.sh first (sets SELinux to permissive)."
fi


# ==============================================================================
step "1/10  Install Docker + containerd from .rpm packages"
# ==============================================================================
cd "$BASE_DIR/docker-offline"

# Verify the staged Docker .rpms were built for EL9
if ls docker-ce-*.el9.*.rpm >/dev/null 2>&1; then
  echo "  Staged Docker packages match this host (el9) — OK."
else
  echo "  WARNING: No docker-ce .el9 .rpm found in $BASE_DIR/docker-offline."
  echo "           The staged packages may have been downloaded for a different OS."
  echo "           Continuing, but dnf may fail if the packages are incompatible."
fi

# Staged prerequisites (container-selinux, iptables, conntrack, ...) are installed
# in the same transaction as Docker so dnf can satisfy Docker's dependencies.
RPM_DEPS_DIR="$BASE_DIR/rpm-deps-offline"
if [[ ! -d "$RPM_DEPS_DIR" ]]; then
  echo "  WARNING: $RPM_DEPS_DIR not found — offline prerequisites not staged."
  echo "           If dnf reports missing dependencies, re-run"
  echo "           01_online_download_rhel9.sh on the online server and re-sync."
fi
install_local_rpms "$RPM_DEPS_DIR"/*.rpm ./*.rpm

sudo systemctl enable --now docker
sudo systemctl enable --now containerd
sudo usermod -aG docker "$USER"
echo "  Docker and containerd installed."


# ==============================================================================
step "2/10  Configure containerd for private registry"
# ==============================================================================
containerd config default | sudo tee /etc/containerd/config.toml > /dev/null

# Use systemd cgroup driver
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml

# The edits below match both config formats: containerd 1.7 (the bundled
# containerd.io) writes double quotes and `sandbox_image`; containerd 2.x (present
# if Docker was installed from Docker's repo) writes single quotes and `sandbox`.

# Update pause image to match the version we staged (the tarball name carries the
# tag, e.g. pause_3.10.1.tar — kubeadm 1.35 wants a different one than 1.33 did)
PAUSE_TAR="$(ls "$BASE_DIR"/k8s-images/pause_*.tar 2>/dev/null | head -1)"
if [[ -z "$PAUSE_TAR" ]]; then
  echo "  ERROR: no pause_*.tar in $BASE_DIR/k8s-images — the base directory is incomplete."
  exit 1
fi
PAUSE_VER="$(basename "$PAUSE_TAR" .tar)"; PAUSE_VER="${PAUSE_VER#pause_}"
sudo sed -i -E "s#^(\s*)(sandbox_image|sandbox) = [\"'][^\"']*pause:[^\"']*[\"']#\1\2 = \"registry.k8s.io/pause:${PAUSE_VER}\"#" \
  /etc/containerd/config.toml

# Point config_path at certs.d directory (otherwise containerd ignores hosts.toml
# and pulls over HTTPS: "server gave HTTP response to HTTPS client")
sudo sed -i -E "s#^(\s*)config_path = (\"\"|'')#\1config_path = \"/etc/containerd/certs.d\"#" \
  /etc/containerd/config.toml
if ! sudo grep -qE '^\s*config_path = "/etc/containerd/certs.d"' /etc/containerd/config.toml; then
  echo "  ERROR: could not set config_path in /etc/containerd/config.toml — image pulls"
  echo "         from ${REGISTRY} would fail. Set it under the CRI registry section manually."
  exit 1
fi

# Create per-registry host config for the private registry
sudo mkdir -p "/etc/containerd/certs.d/${REGISTRY}"
sudo tee "/etc/containerd/certs.d/${REGISTRY}/hosts.toml" <<EOF
server = "http://${REGISTRY}"
[host."http://${REGISTRY}"]
  capabilities = ["pull", "resolve"]
  skip_verify   = true
EOF

sudo systemctl restart containerd
echo "  containerd configured."


# ==============================================================================
step "3/10  Configure Docker insecure-registries"
# ==============================================================================
sudo mkdir -p /etc/docker
sudo tee /etc/docker/daemon.json <<EOF
{
  "insecure-registries": ["${REGISTRY}"]
}
EOF
sudo systemctl restart docker
echo "  Docker daemon configured for insecure registry."

# Verify registry is reachable from offline server (curl, or /dev/tcp if curl is missing)
echo "  Testing connectivity to private registry..."
if command -v curl &>/dev/null; then
  curl -sf "http://${REGISTRY}/v2/_catalog" > /dev/null \
    && echo "  Registry reachable — OK" \
    || echo "  WARNING: Cannot reach ${REGISTRY}. Ensure the online server registry is running."
else
  if timeout 5 bash -c "echo > /dev/tcp/${REGISTRY_HOST}/${REGISTRY_PORT}" 2>/dev/null; then
    echo "  Registry reachable — OK"
  else
    echo "  WARNING: Cannot reach ${REGISTRY}. Ensure the online server registry is running."
  fi
fi


# ==============================================================================
step "4/10  Install crictl"
# ==============================================================================
cd "$BASE_DIR/crictl-offline"
install_local_rpms ./*.rpm
sudo crictl config --set runtime-endpoint=unix:///run/containerd/containerd.sock
echo "  crictl installed."


# ==============================================================================
step "5/10  Install Kubernetes packages"
# ==============================================================================
cd "$BASE_DIR/k8s-offline"
install_local_rpms ./*.rpm
sudo systemctl enable --now kubelet
echo "  Kubernetes packages installed."


# ==============================================================================
step "5b/10  Air-gap network fixes (hosts without a default route)"
# ==============================================================================
# On servers with NO default route, three things break that never surface on
# normal hosts:
#   1. kubelet auto-detects the wrong node IP (often an IPv6/SLAAC address)
#   2. Host traffic to the service VIP range (10.96.0.0/12) fails with
#      "network is unreachable" before kube-proxy's DNAT can rewrite it
#   3. The kernel refuses to proxy-ARP calico's pod gateway (169.254.1.1),
#      because proxy ARP requires a route to the target address — pods lose
#      ALL connectivity and calico/coredns crash-loop

# 1) Pin kubelet's node IP (correct on any host, essential on air-gapped ones).
#    The RHEL kubelet RPM reads KUBELET_EXTRA_ARGS from /etc/sysconfig/kubelet.
if grep -qs '^KUBELET_EXTRA_ARGS=' /etc/sysconfig/kubelet 2>/dev/null; then
  sudo sed -i "s|^KUBELET_EXTRA_ARGS=.*|KUBELET_EXTRA_ARGS=\"--node-ip=${OFFLINE_SERVER_IP}\"|" /etc/sysconfig/kubelet
else
  echo "KUBELET_EXTRA_ARGS=\"--node-ip=${OFFLINE_SERVER_IP}\"" | sudo tee /etc/sysconfig/kubelet > /dev/null
fi
sudo systemctl restart kubelet 2>/dev/null || true
echo "  kubelet node IP pinned to ${OFFLINE_SERVER_IP}."

# 2+3) Extra routes — only needed when there is no default route
if ip route show default | grep -q .; then
  echo "  Default route present — no extra routes needed."
else
  IFACE=$(ip -o -4 addr show | awk -v ip="${OFFLINE_SERVER_IP}/" 'index($0, ip) {print $2; exit}')
  if [[ -z "$IFACE" ]]; then
    echo "  WARNING: no interface found holding ${OFFLINE_SERVER_IP} — add these manually:"
    echo "    ip route replace 10.96.0.0/12 dev <iface>"
    echo "    ip route replace 169.254.1.1 dev <iface>"
  else
    sudo ip route replace 10.96.0.0/12 dev "$IFACE"    # service VIPs routable -> DNAT can apply
    sudo ip route replace 169.254.1.1 dev "$IFACE"     # kernel will proxy-ARP calico's gateway
    # Persist across reboots (independent of NetworkManager connection profiles)
    sudo tee /etc/systemd/system/lumenvox-airgap-routes.service > /dev/null <<EOF
[Unit]
Description=LumenVox air-gap routes (K8s service CIDR + calico gateway)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'ip route replace 10.96.0.0/12 dev ${IFACE}; ip route replace 169.254.1.1 dev ${IFACE}'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    sudo systemctl daemon-reload
    sudo systemctl enable lumenvox-airgap-routes.service > /dev/null 2>&1
    echo "  No default route — added routes for 10.96.0.0/12 and 169.254.1.1 via ${IFACE} (persisted)."
  fi
fi


# ==============================================================================
step "6/10  Load Kubernetes control-plane images"
# ==============================================================================
cd "$BASE_DIR/k8s-images"
for TAR in *.tar; do
  echo "  Loading $TAR..."
  sudo ctr -n k8s.io images import "$TAR"
done
echo "  All K8s images loaded."


# ==============================================================================
step "7/10  Initialize Kubernetes control plane"
# ==============================================================================
setup_kubeconfig() {
  mkdir -p "$HOME/.kube"
  sudo cp /etc/kubernetes/admin.conf "$HOME/.kube/config"
  sudo chown "$(id -u):$(id -g)" "$HOME/.kube/config"
}

if kubectl get node &>/dev/null; then
  echo "  Kubernetes control plane already initialized — skipping kubeadm init."
elif sudo test -f /etc/kubernetes/admin.conf; then
  # A previous run created the cluster but stopped before kubectl was configured.
  setup_kubeconfig
  if kubectl get node --request-timeout=20s &>/dev/null; then
    echo "  Found a cluster from a previous run — reusing it (kubectl configured for $USER)."
  else
    echo "  ERROR: a previous kubeadm init left a partial cluster that is not responding."
    echo "         Nothing has been installed on it yet, so it is safe to reset and re-run:"
    echo "           sudo kubeadm reset -f"
    echo "           sudo rm -rf /etc/cni/net.d \$HOME/.kube"
    echo "           $0"
    echo "         (This does not affect Docker containers such as a local registry.)"
    exit 1
  fi
else
  echo "  Running kubeadm init (this may take up to 5 minutes)..."
  sudo kubeadm init \
    --apiserver-advertise-address="$OFFLINE_SERVER_IP" \
    --kubernetes-version="$K8S_PATCH_VERSION" \
    --ignore-preflight-errors=SystemVerification

  setup_kubeconfig
  echo "  kubectl configured for $USER."
fi

# Verify
kubectl get node
NODE_NAME=$(kubectl get node -o jsonpath='{.items[0].metadata.name}')
echo "  Node: $NODE_NAME"

# Untaint control-plane node so workloads can be scheduled on it
if kubectl get node "$NODE_NAME" -o jsonpath='{.spec.taints}' | grep -q "control-plane"; then
  kubectl taint node "$NODE_NAME" node-role.kubernetes.io/control-plane-
  echo "  Control-plane taint removed."
else
  echo "  Node already untainted — skipping."
fi


# ==============================================================================
step "8/10  Install Calico CNI"
# ==============================================================================
cd "$BASE_DIR/calico-offline"
for TAR in *.tar; do
  echo "  Loading $TAR..."
  sudo ctr -n k8s.io images import "$TAR"
done
kubectl apply -f calico.yaml
echo "  Calico manifest applied. Waiting up to 90s for node to become Ready..."

# Wait for node Ready
for i in $(seq 1 18); do
  STATUS=$(kubectl get node "$NODE_NAME" -o jsonpath='{.status.conditions[-1].type}' 2>/dev/null || true)
  READY=$(kubectl get node "$NODE_NAME" -o jsonpath='{.status.conditions[-1].status}' 2>/dev/null || true)
  if [[ "$STATUS" == "Ready" && "$READY" == "True" ]]; then
    echo "  Node is Ready."
    break
  fi
  echo "  Node not ready yet (${i}/18) — waiting 5s..."
  sleep 5
done
kubectl get node


# ==============================================================================
step "9/10  Install Istio (service mesh + Gateway API)"
# ==============================================================================
# Helm is not installed yet at this point; Istio is installed with istioctl.
ISTIO_DIR="$BASE_DIR/istio-offline"
ISTIO_TARBALL="$ISTIO_DIR/istio-${ISTIO_VERSION}-linux-amd64.tar.gz"
GATEWAY_API_YAML="$ISTIO_DIR/gateway-api-${GATEWAY_API_VERSION}-standard-install.yaml"
for F in "$ISTIO_TARBALL" "$GATEWAY_API_YAML"; do
  [[ -f "$F" ]] || { echo "  ERROR: $F not found — the base directory is incomplete."; exit 1; }
done

# istioctl
if command -v istioctl &>/dev/null && istioctl version --remote=false 2>/dev/null | grep -q "$ISTIO_VERSION"; then
  echo "  istioctl ${ISTIO_VERSION} already installed — skipping."
else
  ISTIO_TMP="$(mktemp -d)"
  tar -xzf "$ISTIO_TARBALL" -C "$ISTIO_TMP" --strip-components=2 "istio-${ISTIO_VERSION}/bin/istioctl"
  sudo install -m 0755 "$ISTIO_TMP/istioctl" /usr/local/bin/istioctl
  rm -rf "$ISTIO_TMP"
  echo "  istioctl installed: $(istioctl version --remote=false 2>/dev/null | head -1)"
fi

# Gateway API CRDs — the Istio gateway the platform chart renders is a Gateway API resource
kubectl apply -f "$GATEWAY_API_YAML"

# Idempotent: skip the install if a previous (possibly interrupted) run finished it.
if kubectl get deployment istiod -n istio-system &>/dev/null; then
  echo "  Istio already installed — skipping install (run 'istioctl uninstall --purge' to force a reinstall)."
else
  # Istio's images come from the private registry (hub), so the registry must already
  # hold them — 02b pushes them as pilot:<ver> and proxyv2:<ver>.
  for IMG in pilot proxyv2; do
    if curl -sf "http://${REGISTRY}/v2/${IMG}/tags/list" | grep -q "\"${ISTIO_VERSION}\""; then
      echo "  Registry has ${IMG}:${ISTIO_VERSION} — OK"
    else
      echo "  ERROR: ${REGISTRY} does not have ${IMG}:${ISTIO_VERSION}."
      echo "         Run 02b_push_existing_registry.sh on the registry server first."
      exit 1
    fi
  done

  istioctl x precheck
  # default profile = istiod + the istio-ingressgateway deployment. The LumenVox chart
  # adds its own Gateway (auto-provisioned in istio-ingress) when it is installed by 04.
  istioctl install --set profile=default \
    --set hub="${REGISTRY}" --set tag="${ISTIO_VERSION}" -y
fi

echo "  Waiting for istiod to be ready (up to 5 min)..."
kubectl rollout status deployment/istiod -n istio-system --timeout=300s
istioctl analyze || echo "  WARNING: istioctl analyze reported issues (review above) — continuing."
kubectl get po -n istio-system
echo "  Istio installed."


# ==============================================================================
step "10/10  Install Helm"
# ==============================================================================
cd "$BASE_DIR/helm-offline"
HELM_TARBALL="helm-${HELM_VERSION}-linux-amd64.tar.gz"
if [[ ! -f "$HELM_TARBALL" ]]; then
  echo "  ERROR: $HELM_TARBALL not found in $BASE_DIR/helm-offline"
  exit 1
fi
tar -zxvf "$HELM_TARBALL"
sudo mv linux-amd64/helm /usr/local/bin/helm
helm version
echo "  Helm installed."


echo ""
echo "=========================================="
echo " Infrastructure installation complete."
echo ""
echo " NEXT STEPS:"
echo "  1. Check $BASE_DIR/values.yaml (clusterGuid, hostnameSuffix, service IPs)"
echo "  2. Run 04_offline_install_platform_rhel9.sh"
echo "=========================================="
