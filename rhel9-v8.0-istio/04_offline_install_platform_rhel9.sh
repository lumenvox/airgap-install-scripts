#!/bin/bash
# =============================================================================
# 04_offline_install_platform_rhel9.sh  —  Run on the OFFLINE server  (RHEL 9, v8.0 + Istio)
#
# Installs the full LumenVox platform stack:
#   1.  Create lumenvox namespace (labelled for Istio sidecar injection)
#   2.  Configure external services (docker-compose) — updating image refs
#       to point to the private registry
#   3.  Write .env credentials
#   4.  Start MongoDB, PostgreSQL, RabbitMQ, Redis
#   5.  Create Kubernetes secrets from .env credentials
#   6.  Generate self-signed TLS certificate (if not already present)
#   7.  Create speech-tls-secret in Kubernetes (lumenvox + istio-ingress namespaces)
#   8.  Pre-create the lang PersistentVolume
#   9.  Helm install lumenvox (the chart renders the Istio Gateway + HTTPRoutes)
#  10.  Copy model manifests and archives to /data/lang/; restart deployments
#  11.  Verify the Istio gateway is exposed on this node's IP (externalIPs)
#  12.  Configure MRCP-API
#  13.  Configure MRCP-Client
#
# Prerequisites:
#   • 03_offline_install_infra_rhel9.sh completed successfully (Istio is part of 03)
#   • <base-dir>/values.yaml edited with your clusterGuid, IPs, hostnameSuffix,
#     languages, and TTS voices
#
# Edit the CONFIG section below before running.
# =============================================================================
set -euo pipefail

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

# hostPath volumes (/data/*) are denied under SELinux Enforcing
if command -v getenforce &>/dev/null && [[ "$(getenforce)" == "Enforcing" ]]; then
  echo "ERROR: SELinux is Enforcing — LumenVox hostPath volumes will fail."
  echo "       Run 00_system_prereqs_rhel9.sh (sets SELinux to permissive), then re-run."
  exit 1
fi

# Must run as the user that ran 03: it has Docker access and the kubectl config.
# A user outside the docker group would hit sg's group-password prompt
# ("failed to crypt password"), so check membership before re-executing.
if ! id -nG "$USER" | grep -qw docker; then
  echo "ERROR: user '$USER' is not in the docker group."
  echo "       Run as the user that ran 03_offline_install_infra_rhel9.sh, or give"
  echo "       '$USER' access (then log out and back in):"
  echo "         sudo usermod -aG docker $USER"
  exit 1
fi
if ! kubectl get namespace default &>/dev/null; then
  echo "ERROR: kubectl cannot reach the cluster as user '$USER'."
  echo "       Run as the user that ran 03_offline_install_infra_rhel9.sh, or give"
  echo "       '$USER' a kubectl config:"
  echo "         mkdir -p ~/.kube && sudo cp /etc/kubernetes/admin.conf ~/.kube/config"
  echo "         sudo chown \"\$(id -u):\$(id -g)\" ~/.kube/config"
  exit 1
fi
if ! kubectl get deployment istiod -n istio-system &>/dev/null; then
  echo "ERROR: Istio is not installed (no istiod in istio-system)."
  echo "       Run 03_offline_install_infra_rhel9.sh first — it installs Istio."
  exit 1
fi

# Ensure docker group membership is active in this session.
# 'newgrp docker' does not work inside scripts — it spawns a new shell and halts.
# Instead, re-execute this script under the docker group if it is not already active.
if ! id -nG | grep -qw docker; then
  echo "Docker group not active in current session — re-executing with 'sg docker'..."
  exec sg docker "$0" "$@"
fi

# =============================================================================
# CONFIG  (hardcoded — change only if your registry hostname differs)
# =============================================================================
REGISTRY_HOST="my-docker-registry.com"
REGISTRY_PORT="5000"
REGISTRY="${REGISTRY_HOST}:${REGISTRY_PORT}"

LV_VERSION="8.0"           # Must match the version used in 01_online_download_rhel9.sh

NAMESPACE="lumenvox"
GATEWAY_NAMESPACE="istio-ingress"   # must match global.lumenvox.gateway.namespace in values.yaml

# DB usernames — change here if your org uses different usernames
MONGO_USER="lvuser"
POSTGRES_USER="lvuser"
RABBITMQ_USER="lvuser"
# =============================================================================

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
prompt() {
  local var="$1" label="$2" default="$3"
  read -rp "  ${label} [${default}]: " _input
  printf -v "$var" '%s' "${_input:-$default}"
}

prompt_secret() {
  local var="$1" label="$2" default="$3"
  read -rsp "  ${label} [${default}]: " _input
  echo
  printf -v "$var" '%s' "${_input:-$default}"
}

# ---------------------------------------------------------------------------
# Interactive configuration
# ---------------------------------------------------------------------------
echo ""
echo "=============================================="
echo " 04_offline_install_platform_rhel9.sh — Configuration"
echo " Press Enter to accept the value in [brackets]"
echo "=============================================="
prompt BASE_DIR        "Base directory for all assets"           "/lumenvox"

# Default the suffix from values.yaml (without its leading dot) so the two cannot disagree
VALUES_SUFFIX="$(grep -E '^[[:space:]]*hostnameSuffix[[:space:]]*:' "$BASE_DIR/values.yaml" 2>/dev/null \
  | head -1 | sed -E "s/^[^:]*:[[:space:]]*//; s/[[:space:]]+#.*//; s/[\"']//g; s/^\.//" | tr -d '[:space:]' || true)"
prompt HOSTNAME_SUFFIX "Hostname suffix (must match values.yaml)" "${VALUES_SUFFIX:-lumenvox.local}"
echo ""
echo "  Database credentials (input is hidden). Do not use \" \\ | & ! @ # \$ % in passwords:"
prompt_secret MONGO_PASSWORD    "MongoDB password"    "mongo1234"
prompt_secret POSTGRES_PASSWORD "PostgreSQL password" "postgres1234"
prompt_secret RABBITMQ_PASSWORD "RabbitMQ password"   "rabbit1234"
prompt_secret REDIS_PASSWORD    "Redis password"      "redis1234"
echo ""
echo "  Base dir  : ${BASE_DIR}"
echo "  Registry  : ${REGISTRY}"
echo "  Hostname  : *.${HOSTNAME_SUFFIX}"
echo "  Sample URL: https://management-api.${HOSTNAME_SUFFIX}"
echo "=============================================="
echo ""

# These characters break the .env file, the RabbitMQ definitions JSON or sed
for PW in "$MONGO_PASSWORD" "$POSTGRES_PASSWORD" "$RABBITMQ_PASSWORD" "$REDIS_PASSWORD"; do
  if printf '%s' "$PW" | grep -q '["\\|&!@#$%]'; then
    echo "ERROR: a password contains one of the characters \" \\ | & ! @ # \$ % — choose another."
    exit 1
  fi
done

# Derived paths — set after BASE_DIR is known
HELM_CHART="$BASE_DIR/helm-offline/lumenvox"
VALUES_FILE="$BASE_DIR/values.yaml"

if [[ ! -f "$VALUES_FILE" ]]; then
  echo "ERROR: $VALUES_FILE not found."
  echo "Copy values.yaml to $BASE_DIR and edit it before running this script."
  exit 1
fi
# values.yaml ships with <placeholders>; installing with them left in gives an
# unusable platform (and the check is cheaper than discovering that from CrashLoops)
if grep -nE '^[^#]*"<[^>]+>"' "$VALUES_FILE"; then
  echo "ERROR: $VALUES_FILE still contains <placeholder> values (listed above)."
  echo "       Replace them — clusterGuid and the four external-service IPs — then re-run."
  exit 1
fi

# Detect the primary IP of this (offline) server for hosts file output
OFFLINE_SERVER_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
OFFLINE_SERVER_IP="${OFFLINE_SERVER_IP:-<OFFLINE-SERVER-IP>}"

step() { echo; echo "==== $* ===="; }


# ==============================================================================
step "1/13  Create Kubernetes namespace"
# ==============================================================================
kubectl get namespace "$NAMESPACE" &>/dev/null \
  || kubectl create namespace "$NAMESPACE"
# Pods created in a labelled namespace get the Istio sidecar at creation. Done
# before helm install so nothing starts without it (an upgrade can strip the
# label, so it is re-applied after each helm operation below).
kubectl label namespace "$NAMESPACE" istio-injection=enabled --overwrite
echo "  Namespace '$NAMESPACE' ready (istio-injection=enabled)."


# ==============================================================================
step "2/13  Configure external services"
# ==============================================================================
EXT_SVC_SRC="$BASE_DIR/services-offline/external-services"
EXT_SVC_DIR="$HOME/external-services"

if [[ ! -d "$EXT_SVC_SRC" ]]; then
  echo "  ERROR: $EXT_SVC_SRC not found."
  echo "  Ensure the rsync from the online server included the services-offline directory."
  exit 1
fi

# Remove any copy from a previous run first — git pack files inside are
# read-only, and cp cannot overwrite them (re-run would fail with EACCES).
# (containers write root-owned files into this tree — needs sudo)
sudo rm -rf "$EXT_SVC_DIR"
mkdir -p "$EXT_SVC_DIR"
cp -r "$EXT_SVC_SRC/." "$EXT_SVC_DIR/"
cd "$EXT_SVC_DIR"

# Rewrite all image references to point at the private registry, keeping the tag
# the compose file asks for (01 staged exactly those tags). Handles both bare
# names (mongo:8.3.4) and docker.io/ prefixed names (docker.io/mongo:8.3.4).
sed -i -E "s#image:[[:space:]]+(docker\.io/)?(mongo|postgres|rabbitmq|redis):#image: ${REGISTRY}/\2:#g" docker-compose.yaml

# Verify — fail fast if any docker.io reference survived
if grep -qE "image:.*docker\.io/" docker-compose.yaml; then
  echo "  ERROR: docker.io references still found in docker-compose.yaml after substitution:"
  grep -E "image:.*docker\.io/" docker-compose.yaml
  exit 1
fi

echo "  docker-compose.yaml updated:"
grep "image:" docker-compose.yaml

# Inject restart policy into each service (reads RESTART_POLICY from .env at runtime)
grep -q "restart:" docker-compose.yaml \
  || sed -i '/^    image:/a\    restart: ${RESTART_POLICY:-no}' docker-compose.yaml
echo "  restart policy present."

# RabbitMQ: the compose file mounts config/rabbitmq.conf and config/definitions.json.
# definitions.json creates the user and the 'capacity-private-cloud' vhost the
# chart connects with (values.yaml: rabbitmq.connection.vhost).
mkdir -p "$EXT_SVC_DIR/config"
cp "$EXT_SVC_DIR/rabbitmq.conf" "$EXT_SVC_DIR/config/rabbitmq.conf"
cat > "$EXT_SVC_DIR/config/definitions.json" <<EOF
{
  "users": [
    {
      "name": "${RABBITMQ_USER}",
      "password": "${RABBITMQ_PASSWORD}",
      "tags": ["administrator"]
    }
  ],
  "vhosts": [
    { "name": "/" },
    { "name": "capacity-private-cloud" }
  ],
  "permissions": [
    {
      "user": "${RABBITMQ_USER}",
      "vhost": "/",
      "configure": ".*",
      "write": ".*",
      "read": ".*"
    },
    {
      "user": "${RABBITMQ_USER}",
      "vhost": "capacity-private-cloud",
      "configure": ".*",
      "write": ".*",
      "read": ".*"
    }
  ]
}
EOF
echo "  RabbitMQ config + definitions written to $EXT_SVC_DIR/config/."


# ==============================================================================
step "3/13  Write .env credentials"
# ==============================================================================
cat > "$EXT_SVC_DIR/.env" <<EOF
#-------------------------#
# MongoDB Configuration
#-------------------------#
MONGO_INITDB_ROOT_USERNAME=${MONGO_USER}
MONGO_INITDB_ROOT_PASSWORD=${MONGO_PASSWORD}

#-------------------------#
# PostgreSQL Configuration
#-------------------------#
POSTGRES_USER=${POSTGRES_USER}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}

#-------------------------#
# RabbitMQ Configuration
#-------------------------#
RABBITMQ_USERNAME=${RABBITMQ_USER}
RABBITMQ_PASSWORD=${RABBITMQ_PASSWORD}

#-------------------------#
# Redis Configuration
#-------------------------#
REDIS_PASSWORD=${REDIS_PASSWORD}

#-------------------------#
# Restart Configuration
#-------------------------#
RESTART_POLICY=always
EOF
echo "  .env written."


# ==============================================================================
step "4/13  Start external services"
# ==============================================================================
cd "$EXT_SVC_DIR"
docker compose up -d
sleep 5
docker ps --filter "name=mongo\|postgres\|rabbit\|redis"
echo "  External services started (restart: always — auto-restarts on reboot)."


# ==============================================================================
step "5/13  Create Kubernetes secrets"
# ==============================================================================
create_secret() {
  local NAME="$1" LITERAL="$2"
  kubectl get secret "$NAME" -n "$NAMESPACE" &>/dev/null \
    && echo "  Secret $NAME already exists — skipping." \
    || kubectl create secret generic "$NAME" --from-literal="$LITERAL" -n "$NAMESPACE"
}

create_secret "mongodb-existing-secret"  "mongodb-root-password=${MONGO_PASSWORD}"
create_secret "postgres-existing-secret" "postgresql-password=${POSTGRES_PASSWORD}"
create_secret "rabbitmq-existing-secret" "rabbitmq-password=${RABBITMQ_PASSWORD}"
create_secret "redis-existing-secret"    "redis-password=${REDIS_PASSWORD}"
echo "  Kubernetes secrets created."


# ==============================================================================
step "6/13  Generate self-signed TLS certificate"
# ==============================================================================
TLS_KEY="$BASE_DIR/server.key"
TLS_CRT="$BASE_DIR/server.crt"

if [[ ! -f "$TLS_KEY" || ! -f "$TLS_CRT" ]]; then
  echo "  Generating 2048-bit RSA key and self-signed certificate..."
  openssl genrsa -out "$TLS_KEY" 2048

  openssl req -new -x509 -sha256 \
    -key "$TLS_KEY" \
    -out "$TLS_CRT" \
    -days 3650 \
    -subj "/CN=${HOSTNAME_SUFFIX}" \
    -addext "subjectAltName = \
DNS:lumenvox-api.${HOSTNAME_SUFFIX}, \
DNS:biometric-api.${HOSTNAME_SUFFIX}, \
DNS:management-api.${HOSTNAME_SUFFIX}, \
DNS:reporting-api.${HOSTNAME_SUFFIX}, \
DNS:admin-portal.${HOSTNAME_SUFFIX}, \
DNS:file-store.${HOSTNAME_SUFFIX}, \
DNS:deployment-portal.${HOSTNAME_SUFFIX}, \
DNS:grafana.${HOSTNAME_SUFFIX}"

  echo "  TLS cert generated: $TLS_CRT"
else
  echo "  TLS cert already exists — skipping generation."
fi


# ==============================================================================
step "7/13  Create speech-tls-secret in Kubernetes"
# ==============================================================================
# The Istio Gateway terminates TLS in its own namespace, so the secret must exist
# there too. That namespace is rendered by the chart (createIstioNamespace), so it
# is pre-created here with Helm ownership metadata — otherwise helm refuses to
# adopt a namespace it did not create. Re-run before every helm install, because
# `helm uninstall` removes the namespace (and the secret with it).
prepare_gateway_namespace() {
  # A namespace still terminating from an earlier uninstall must finish first
  for i in $(seq 1 60); do
    [[ "$(kubectl get namespace "$GATEWAY_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || true)" == "Terminating" ]] || break
    echo "  Waiting for namespace $GATEWAY_NAMESPACE to finish terminating (${i}/60)..."
    sleep 5
  done
  kubectl get namespace "$GATEWAY_NAMESPACE" &>/dev/null || kubectl create namespace "$GATEWAY_NAMESPACE"
  kubectl label namespace "$GATEWAY_NAMESPACE" app.kubernetes.io/managed-by=Helm --overwrite
  kubectl annotate namespace "$GATEWAY_NAMESPACE" meta.helm.sh/release-name=lumenvox meta.helm.sh/release-namespace="$NAMESPACE" --overwrite
  if ! kubectl get secret speech-tls-secret -n "$GATEWAY_NAMESPACE" &>/dev/null; then
    kubectl create secret tls speech-tls-secret --key "$TLS_KEY" --cert "$TLS_CRT" -n "$GATEWAY_NAMESPACE"
  fi
}

kubectl get secret speech-tls-secret -n "$NAMESPACE" &>/dev/null \
  && echo "  speech-tls-secret already exists in $NAMESPACE — skipping." \
  || kubectl create secret tls speech-tls-secret \
       --key "$TLS_KEY" \
       --cert "$TLS_CRT" \
       -n "$NAMESPACE"
prepare_gateway_namespace
echo "  speech-tls-secret ready in $NAMESPACE and $GATEWAY_NAMESPACE."


# ==============================================================================
step "8/13  Pre-create lang PersistentVolume"
# ==============================================================================
# The chart's volumes (Retain policy, hostPath) and claims must be completely gone
# before a new install: if an earlier release is still terminating, helm "updates"
# the half-deleted object and it then disappears — leaving e.g. no root-claim, so the
# directory-setup hook pod can never be scheduled and helm install times out.
CHART_PVS=(backends europa-cache file-store-certs file-store-data grammarlogs lang neuronmodels root tts-cache)

count_lines() { tr -d '[:space:]' <<<"$1"; }

# Number of chart PVCs in the namespace + chart PVs still present
leftover_storage_count() {
  local c n pv
  c=$(kubectl get pvc -n "$NAMESPACE" --no-headers 2>/dev/null | wc -l) || true
  n=$(count_lines "${c:-0}")
  for pv in "${CHART_PVS[@]}"; do
    if kubectl get pv "$pv" &>/dev/null; then n=$((n + 1)); fi
  done
  echo "$n"
}

# wait_for_release_cleanup <also wait for the gateway namespace: 1|0>
# Waits (up to 3 min) for pods, claims, volumes (and optionally $GATEWAY_NAMESPACE) to be gone.
wait_for_release_cleanup() {
  local CHECK_GW="$1" PODS GW_NS STORAGE p
  for i in $(seq 1 36); do
    p=$(kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | wc -l) || true
    PODS=$(count_lines "${p:-0}")
    GW_NS=0
    if [[ "$CHECK_GW" == "1" ]]; then
      p=$(kubectl get namespace "$GATEWAY_NAMESPACE" --no-headers 2>/dev/null | wc -l) || true
      GW_NS=$(count_lines "${p:-0}")
    fi
    STORAGE=$(leftover_storage_count)
    [[ "$PODS" -eq 0 && "$GW_NS" -eq 0 && "$STORAGE" -eq 0 ]] && return 0
    echo "  ${PODS} pod(s), ${STORAGE} volume/claim(s)$([[ "$CHECK_GW" == "1" ]] && echo ", gateway namespace present: ${GW_NS}") still being removed (${i}/36) — waiting 5s..."
    sleep 5
  done
  echo "  ERROR: the previous release was not fully removed after 3 minutes."
  echo "         kubectl get pods,pvc -n $NAMESPACE ; kubectl get pv"
  echo "         Remove what remains (kubectl delete ... --wait), then re-run this script."
  return 1
}

# No release, but objects from a failed/aborted attempt: remove them so the install starts clean
clear_leftover_storage() {
  [[ "$(leftover_storage_count)" -eq 0 ]] && return 0
  echo "  Found volume objects left over from an earlier attempt — removing them..."
  kubectl delete jobs --all -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null || true
  kubectl delete pods --all -n "$NAMESPACE" --wait=false >/dev/null || true
  kubectl delete pvc --all -n "$NAMESPACE" --wait=false >/dev/null || true
  kubectl delete pv "${CHART_PVS[@]}" --ignore-not-found --wait=false >/dev/null || true
  wait_for_release_cleanup 0
}

if ! helm status lumenvox -n "$NAMESPACE" &>/dev/null; then
  clear_leftover_storage || exit 1
fi

# lang-claim is NOT created by the helm chart and must be pre-created.
# The resource pod mounts this volume at /data/lang to access model files.
create_lang_pv() {
  sudo mkdir -p /data/lang/manifests /data/lang/downloads
  kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolume
metadata:
  name: lang
  labels:
    app.kubernetes.io/managed-by: Helm
  annotations:
    meta.helm.sh/release-name: lumenvox
    meta.helm.sh/release-namespace: ${NAMESPACE}
spec:
  capacity:
    storage: 6Gi
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  storageClassName: ""
  hostPath:
    path: /data/lang
EOF
}

if kubectl get pv lang &>/dev/null; then
  echo "  PersistentVolume 'lang' already exists — skipping."
else
  create_lang_pv
  echo "  PersistentVolume 'lang' created."
fi
echo "  lang PVC will be created and bound by helm install."


# ==============================================================================
step "9/13  Helm install LumenVox platform"
# ==============================================================================
# The 8.0 chart hard-codes a few docker.io images in its hook jobs
# (bitnami/kubectl for the gateway patch + TLS secret copy, busybox and curl for the
# optional default-deployment job). They cannot be pulled offline, so point them at
# the copies 02b pushed to the private registry. A hook that cannot start its pod
# would hang `helm install` until it times out.
patch_chart_images() {
  local f
  while IFS= read -r f; do
    sed -i -E \
      -e "s#(image:[[:space:]]*)\"?(docker\.io/)?(bitnami/)?kubectl:latest\"?#\1${REGISTRY}/kubectl:latest#" \
      -e "s#(image:[[:space:]]*)\"?(docker\.io/)?(library/)?busybox:latest\"?#\1${REGISTRY}/busybox:latest#" \
      -e "s#(image:[[:space:]]*)\"?(docker\.io/)?curlimages/curl:latest\"?#\1${REGISTRY}/curl:latest#" \
      "$f"
  done < <(grep -rlE '(kubectl|busybox|curlimages/curl):latest' "$HELM_CHART/templates" "$HELM_CHART"/charts/*/templates 2>/dev/null || true)
  if grep -rnE 'image:[[:space:]]*"?(docker\.io/)?(bitnami/kubectl|curlimages/curl|(library/)?busybox):latest' \
       "$HELM_CHART/templates" "$HELM_CHART"/charts/*/templates 2>/dev/null; then
    echo "  ERROR: chart still references docker.io images (listed above)."
    exit 1
  fi
  echo "  Chart hook-job images point at ${REGISTRY}."
}

# Istio settings are in values.yaml; repeating them as --set keeps the install on
# Istio even if a customer's values.yaml dropped them.
helm_install_lumenvox() {
  helm install lumenvox "$HELM_CHART" -n "$NAMESPACE" -f "$VALUES_FILE" \
    --set global.serviceMesh.type=istio \
    --set global.lumenvox.ingress.className=istio \
    --set global.lumenvox.gateway.namespace="$GATEWAY_NAMESPACE" \
    --timeout 10m
  # helm upgrade/install can leave the namespace without its injection label
  kubectl label namespace "$NAMESPACE" istio-injection=enabled --overwrite
}

wait_for_lang_pvc() {
  echo "  Waiting for lang-claim PVC to be bound (up to 5 min)..."
  local STATUS
  for i in $(seq 1 60); do
    STATUS=$(kubectl get pvc lang-claim -n "$NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [[ "$STATUS" == "Bound" ]]; then
      echo "  lang-claim is Bound."
      return 0
    fi
    echo "  lang-claim not bound yet (${i}/60) — waiting 5s..."
    sleep 5
  done
  echo ""
  echo "  ERROR: lang-claim PVC did not reach Bound state after 5 minutes."
  echo "  Check PVC status: kubectl get pvc -n ${NAMESPACE}"
  echo "  Check PV status:  kubectl get pv"
  return 1
}

patch_chart_images
if ! helm status lumenvox -n "$NAMESPACE" &>/dev/null; then
  helm_install_lumenvox
  echo "  Helm install complete."
else
  echo "  LumenVox already installed — skipping helm install."
fi

wait_for_lang_pvc || exit 1
kubectl get pvc -n "$NAMESPACE"

# Wait until all pods have been scheduled and are past Pending (up to 5 min)
echo "  Waiting for pods to move past Pending state (up to 5 min)..."
for i in $(seq 1 60); do
  TOTAL=$(kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | wc -l || echo 0)
  PENDING=$(kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | grep -c "Pending" || true)
  if [[ "$TOTAL" -gt 0 && "$PENDING" -eq 0 ]]; then
    echo "  All ${TOTAL} pods are past Pending — proceeding."
    break
  fi
  printf "  Check %d/60: %d pod(s) still Pending out of %d total...\n" "$i" "$PENDING" "$TOTAL"
  sleep 5
done
kubectl get po -n "$NAMESPACE"


# ==============================================================================
step "10/13  Load model files"
# ==============================================================================
MODELS_DIR="$BASE_DIR/lv_models-offline"

if [[ ! -d "$MODELS_DIR" ]]; then
  echo "  ERROR: $MODELS_DIR not found. Ensure rsync included this directory."
  exit 1
fi

# Reinstall the chart to reset /data directory permissions before copying model files
echo "  Reinstalling chart to reset /data permissions..."
helm uninstall lumenvox -n "$NAMESPACE"
# Hook jobs are not part of the release manifest, so uninstall leaves them (the
# directory-setup job and its pod stay for an hour) — remove them or the pod count never reaches 0
kubectl delete jobs --all -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null || true
echo "  Waiting for the release's pods, volumes and the gateway namespace to be removed (up to 3 min)..."
wait_for_release_cleanup 1 || exit 1

# helm uninstall deletes the PV (and the gateway namespace with its TLS secret):
# re-create them, then helm install recreates the PVC
create_lang_pv
prepare_gateway_namespace
echo "  lang PV and gateway namespace re-created."

helm_install_lumenvox
wait_for_lang_pvc || exit 1

# Wait for resource pod to be up before copying files
echo "  Waiting for resource pod to be Running (up to 3 min)..."
kubectl wait pod -l app.kubernetes.io/name=resource \
  -n "$NAMESPACE" --for=condition=Ready --timeout=180s 2>/dev/null || true

echo "  Copying manifest files to /data/lang/manifests/..."
sudo mkdir -p /data/lang/manifests /data/lang/downloads
sudo cp -p "$MODELS_DIR"/*.manifest /data/lang/manifests/

echo "  Copying model archives to /data/lang/downloads/..."
sudo cp -p "$MODELS_DIR"/*.tar.gz   /data/lang/downloads/

# Restart so every pod is (re)created with its Istio sidecar and sees the models
echo "  Restarting all deployments..."
kubectl rollout restart deployment -n "$NAMESPACE"
echo "  Waiting for deployments to roll out (up to 5 min)..."
kubectl rollout status deployment -n "$NAMESPACE" --timeout=300s 2>/dev/null || true
kubectl get po -n "$NAMESPACE"


# ==============================================================================
step "11/13  Verify the Istio gateway"
# ==============================================================================
# The Gateway rendered by the chart gets an auto-provisioned LoadBalancer Service in
# $GATEWAY_NAMESPACE. With no cloud load balancer it would stay <pending>, so it is
# exposed on this node's IP (externalIPs) to be reachable on 443. The chart's own
# gateway-patch job normally does this; this is the safety net if it did not.
GATEWAY_SVC=""
for i in $(seq 1 24); do
  GATEWAY_SVC="$(kubectl get svc -n "$GATEWAY_NAMESPACE" -l gateway.networking.k8s.io/gateway-name \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  [[ -n "$GATEWAY_SVC" ]] && break
  echo "  Waiting for Istio to provision the gateway Service (${i}/24)..."
  sleep 5
done

if [[ -z "$GATEWAY_SVC" ]]; then
  echo "  WARNING: no gateway Service found in $GATEWAY_NAMESPACE after 2 minutes."
  echo "           Check: kubectl get gateway,po,svc -n $GATEWAY_NAMESPACE"
else
  CURRENT_EXT_IP="$(kubectl get svc "$GATEWAY_SVC" -n "$GATEWAY_NAMESPACE" -o jsonpath='{.spec.externalIPs[0]}' 2>/dev/null || true)"
  if [[ -n "$CURRENT_EXT_IP" ]]; then
    echo "  Gateway Service '$GATEWAY_SVC' already exposed on ${CURRENT_EXT_IP}."
  else
    # The node's own address (no default route is assumed on an air-gapped host)
    NODE_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
    kubectl patch svc "$GATEWAY_SVC" -n "$GATEWAY_NAMESPACE" \
      -p "{\"spec\":{\"externalIPs\":[\"${NODE_IP}\"]}}"
    echo "  Gateway Service '$GATEWAY_SVC' exposed on ${NODE_IP}."
  fi
fi
kubectl get gateway,svc,po -n "$GATEWAY_NAMESPACE" || true
kubectl get httproute -A 2>/dev/null | head -20 || true


# ==============================================================================
step "12/13  Configure and start MRCP-API"
# ==============================================================================
MRCP_API_DIR="$HOME/mrcp-api"
cp -r "$BASE_DIR/services-offline/mrcp-api" "$MRCP_API_DIR" 2>/dev/null || true
cd "$MRCP_API_DIR/docker"

# Point to private registry, set product version, and enable auto-restart
sed -i "s|^DOCKER_REGISTRY=.*|DOCKER_REGISTRY=${REGISTRY}/|g" .env
sed -i "s|^PRODUCT_VERSION=.*|PRODUCT_VERSION=${LV_VERSION}|g" .env
grep -q "^RESTART_POLICY=" .env \
  && sed -i "s|^RESTART_POLICY=.*|RESTART_POLICY=always|g" .env \
  || echo "RESTART_POLICY=always" >> .env

# Inject restart policy into docker-compose if not already present
grep -q "restart:" docker-compose.yml 2>/dev/null \
  || grep -q "restart:" docker-compose.yaml 2>/dev/null \
  || sed -i '/^\s*image:/a\    restart: ${RESTART_POLICY:-no}' \
       docker-compose.yml docker-compose.yaml 2>/dev/null || true

# Copy TLS cert into certs directory
mkdir -p certs
cp "$TLS_CRT" certs/

docker compose down 2>/dev/null || true
echo "  MRCP-API configured. Start manually when ready:"
echo "    cd ~/mrcp-api/docker && docker compose up -d"


# ==============================================================================
step "13/13  Configure and start MRCP-Client"
# ==============================================================================
MRCP_CLIENT_DIR="$HOME/mrcp-client"
cp -r "$BASE_DIR/services-offline/mrcp-client" "$MRCP_CLIENT_DIR" 2>/dev/null || true
cd "$MRCP_CLIENT_DIR"

# Update image reference to private registry
sed -i "s|image:.*simple_mrcp_client.*|image: ${REGISTRY}/simple_mrcp_client|g" docker-compose.yml

echo "  MRCP-Client configured. Start manually when ready:"
echo "    cd ~/mrcp-client && docker compose up -d"


# ==============================================================================
echo ""
echo "=========================================="
echo " Platform installation complete!"
echo ""
echo " Verify everything is running:"
echo "   kubectl get po -A"
echo "   kubectl get gateway,httproute -A"
echo "   docker ps"
echo ""
echo " Management portal:"
echo "   https://management-api.${HOSTNAME_SUFFIX}"
echo " Admin Portal:"
echo "   https://admin-portal.${HOSTNAME_SUFFIX}"
echo ""
echo " NEXT STEPS:"
echo "  • Create a deployment via the Admin Portal"
echo "    (see: Setup via quick start (kubeadm) article)"
echo "  • License the server"
echo "    (see: Setting up the license reporter tool article)"

echo "=========================================="

# ==============================================================================
# Print ready-to-paste /etc/hosts entries for client machines
# ==============================================================================
echo ""
echo "=========================================="
echo " IMPORTANT: DNS / Hosts File Configuration"
echo "=========================================="
echo ""
echo " No DNS records exist for the LumenVox endpoints."
echo " Each client machine that needs to reach them must"
echo " add the following entries to its hosts file:"
echo ""
echo " Offline server IP: ${OFFLINE_SERVER_IP}"
echo " (Replace with the correct IP if behind a load balancer)"
echo ""

FQDNS=(
  "lumenvox-api.${HOSTNAME_SUFFIX}"
  "biometric-api.${HOSTNAME_SUFFIX}"
  "management-api.${HOSTNAME_SUFFIX}"
  "reporting-api.${HOSTNAME_SUFFIX}"
  "admin-portal.${HOSTNAME_SUFFIX}"
  "file-store.${HOSTNAME_SUFFIX}"
  "deployment-portal.${HOSTNAME_SUFFIX}"
  "grafana.${HOSTNAME_SUFFIX}"
)

for FQDN in "${FQDNS[@]}"; do
  printf "  %s %s\n" "${OFFLINE_SERVER_IP}" "${FQDN}"
done

echo ""
echo " --- Linux clients ---"
echo " Edit (as root/sudo):  /etc/hosts"
echo ""
echo " --- Windows clients ---"
echo " Edit (as Administrator):"
echo '   C:\Windows\System32\drivers\etc\hosts'
echo "   (Open Notepad as Administrator, then File > Open the path above)"
echo "=========================================="
