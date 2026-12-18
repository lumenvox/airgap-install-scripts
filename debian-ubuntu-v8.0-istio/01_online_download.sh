#!/bin/bash
# =============================================================================
# 01_online_download.sh  —  Run on the ONLINE server  (Debian 12 / Ubuntu 24.04, v8.0 + Istio)
#
# Downloads and stages ALL assets needed for the air-gapped install:
#   • Docker .deb packages
#   • Kubernetes .deb packages + control-plane images
#   • Calico manifests + images
#   • crictl
#   • Istio (istioctl, control-plane + gateway images, Gateway API CRDs)
#   • Helm binary + LumenVox Helm charts
#   • LumenVox platform + external-service Docker images
#   • LumenVox model files
#   • External service repos (mrcp-api, mrcp-client, external-services)
#
# LumenVox/Capacity Private Cloud 8.0 with the Istio service mesh and Istio
# (Gateway API) ingress gateway. Replaces the 7.1 Linkerd + ingress-nginx set.
#
# Edit the variables in the CONFIG section before running.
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
echo "Detected OS: ${DISTRO} (${OS_CODENAME})"

# =============================================================================
# CONFIG — edit these to match your environment
# =============================================================================
BASE_DIR="${BASE_DIR:-/lumenvox}"   # override without editing: BASE_DIR=/path ./01_online_download.sh
K8S_VERSION="v1.35"          # minor version used in repo URL
K8S_PATCH_VERSION="v1.35.10" # full patch version; pins the .debs and the image set
K8S_DEB_REVISION="1.1"       # pkgs.k8s.io package revision (kubeadm_1.35.10-1.1)
LV_VERSION="8.0"
DOCKER_ARCH="amd64"

# Docker package versions (check https://download.docker.com/linux/${DISTRO}/dists for current versions)
CONTAINERD_VER="1.7.25-1"
if [[ "$DISTRO" == "debian" ]]; then
  DOCKER_CE_VER="27.5.1-1~debian.12~bookworm"
  DOCKER_BUILDX_VER="0.20.0-1~debian.12~bookworm"
  DOCKER_COMPOSE_PLUGIN_VER="2.32.4-1~debian.12~bookworm"
else
  DOCKER_CE_VER="27.5.1-1~ubuntu.24.04~noble"
  DOCKER_BUILDX_VER="0.20.0-1~ubuntu.24.04~noble"
  DOCKER_COMPOSE_PLUGIN_VER="2.32.4-1~ubuntu.24.04~noble"
fi

CALICO_VERSION="v3.30.7"
CRICTL_VERSION="1.35.0-1.1"
HELM_VERSION="v3.19.2"
ISTIO_VERSION="1.32.1"
GATEWAY_API_VERSION="v1.7.0"      # Gateway API CRDs (Istio gateway needs them)
REGISTRY_IMAGE="registry:2.8.3"   # for registry servers without one (02a); must match 02a
LV_CHART_VERSION="8.0.0"          # LumenVox Helm chart; must match LV_VERSION
# =============================================================================

sudo mkdir -p "$BASE_DIR"
sudo chown "$USER":"$USER" "$BASE_DIR"

# ---- Helper -------------------------------------------------------------------
step() { echo; echo "==== $* ===="; }
# -------------------------------------------------------------------------------


# ==============================================================================
step "1/10  Docker — install on online server (needed to pull images)"
# ==============================================================================
# Base prerequisites for the online server (apt is available here).
sudo apt-get update -q
sudo apt-get install -y ca-certificates curl gnupg apt-transport-https lsb-release openssl git rsync
sudo install -m 0755 -d /etc/apt/keyrings

if ! command -v docker &>/dev/null; then
  curl -fsSL "https://download.docker.com/linux/${DISTRO}/gpg" \
    | sudo gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
  sudo chmod a+r /etc/apt/keyrings/docker.gpg

  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/${DISTRO} ${OS_CODENAME} stable" \
    | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

  sudo apt-get update -q
  sudo apt-get install -y docker-ce docker-ce-cli containerd.io \
                          docker-buildx-plugin docker-compose-plugin
  sudo systemctl enable --now docker
  sudo usermod -aG docker "$USER"
  echo "Docker installed. NOTE: you may need to log out and back in for group membership."
else
  echo "Docker already installed — skipping."
fi

if command -v docker &>/dev/null && ! groups | grep -q '\bdocker\b'; then
  if [[ -z "${LV_DOCKER_REEXEC:-}" ]]; then
    echo "Docker group not active in current session — re-executing with 'sg docker'..."
    exec env LV_DOCKER_REEXEC=1 sg docker "$0" "$@"
  fi
fi

# Hard requirement: the Docker daemon must actually be usable in this session.
if ! docker info &>/dev/null; then
  echo ""
  echo "ERROR: Docker is installed but not usable in this session"
  echo "       (permission denied on /var/run/docker.sock)."
  echo "       Log out and back in (or run 'newgrp docker'), then re-run this script."
  echo "       Already-downloaded assets will be skipped on the re-run."
  exit 1
fi


# ==============================================================================
step "2/10  Docker .deb packages — download for offline install"
# ==============================================================================
DOCKER_OFFLINE="$BASE_DIR/docker-offline"
mkdir -p "$DOCKER_OFFLINE"
BASE_URL="https://download.docker.com/linux/${DISTRO}/dists/${OS_CODENAME}/pool/stable/${DOCKER_ARCH}/"

declare -A DOCKER_DEBS=(
  ["containerd.io_${CONTAINERD_VER}_${DOCKER_ARCH}.deb"]="${BASE_URL}containerd.io_${CONTAINERD_VER}_${DOCKER_ARCH}.deb"
  ["docker-ce_${DOCKER_CE_VER}_${DOCKER_ARCH}.deb"]="${BASE_URL}docker-ce_${DOCKER_CE_VER}_${DOCKER_ARCH}.deb"
  ["docker-ce-cli_${DOCKER_CE_VER}_${DOCKER_ARCH}.deb"]="${BASE_URL}docker-ce-cli_${DOCKER_CE_VER}_${DOCKER_ARCH}.deb"
  ["docker-buildx-plugin_${DOCKER_BUILDX_VER}_${DOCKER_ARCH}.deb"]="${BASE_URL}docker-buildx-plugin_${DOCKER_BUILDX_VER}_${DOCKER_ARCH}.deb"
  ["docker-compose-plugin_${DOCKER_COMPOSE_PLUGIN_VER}_${DOCKER_ARCH}.deb"]="${BASE_URL}docker-compose-plugin_${DOCKER_COMPOSE_PLUGIN_VER}_${DOCKER_ARCH}.deb"
)

cd "$DOCKER_OFFLINE"
for FILE in "${!DOCKER_DEBS[@]}"; do
  if [[ ! -f "$FILE" ]]; then
    echo "  Downloading $FILE..."
    curl -fLO "${DOCKER_DEBS[$FILE]}"
  else
    echo "  $FILE already present — skipping."
  fi
done

# Debian-only: stage prerequisite .debs the air-gapped offline server can't apt-get.
if [[ "$DISTRO" == "debian" ]]; then
  DEB_DEPS_DIR="$BASE_DIR/deb-deps-offline"
  mkdir -p "$DEB_DEPS_DIR"
  cd "$DEB_DEPS_DIR"
  echo "  Staging Debian prerequisite packages for the offline server..."
  apt-get download openssl libssl3 iptables libip6tc2 libnetfilter-conntrack3 libnfnetlink0
fi


# ==============================================================================
step "3/10  Kubernetes packages — add repo and download .debs"
# ==============================================================================
K8S_OFFLINE="$BASE_DIR/k8s-offline"
mkdir -p "$K8S_OFFLINE"

# (Re)write the K8s apt repo: a file left by an earlier run may point at an older minor
if ! grep -qs "stable:/${K8S_VERSION}/" /etc/apt/sources.list.d/kubernetes.list; then
  curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" \
    | sudo gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] \
https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /" \
    | sudo tee /etc/apt/sources.list.d/kubernetes.list
  sudo apt-get update -q
fi

# Pin kubelet/kubeadm/kubectl to K8S_PATCH_VERSION: an unpinned download gets the
# newest patch release, whose kubeadm expects different etcd/coredns image tags than the
# ones staged in step 4 — kubeadm init would then try to pull them, and fail offline.
K8S_DEB_VER="${K8S_PATCH_VERSION#v}-${K8S_DEB_REVISION}"
rm -f "$K8S_OFFLINE"/kubelet_*.deb "$K8S_OFFLINE"/kubeadm_*.deb "$K8S_OFFLINE"/kubectl_*.deb

cd "$K8S_OFFLINE"
echo "  Downloading K8s ${K8S_DEB_VER} packages (without installing)..."
# ethtool/socat/conntrack/ebtables are kubelet requirements — named explicitly
# so they are staged even when already installed on this machine.
apt-get download "kubelet=${K8S_DEB_VER}" "kubeadm=${K8S_DEB_VER}" "kubectl=${K8S_DEB_VER}" \
  kubernetes-cni conntrack socat ebtables ethtool


# ==============================================================================
step "4/10  Kubernetes control-plane images"
# ==============================================================================
K8S_IMAGES_DIR="$BASE_DIR/k8s-images"
mkdir -p "$K8S_IMAGES_DIR"
cd "$K8S_IMAGES_DIR"

# Ask the staged kubeadm which images it will want, instead of hard-coding tags:
# the etcd/coredns/pause versions change between Kubernetes minors, and a missing
# one makes `kubeadm init` try to pull it — which fails on an air-gapped host.
KUBEADM_TMP="$(mktemp -d)"
dpkg-deb -x "$K8S_OFFLINE"/kubeadm_"${K8S_DEB_VER}"_*.deb "$KUBEADM_TMP"
mapfile -t K8S_IMAGES < <("$KUBEADM_TMP/usr/bin/kubeadm" config images list --kubernetes-version "$K8S_PATCH_VERSION")
rm -rf "$KUBEADM_TMP"
[[ ${#K8S_IMAGES[@]} -gt 0 ]] || { echo "ERROR: could not list the images kubeadm needs."; exit 1; }
echo "  kubeadm ${K8S_PATCH_VERSION} needs: ${K8S_IMAGES[*]##*/}"

# Drop tarballs from an earlier Kubernetes version so 03 loads only what is needed
declare -A K8S_WANTED=()
for IMG in "${K8S_IMAGES[@]}"; do K8S_WANTED["$(basename "$IMG" | tr ':' '_').tar"]=1; done
for F in *.tar; do
  [[ -e "$F" && -z "${K8S_WANTED[$F]:-}" ]] && { rm -f "$F"; echo "  Removed stale $F"; }
done

for IMG in "${K8S_IMAGES[@]}"; do
  FNAME=$(basename "$IMG" | tr ':' '_').tar
  if [[ ! -f "$FNAME" ]]; then
    echo "  Pulling $IMG..."
    docker pull "$IMG"
    echo "  Saving to $FNAME..."
    docker save "$IMG" > "$FNAME"
  else
    echo "  $FNAME already present — skipping."
  fi
done


# ==============================================================================
step "5/10  Calico CNI"
# ==============================================================================
CALICO_DIR="$BASE_DIR/calico-offline"
mkdir -p "$CALICO_DIR"
cd "$CALICO_DIR"

if [[ ! -f calico.yaml ]]; then
  curl -fLO "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml"
fi

# Read the image list from the manifest itself so it always matches calico.yaml
mapfile -t CALICO_IMAGES < <(grep -E '^[[:space:]]+image:' calico.yaml | awk '{print $2}' | sort -u)
[[ ${#CALICO_IMAGES[@]} -gt 0 ]] || { echo "ERROR: no images found in calico.yaml."; exit 1; }
for IMG in "${CALICO_IMAGES[@]}"; do
  FNAME="$(basename "$IMG" | tr ':' '_').tar"
  if [[ ! -f "$FNAME" ]]; then
    echo "  Pulling ${IMG}..."
    docker pull --platform linux/amd64 "$IMG"
    docker save "$IMG" > "$FNAME"
  else
    echo "  $FNAME already present — skipping."
  fi
done


# ==============================================================================
step "6/10  crictl"
# ==============================================================================
CRICTL_DIR="$BASE_DIR/crictl-offline"
mkdir -p "$CRICTL_DIR"
cd "$CRICTL_DIR"

CRICTL_DEB="cri-tools_${CRICTL_VERSION}_${DOCKER_ARCH}.deb"
for F in cri-tools_*.deb; do   # drop a cri-tools .deb from an earlier Kubernetes minor
  if [[ -e "$F" && "$F" != "$CRICTL_DEB" ]]; then rm -f "$F"; fi
done
if [[ ! -f "$CRICTL_DEB" ]]; then
  curl -fLO "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/${DOCKER_ARCH}/${CRICTL_DEB}"
else
  echo "  $CRICTL_DEB already present — skipping."
fi


# ==============================================================================
step "7/10  Istio — istioctl, images, Gateway API CRDs"
# ==============================================================================
ISTIO_DIR="$BASE_DIR/istio-offline"
mkdir -p "$ISTIO_DIR"
cd "$ISTIO_DIR"

ISTIO_TARBALL="istio-${ISTIO_VERSION}-linux-amd64.tar.gz"
if [[ ! -f "$ISTIO_TARBALL" ]]; then
  curl -fLO "https://github.com/istio/istio/releases/download/${ISTIO_VERSION}/${ISTIO_TARBALL}"
else
  echo "  $ISTIO_TARBALL already present — skipping."
fi

GATEWAY_API_YAML="gateway-api-${GATEWAY_API_VERSION}-standard-install.yaml"
if [[ ! -f "$GATEWAY_API_YAML" ]]; then
  curl -fLo "$GATEWAY_API_YAML" \
    "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
else
  echo "  $GATEWAY_API_YAML already present — skipping."
fi

# istiod, and the proxy used by the ingress gateway and the sidecars. 02b pushes
# these to the registry as pilot:<ver> / proxyv2:<ver>; 03 installs Istio with
# hub=my-docker-registry.com:5000 so the cluster pulls them from there.
ISTIO_IMAGES=(
  "docker.io/istio/pilot:${ISTIO_VERSION}"
  "docker.io/istio/proxyv2:${ISTIO_VERSION}"
)
for IMG in "${ISTIO_IMAGES[@]}"; do
  FNAME="$(basename "$IMG" | tr ':' '_').tar"
  if [[ ! -f "$FNAME" ]]; then
    echo "  Pulling $IMG..."
    docker pull --platform linux/amd64 "$IMG"
    docker save "$IMG" > "$FNAME"
  else
    echo "  $FNAME already present — skipping."
  fi
done

# Remove leftovers of the 7.1 (Linkerd + ingress-nginx) stack if this base
# directory was used for it before — they would only bloat the bundle.
rm -rf "$BASE_DIR/linkerd-offline" "$BASE_DIR/ingress-nginx-offline"


# ==============================================================================
step "8/10  Helm binary + LumenVox Helm charts"
# ==============================================================================
HELM_DIR="$BASE_DIR/helm-offline"
mkdir -p "$HELM_DIR"
cd "$HELM_DIR"

HELM_TARBALL="helm-${HELM_VERSION}-linux-amd64.tar.gz"
if [[ ! -f "$HELM_TARBALL" ]]; then
  curl -fLO "https://get.helm.sh/${HELM_TARBALL}"
  tar -zxvf "$HELM_TARBALL"
  sudo mv linux-amd64/helm /usr/local/bin/helm
else
  echo "  Helm tarball already present."
  if ! command -v helm &>/dev/null; then
    tar -zxvf "$HELM_TARBALL"
    sudo mv linux-amd64/helm /usr/local/bin/helm
  fi
fi

helm repo add lumenvox https://lumenvox.github.io/helm-charts 2>/dev/null || helm repo update
helm repo update

# Pinned: an unpinned fetch gets the newest chart, which may not match the
# images staged below. A chart left by an earlier unpinned run is replaced.
CHART_FILE="$HELM_DIR/lumenvox/Chart.yaml"
FETCHED_VER="$(awk '/^version:/ {gsub(/["'\'']/, "", $2); print $2; exit}' "$CHART_FILE" 2>/dev/null || true)"
if [[ "$FETCHED_VER" == "$LV_CHART_VERSION" ]]; then
  echo "  LumenVox Helm chart ${LV_CHART_VERSION} already fetched — skipping."
else
  [[ -n "$FETCHED_VER" ]] && echo "  Replacing LumenVox Helm chart ${FETCHED_VER} with ${LV_CHART_VERSION}..."
  rm -rf "$HELM_DIR/lumenvox"
  helm fetch lumenvox/lumenvox --version "$LV_CHART_VERSION" --untar --untardir "$HELM_DIR"
fi

# Generic values.yaml for the bundle (placeholders only — it is shipped to a public
# bucket, so no customer data). Edited with the customer's real values afterwards.
# An older file for another release (e.g. the 7.1 one) is moved aside, not reused.
if [[ -f "$BASE_DIR/values.yaml" ]] && ! grep -q "tag: \":${LV_VERSION}\"" "$BASE_DIR/values.yaml"; then
  echo "  Existing $BASE_DIR/values.yaml is not for ${LV_VERSION} — moving it to values.yaml.old"
  mv "$BASE_DIR/values.yaml" "$BASE_DIR/values.yaml.old"
fi
if [[ ! -f "$BASE_DIR/values.yaml" ]]; then
  cat > "$BASE_DIR/values.yaml" << EOF
# Capacity Private Cloud ${LV_VERSION} — kubeadm, Istio service mesh + Istio Gateway (air-gapped)

global:
  licensing:
    # Note: licensing (and therefore system) will not work without a valid clusterGuid value
    clusterGuid: "<lumenvox-to-provide-cluster-guid>"
  defaultNamespace: "lumenvox"
  hostnameSuffix: ".testmachine.com"        # note the leading dot
  serviceMesh:
    type: istio
  lumenvox:
    ingress:
      className: istio
    gateway:
      namespace: istio-ingress
    loggingVerbosity: "warn"
    redisTtl: 4h
  image:
    # my-docker-registry.com is an alias the offline server maps to the registry
    # server's IP in /etc/hosts (script 03 does this) — keep it as-is.
    repository: "my-docker-registry.com:5000"
    pullPolicy: IfNotPresent
    tag: ":${LV_VERSION}"
  rabbitmq:
    enableTLS: false
    auth:
      existingPasswordSecret: "rabbitmq-existing-secret"
    connection:
      url: "<ip-address-of-server-running-rabbitmq>"
      port: 5672
      user: "lvuser"
      vhost: "capacity-private-cloud"
  redis:
    enableTLS: false
    connection:
      url: "<ip-address-of-server-running-redis>"
  mongodb:
    connection:
      url: "<ip-address-of-server-running-mongodb>"
  postgresql:
    connection:
      url: "<ip-address-of-server-running-postgres>"
      databaseName: "lumenvox_single_db"
      databaseSchema: "public"
  enabled:
    lumenvoxSpeech: true
    lumenvoxVb: false
    lumenvoxCommon: true
  enableItn: false
  asrLanguages:
    - name: "en"
  ttsLanguages:
    - name: "en_us"
      legacyEnabled: false
      voices:
        - name: "caspian"
        - name: "aurora"
  vbLanguages:
    - name: "en_US"
      version: "2.1.15"
EOF
  echo ""
  echo "  IMPORTANT: Edit $BASE_DIR/values.yaml before running the offline install."
  echo "  Set: clusterGuid, hostnameSuffix, the four external-service IPs, languages, voices."
  echo "  (The image repository is already set for the private registry.)"
fi


# ==============================================================================
step "9/10  LumenVox platform images + model files"
# ==============================================================================

# ---- Platform images ---------------------------------------------------------
cat > "$BASE_DIR/download_lv_images.sh" << 'SCRIPT'
#!/bin/bash
# Auto-generated by 01_online_download.sh
LV_VERSION="${LV_VERSION:-8.0}"
IMAGES=(
  "lumenvox/admin-portal:${LV_VERSION}"
  "lumenvox/archive:${LV_VERSION}"
  "lumenvox/asr:${LV_VERSION}"
  "lumenvox/cloud-init-tools:${LV_VERSION}"
  "lumenvox/configuration:${LV_VERSION}"
  "lumenvox/deployment:${LV_VERSION}"
  "lumenvox/deployment-portal:${LV_VERSION}"
  "lumenvox/file-store:${LV_VERSION}"
  "lumenvox/grammar:${LV_VERSION}"
  "lumenvox/itn:${LV_VERSION}"
  "lumenvox/license:${LV_VERSION}"
  "lumenvox/lumenvox-api:${LV_VERSION}"
  "lumenvox/management-api:${LV_VERSION}"
  "lumenvox/neural-tts:${LV_VERSION}"
  "lumenvox/reporting-api:${LV_VERSION}"
  "lumenvox/resource:${LV_VERSION}"
  "lumenvox/session:${LV_VERSION}"
  "lumenvox/storage:${LV_VERSION}"
  "lumenvox/transcribe-batch:${LV_VERSION}"
  "lumenvox/transcribe-realtime:${LV_VERSION}"
  "lumenvox/tts:${LV_VERSION}"
  "lumenvox/vad:${LV_VERSION}"
  "lumenvox/cloud-logging-sidecar:${LV_VERSION}"
  # MRCP + tools (run with docker compose, outside Kubernetes)
  "lumenvox/mrcp-api:${LV_VERSION}"
  "lumenvox/simple_mrcp_client:latest"
  "lumenvox/diag-tools:jammy-4.2.0"
  "lumenvox/license-reporter-tool:latest"
  # Hard-coded in the 8.0 chart's hook jobs (Istio gateway patch + TLS secret copy,
  # optional default-deployment job). 04 points the chart at the private registry.
  "docker.io/bitnami/kubectl:latest"
  "docker.io/library/busybox:latest"
  "docker.io/curlimages/curl:latest"
  # mongo/postgres/rabbitmq/redis are NOT listed here: their tags come from the
  # external-services docker-compose.yaml and are staged by 01_online_download (step 10).
)
BASE_DIR="${BASE_DIR:-/lumenvox}"
SAVE_DIR="$BASE_DIR/lv_images-offline"
mkdir -p "$SAVE_DIR"
ERRORS=0
for IMAGE in "${IMAGES[@]}"; do
  echo "------------------------------------------------------------"
  echo "Processing: $IMAGE"
  if docker pull --platform linux/amd64 "$IMAGE"; then
    FILE_NAME=$(echo "$IMAGE" | tr '/:' '_')
    echo "Saving to $SAVE_DIR/${FILE_NAME}.tar"
    docker save -o "$SAVE_DIR/${FILE_NAME}.tar" "$IMAGE"
  else
    echo "ERROR: Failed to pull $IMAGE. Skipping..."
    ERRORS=$((ERRORS + 1))
  fi
done
echo "------------------------------------------------------------"
echo "Compressing all images into one bundle..."
tar czvf "$BASE_DIR/lv_images-offline.tar.gz" -C "$BASE_DIR" lv_images-offline
echo "Done! Final bundle: $BASE_DIR/lv_images-offline.tar.gz"
if [[ $ERRORS -eq 0 ]]; then
  echo "All images pulled successfully."
else
  echo "ERROR: $ERRORS image(s) failed to pull — staging is incomplete."
  exit 1
fi
SCRIPT
chmod +x "$BASE_DIR/download_lv_images.sh"

# ---- Model files -------------------------------------------------------------
cat > "$BASE_DIR/download_lv_models.sh" << 'SCRIPT'
#!/bin/bash
# Auto-generated by 01_online_download.sh
#
# Archive names, versions and checksums are read from each manifest instead of
# being hard-coded. LumenVox updates manifests in place (e.g. caspian 8.1.0 ->
# 8.1.2), and the resource pod installs exactly the archive its manifest names.
# Offline it cannot fetch a missing one, so a stale archive means a missing voice.
set -uo pipefail
BASE_DIR="${BASE_DIR:-/lumenvox}"
DOWNLOAD_DIR="$BASE_DIR/lv_models-offline"
ASSETS="https://assets.lumenvox.com/model-files"
mkdir -p "$DOWNLOAD_DIR"

# <category>/<manifest name without .manifest>
# Names follow what the 8.0 chart asks the resource service to install for the
# default values.yaml (see the CLUSTER_LANGUAGES__* helpers in lumenvox-common).
MANIFESTS=(
  # ASR (English)
  asr/asr_encoder_model_en-8.0.0
  asr/asr_decoder_model_en_us-8.0.0
  # ASR (Spanish) — add { name: "es" } to asrLanguages in values.yaml
  asr/asr_encoder_model_es-8.0.0
  asr/asr_decoder_model_es-8.0.0
  asr/dist_package_model_asr-8.0.0
  # DNN
  dnn/backend_dnn_model_p
  dnn/dist_package_model_en
  dnn/backend_dnn_model_7-8.0.0
  # Neural TTS voices (version 8)
  neural_tts/neural_tts_en_us_caspian-8
  neural_tts/neural_tts_en_us_aurora-8
)

# Optional extras: a missing manifest is only a warning. Enable the matching
# languages/voices in values.yaml and uncomment/add lines as needed.
OPTIONAL_MANIFESTS=(
  asr/asr_decoder_model_en_gb-8.0.0
  dnn/dist_package_model_itn-8.0.0          # needed when itnLanguages is set
  asr/asr_lang_model_en_us
  asr/asr_lib_model_en_us
  asr/multilingual_confidence_model
  tts/tts_base_lang_data
  neural_tts/neural_tts_es_us_mateo-8
  neural_tts/neural_tts_es_us_ana-8
  neural_tts/neural_tts_es_us_eva-8
  neural_tts/dist_package_model_neural_tts
)

command -v python3 >/dev/null || { echo "ERROR: python3 is required to read the manifests."; exit 1; }

# Prints "<filename> <version> <sha256>" for each archive a manifest lists
manifest_entries() {
  python3 -c '
import json, sys
m = json.load(open(sys.argv[1]))
for c in m.get("contents", []):
    print(c["filename"], m.get("version", "-") or "-", c.get("sha256", "-") or "-")
' "$1"
}

sha_ok() {  # <sha256|-> <file>
  [[ "$1" == "-" ]] && return 0
  echo "$1  $2" | sha256sum -c --quiet - >/dev/null 2>&1
}

ERRORS=0
WARNINGS=0
declare -A WANTED=()

# problem <required 1|0> <message> — a required file is an error, an optional one a warning
problem() {
  if [[ "$1" == "1" ]]; then
    echo "  ERROR: $2"; ERRORS=$((ERRORS+1))
  else
    echo "  WARNING (optional): $2"; WARNINGS=$((WARNINGS+1))
  fi
}

# stage_manifest <category/name> <required 1|0>
stage_manifest() {
  local M="$1" REQ="$2" CATEGORY NAME MF ENTRIES FNAME VERSION SHA DEST URL GOT
  CATEGORY="${M%%/*}"
  NAME="${M##*/}"
  MF="$DOWNLOAD_DIR/$NAME.manifest"

  # Always refresh: the manifest is the source of truth for which archive to stage
  echo "Manifest $NAME.manifest"
  if ! curl -fsSLo "$MF.tmp" "$ASSETS/$M.manifest"; then
    rm -f "$MF.tmp"; problem "$REQ" "could not download $ASSETS/$M.manifest"; return
  fi
  mv "$MF.tmp" "$MF"
  WANTED["$NAME.manifest"]=1

  if ! ENTRIES="$(manifest_entries "$MF")" || [[ -z "$ENTRIES" ]]; then
    problem "$REQ" "could not read the archive list from $NAME.manifest"; return
  fi

  while read -r FNAME VERSION SHA; do
    WANTED["$FNAME"]=1
    DEST="$DOWNLOAD_DIR/$FNAME"
    if [[ -f "$DEST" ]] && sha_ok "$SHA" "$DEST"; then
      echo "  $FNAME already present (checksum OK)"
      continue
    fi
    rm -f "$DEST"
    # Archives live under <category>/<version>/ or directly under <category>/
    GOT=0
    for URL in "$ASSETS/$CATEGORY/$VERSION/$FNAME" "$ASSETS/$CATEGORY/$FNAME"; do
      if curl -fsSLo "$DEST" "$URL"; then GOT=1; echo "  Downloaded $FNAME"; break; fi
    done
    if [[ $GOT -eq 0 ]]; then
      rm -f "$DEST"; problem "$REQ" "could not download $FNAME (version $VERSION)"; continue
    fi
    sha_ok "$SHA" "$DEST" || problem "$REQ" "checksum mismatch for $FNAME — expected $SHA"
  done <<< "$ENTRIES"
}

for M in "${MANIFESTS[@]}";          do stage_manifest "$M" 1; done
for M in "${OPTIONAL_MANIFESTS[@]}"; do stage_manifest "$M" 0; done

if [[ $ERRORS -gt 0 ]]; then
  echo "ERROR: $ERRORS model file problem(s) — staging is incomplete."
  exit 1
fi
[[ $WARNINGS -gt 0 ]] && echo "Note: $WARNINGS optional model file(s) not staged (see warnings above)."

# Drop files no manifest asks for (e.g. caspian 8.1.0 after the manifest moved
# to 8.1.2) so the bundle carries only what the resource pod will install.
for F in "$DOWNLOAD_DIR"/*.manifest "$DOWNLOAD_DIR"/*.tar.gz; do
  [[ -e "$F" ]] || continue
  if [[ -z "${WANTED[$(basename "$F")]:-}" ]]; then
    rm -f "$F"
    echo "Removed stale $(basename "$F")"
  fi
done
echo "All model files staged and verified against their manifests: $DOWNLOAD_DIR"
SCRIPT
chmod +x "$BASE_DIR/download_lv_models.sh"

echo "  Running download_lv_images.sh..."
env BASE_DIR="$BASE_DIR" LV_VERSION="$LV_VERSION" bash "$BASE_DIR/download_lv_images.sh"
compgen -G "$BASE_DIR/lv_images-offline/*.tar" > /dev/null \
  || { echo "ERROR: download_lv_images.sh produced no image tarballs."; exit 1; }

echo "  Running download_lv_models.sh..."
env BASE_DIR="$BASE_DIR" bash "$BASE_DIR/download_lv_models.sh"
compgen -G "$BASE_DIR/lv_models-offline/*.tar.gz" > /dev/null \
  || { echo "ERROR: download_lv_models.sh produced no model archives."; exit 1; }


# ==============================================================================
step "10/10  External services repos + images, registry image"
# ==============================================================================

# ---- External service repos --------------------------------------------------
SERVICES_DIR="$BASE_DIR/services-offline"
mkdir -p "$SERVICES_DIR"
cd "$SERVICES_DIR"

for REPO in mrcp-api mrcp-client external-services; do
  if [[ ! -d "$REPO/.git" ]]; then
    git clone "https://github.com/lumenvox/${REPO}.git"
  else
    # A checkout from an earlier release would carry the old image tags / compose layout
    echo "  $REPO already cloned — updating."
    git -C "$REPO" pull --ff-only || echo "  WARNING: could not update $REPO — using the existing checkout."
  fi
done

# Ensure docker-compose files are present for external-services
cd "$SERVICES_DIR/external-services"
for FILE in docker-compose.yaml rabbitmq.conf .env; do
  URL="https://raw.githubusercontent.com/lumenvox/external-services/master/$FILE"
  if [[ -f "$FILE" ]]; then
    echo "  $FILE already present."
  else
    curl -fLO "$URL"
  fi
done

# ---- External service images (mongo/postgres/rabbitmq/redis) ------------------
# Tags come from the compose file, so the staged images always match what
# `docker compose up` will ask for on the offline server (04 rewrites only the
# registry prefix, keeping the tag).
mkdir -p "$BASE_DIR/lv_images-offline"
mapfile -t EXT_IMAGES < <(awk '/^[[:space:]]+image:/ {print $2}' docker-compose.yaml | grep -E '(mongo|postgres|rabbitmq|redis):' | sort -u)
[[ ${#EXT_IMAGES[@]} -ge 4 ]] || { echo "ERROR: expected 4 external-service images in docker-compose.yaml, found ${#EXT_IMAGES[@]}."; exit 1; }
for IMG in "${EXT_IMAGES[@]}"; do
  TAR="$BASE_DIR/lv_images-offline/$(echo "$IMG" | tr '/:' '_').tar"
  if [[ ! -f "$TAR" ]]; then
    echo "  Pulling $IMG..."
    docker pull --platform linux/amd64 "$IMG"
    docker save -o "$TAR" "$IMG"
  else
    echo "  $(basename "$TAR") already present — skipping."
  fi
done

# ---- Docker registry image (used by 02a when the registry server has none) ----
REGISTRY_DIR="$BASE_DIR/registry-offline"
mkdir -p "$REGISTRY_DIR"
REGISTRY_TAR="$REGISTRY_DIR/$(echo "$REGISTRY_IMAGE" | tr ':' '_').tar"
if [[ ! -f "$REGISTRY_TAR" ]]; then
  echo "  Pulling $REGISTRY_IMAGE..."
  docker pull --platform linux/amd64 "$REGISTRY_IMAGE"
  docker save "$REGISTRY_IMAGE" > "$REGISTRY_TAR"
else
  echo "  $(basename "$REGISTRY_TAR") already present — skipping."
fi


# ==============================================================================
step "FINAL  Verify staged assets"
# ==============================================================================
MISSING=()
check_asset() {  # <dir> <glob> <label>
  local dir="$1" glob="$2" label="$3"
  compgen -G "$dir/$glob" > /dev/null || MISSING+=("$label  ($dir/$glob)")
}
check_asset "$BASE_DIR/docker-offline"        "*.deb"         "Docker packages"
if [[ "$DISTRO" == "debian" ]]; then
  check_asset "$BASE_DIR/deb-deps-offline"    "*.deb"         "Debian prerequisite packages"
fi
check_asset "$BASE_DIR/k8s-offline"           "*.deb"         "Kubernetes packages"
check_asset "$BASE_DIR/k8s-images"            "*.tar"         "K8s control-plane images"
check_asset "$BASE_DIR/calico-offline"        "calico.yaml"   "Calico manifest"
check_asset "$BASE_DIR/calico-offline"        "*.tar"         "Calico images"
check_asset "$BASE_DIR/crictl-offline"        "*.deb"         "crictl package"
check_asset "$BASE_DIR/istio-offline"         "istio-*-linux-amd64.tar.gz" "istioctl tarball"
check_asset "$BASE_DIR/istio-offline"         "gateway-api-*.yaml" "Gateway API CRDs"
check_asset "$BASE_DIR/istio-offline"         "*.tar"         "Istio images"
check_asset "$BASE_DIR/helm-offline"          "helm-*.tar.gz" "Helm binary tarball"
check_asset "$BASE_DIR/lv_images-offline"     "*.tar"         "LumenVox platform images"
for SVC in mongo postgres rabbitmq redis; do
  check_asset "$BASE_DIR/lv_images-offline"   "*_${SVC}_*.tar" "external service image ($SVC)"
done
check_asset "$BASE_DIR/lv_models-offline"     "*.manifest"    "Model manifests"
check_asset "$BASE_DIR/lv_models-offline"     "*.tar.gz"      "Model archives"
check_asset "$BASE_DIR/registry-offline"      "*.tar"         "Docker registry image"
[[ -d "$BASE_DIR/helm-offline/lumenvox" ]] \
  || MISSING+=("LumenVox Helm chart  ($BASE_DIR/helm-offline/lumenvox)")
[[ -f "$BASE_DIR/values.yaml" ]] \
  || MISSING+=("values.yaml  ($BASE_DIR/values.yaml)")
for REPO in mrcp-api mrcp-client external-services; do
  [[ -d "$BASE_DIR/services-offline/$REPO" ]] \
    || MISSING+=("service repo $REPO  ($BASE_DIR/services-offline/$REPO)")
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo ""
  echo "  ERROR: staging is INCOMPLETE — missing assets:"
  printf '    - %s\n' "${MISSING[@]}"
  echo ""
  echo "  Fix the errors above and re-run this script (already-downloaded assets"
  echo "  are skipped). Do NOT proceed to 02/01b with an incomplete staging dir."
  exit 1
fi
echo "  All expected assets present."

# ==============================================================================
echo ""
echo "=========================================="
echo " All assets staged successfully under $BASE_DIR"
echo ""
echo " NEXT STEPS:"
echo "  1. Edit $BASE_DIR/values.yaml with your clusterGUID, IPs,"
echo "     hostnameSuffix, languages, and TTS voices. The image repository"
echo "     (my-docker-registry.com:5000), tag (:${LV_VERSION}) and the Istio"
echo "     settings are already filled in."
echo ""
echo "  2. Run 01b_prepare_transfer_bundle.sh (on this machine)"
echo "     to validate image tarballs, bundle all staged assets into a"
echo "     single transfer archive, and generate its SHA-256 checksum."
echo "     Then deliver the bundle + checksum to the customer."
echo "     See CUSTOMER-INSTALL-GUIDE.md for the full procedure."
echo "=========================================="
