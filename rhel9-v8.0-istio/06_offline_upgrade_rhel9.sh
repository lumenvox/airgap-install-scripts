#!/bin/bash
# =============================================================================
# 06_offline_upgrade_rhel9.sh  —  Run on the OFFLINE (platform) server  (RHEL 9, Istio)
#
# Upgrades an existing 8.x installation (done with 03 + 04) to a newer release
# delivered as a new transfer bundle, e.g. 8.0 -> 8.1:
#   1.  Pre-flight checks; shows current -> new versions and asks to confirm
#   2.  Saves the values the release is running with (helm get values) — the
#       upgrade uses THOSE, not the bundle's generic values.yaml
#   3.  Points the new chart's hook-job images at the private registry
#   4.  Renders the new chart and verifies every image is in the registry
#   5.  Checks the external-services (mongo/postgres/rabbitmq/redis) image tags
#       and, only if you agree, applies new ones
#   6.  Copies new model manifests/archives to /data/lang
#   7.  helm upgrade; re-applies the Istio injection label; restarts deployments
#   8.  Updates the MRCP-API version
#   9.  Verifies pods and the Istio gateway
#
# Prerequisites (see "Upgrading" in CUSTOMER-INSTALL-GUIDE-rhel9.md):
#   • The new bundle is extracted on this server (default /lumenvox)
#   • 02b_push_existing_registry.sh was run for the new bundle on the registry
#     server, so the new image tags are in the registry (old tags stay, which
#     is what makes `helm rollback` possible)
#
# Rolling back:  helm rollback lumenvox <previous-revision> -n lumenvox
# (the revision is printed in step 2). Data in /data and the databases is not
# touched by a rollback — check the release notes for schema changes first.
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

# Same requirements as 04: run as the user that installed the platform
if ! id -nG "$USER" | grep -qw docker; then
  echo "ERROR: user '$USER' is not in the docker group."
  echo "       Run as the user that ran 04_offline_install_platform_rhel9.sh."
  exit 1
fi
if ! kubectl get namespace default &>/dev/null; then
  echo "ERROR: kubectl cannot reach the cluster as user '$USER'."
  echo "       Run as the user that ran 03_offline_install_infra_rhel9.sh."
  exit 1
fi
if ! id -nG | grep -qw docker; then
  echo "Docker group not active in current session — re-executing with 'sg docker'..."
  exec sg docker "$0" "$@"
fi

# =============================================================================
# CONFIG  (must match 03/04)
# =============================================================================
REGISTRY_HOST="my-docker-registry.com"
REGISTRY_PORT="5000"
REGISTRY="${REGISTRY_HOST}:${REGISTRY_PORT}"
NAMESPACE="lumenvox"
GATEWAY_NAMESPACE="istio-ingress"
# =============================================================================

prompt() {
  local var="$1" label="$2" default="$3"
  read -rp "  ${label} [${default}]: " _input
  printf -v "$var" '%s' "${_input:-$default}"
}
step() { echo; echo "==== $* ===="; }

# Reads a top-level key from a Chart.yaml
chart_field() { awk -v k="$2" '$1==k":" {gsub(/["\047]/,"",$2); print $2; exit}' "$1"; }
# Reads a field from `helm list -o json` (single release)
json_field() { grep -o "\"$1\":\"[^\"]*\"" <<<"$2" | head -1 | cut -d'"' -f4; }

# <image-name> <tag> — is it in the private registry?
registry_has() {
  curl -sfI -o /dev/null \
    -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json' \
    "http://${REGISTRY}/v2/$1/manifests/$2"
}

echo ""
echo "=============================================="
echo " 06_offline_upgrade_rhel9.sh — Configuration"
echo " Press Enter to accept the value in [brackets]"
echo "=============================================="
prompt BASE_DIR "Base directory of the NEW bundle" "/lumenvox"

HELM_CHART="$BASE_DIR/helm-offline/lumenvox"
[[ -f "$HELM_CHART/Chart.yaml" ]] || { echo "ERROR: $HELM_CHART/Chart.yaml not found — extract the new bundle to $BASE_DIR first."; exit 1; }

NEW_CHART_VER="$(chart_field "$HELM_CHART/Chart.yaml" version)"
NEW_APP_VER="$(chart_field "$HELM_CHART/Chart.yaml" appVersion)"
# Image tags are major.minor (chart appVersion 8.1.0 -> images :8.1)
DEFAULT_TAG="${NEW_APP_VER%.*}"
prompt NEW_VERSION "New platform version = image tag without the colon" "$DEFAULT_TAG"


# ==============================================================================
step "1/9  Pre-flight checks"
# ==============================================================================
if ! kubectl get deployment istiod -n istio-system &>/dev/null; then
  echo "  ERROR: Istio is not installed (no istiod in istio-system)."
  exit 1
fi
RELEASE_JSON="$(helm list -n "$NAMESPACE" --filter '^lumenvox$' -o json 2>/dev/null || true)"
CUR_REV="$(json_field revision "$RELEASE_JSON")"
if [[ -z "$CUR_REV" ]]; then
  echo "  ERROR: no 'lumenvox' Helm release in namespace $NAMESPACE — nothing to upgrade."
  echo "         For a first install use 04_offline_install_platform_rhel9.sh."
  exit 1
fi
CUR_CHART="$(json_field chart "$RELEASE_JSON")"
CUR_APP="$(json_field app_version "$RELEASE_JSON")"
CUR_STATUS="$(json_field status "$RELEASE_JSON")"
if [[ "$CUR_STATUS" != "deployed" ]]; then
  echo "  ERROR: the current release is in state '$CUR_STATUS', not 'deployed'. Fix it first"
  echo "         (helm history lumenvox -n $NAMESPACE) — upgrading on top of a failed release is unsafe."
  exit 1
fi

# Istio is installed by 03 and is NOT upgraded here
BUNDLE_ISTIO="$(ls "$BASE_DIR"/istio-offline/istio-*-linux-amd64.tar.gz 2>/dev/null | head -1 | sed -E 's#.*/istio-(.*)-linux-amd64\.tar\.gz#\1#' || true)"
DEPLOYED_ISTIO="$(kubectl get deployment istiod -n istio-system -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://')"
if [[ -n "$BUNDLE_ISTIO" && "$BUNDLE_ISTIO" != "$DEPLOYED_ISTIO" ]]; then
  echo "  NOTE: the bundle carries Istio ${BUNDLE_ISTIO}; ${DEPLOYED_ISTIO} is installed. This script does"
  echo "        not upgrade Istio — the platform runs on the installed version."
fi

echo "  Installed : chart ${CUR_CHART} (app ${CUR_APP}), revision ${CUR_REV}"
echo "  New       : chart lumenvox-${NEW_CHART_VER} (app ${NEW_APP_VER}), images :${NEW_VERSION}"
echo "  Registry  : ${REGISTRY}"
echo ""
read -rp "  Proceed with the upgrade? Type yes: " CONFIRM
[[ "$CONFIRM" == "yes" ]] || { echo "Aborted — nothing was changed."; exit 1; }


# ==============================================================================
step "2/9  Save the current release values"
# ==============================================================================
# Only the values supplied at install/upgrade time (not chart defaults), so the new
# chart's own defaults apply. This file — not the bundle's generic values.yaml — is
# the upgrade input, which keeps clusterGuid, IPs, languages and voices.
SAVED_VALUES="$HOME/lumenvox-values-before-upgrade-$(date +%Y%m%d-%H%M%S).yaml"
helm get values lumenvox -n "$NAMESPACE" -o yaml > "$SAVED_VALUES"
chmod 600 "$SAVED_VALUES"
echo "  Saved to $SAVED_VALUES"
echo "  Current revision is ${CUR_REV}. To roll back later: helm rollback lumenvox ${CUR_REV} -n $NAMESPACE"


# ==============================================================================
step "3/9  Point the new chart's hook-job images at the private registry"
# ==============================================================================
# Same rewrite as 04: the chart hard-codes docker.io images in its hook jobs.
patch_chart_images() {
  local f
  while IFS= read -r f; do
    sed -i -E \
      -e "s#(image:[[:space:]]*)\"?(docker\.io/)?(bitnami/)?kubectl:latest\"?#\1${REGISTRY}/kubectl:latest#" \
      -e "s#(image:[[:space:]]*)\"?(docker\.io/)?(library/)?busybox:latest\"?#\1${REGISTRY}/busybox:latest#" \
      -e "s#(image:[[:space:]]*)\"?(docker\.io/)?curlimages/curl:latest\"?#\1${REGISTRY}/curl:latest#" \
      "$f"
  done < <(grep -rlE '(kubectl|busybox|curlimages/curl):latest' "$HELM_CHART/templates" "$HELM_CHART"/charts/*/templates 2>/dev/null || true)
}
patch_chart_images
echo "  Chart patched."


# ==============================================================================
step "4/9  Render the new chart and check every image is in the registry"
# ==============================================================================
# Nothing in the cluster has changed yet, so a failure here is free: a template
# error (e.g. a new required value) or a missing image stops the upgrade early.
UPGRADE_ARGS=(
  -n "$NAMESPACE" -f "$SAVED_VALUES"
  --set "global.image.tag=:${NEW_VERSION}"
  --set global.serviceMesh.type=istio
  --set global.lumenvox.ingress.className=istio
  --set global.lumenvox.gateway.namespace="$GATEWAY_NAMESPACE"
)
if ! RENDERED="$(helm template lumenvox "$HELM_CHART" "${UPGRADE_ARGS[@]}" 2>&1)"; then
  echo "  ERROR: the new chart does not render with your current values:"
  echo "$RENDERED" | head -20
  echo "  Nothing was changed. The release notes for ${NEW_VERSION} list any new required values;"
  echo "  add them with extra --set flags or edit $SAVED_VALUES and re-run."
  exit 1
fi

MISSING=0
while IFS= read -r IMG; do
  [[ -n "$IMG" ]] || continue
  if [[ "$IMG" != "${REGISTRY}/"* ]]; then
    echo "  WARNING: $IMG is not in the private registry — it would be pulled from the internet."
    MISSING=$((MISSING + 1))
    continue
  fi
  REF="${IMG#${REGISTRY}/}"
  if registry_has "${REF%:*}" "${REF##*:}"; then
    echo "  OK       $REF"
  else
    echo "  MISSING  $REF"
    MISSING=$((MISSING + 1))
  fi
done < <(awk '/^[[:space:]]+image:/ {print $2}' <<<"$RENDERED" | tr -d '"' | sort -u)

if [[ $MISSING -gt 0 ]]; then
  echo ""
  echo "  ERROR: $MISSING image(s) not available offline. Run 02b_push_existing_registry.sh"
  echo "         for the new bundle on the registry server, then re-run this script."
  echo "         Nothing was changed."
  exit 1
fi
echo "  All images present in ${REGISTRY}."


# ==============================================================================
step "5/9  External services (mongo / postgres / rabbitmq / redis)"
# ==============================================================================
# `helm upgrade` does not touch these docker-compose containers. If the new bundle's
# compose file asks for different image tags they are listed here; applying them is
# opt-in because a database major-version change can need a dump/restore.
NEW_COMPOSE="$BASE_DIR/services-offline/external-services/docker-compose.yaml"
CUR_COMPOSE="$HOME/external-services/docker-compose.yaml"

# "<service> <tag>" per line for the four services in a compose file
ext_tags() {
  grep -E '^[[:space:]]*image:' "$1" \
    | sed -nE 's#^[[:space:]]*image:[[:space:]]+([^[:space:]]*/)?(mongo|postgres|rabbitmq|redis):([^[:space:]]*).*#\2 \3#p' | sort
}

if [[ ! -f "$NEW_COMPOSE" || ! -f "$CUR_COMPOSE" ]]; then
  echo "  Compose file(s) not found ($NEW_COMPOSE / $CUR_COMPOSE) — skipping."
elif [[ "$(ext_tags "$NEW_COMPOSE")" == "$(ext_tags "$CUR_COMPOSE")" ]]; then
  echo "  External service image tags unchanged — nothing to do."
else
  echo "  The new bundle uses different external service images:"
  echo "    running : $(ext_tags "$CUR_COMPOSE" | awk '{printf "%s:%s  ", $1, $2}')"
  echo "    new     : $(ext_tags "$NEW_COMPOSE" | awk '{printf "%s:%s  ", $1, $2}')"
  CUR_PG="$(ext_tags "$CUR_COMPOSE" | awk '$1=="postgres" {split($2,a,/[.-]/); print a[1]}')" || true
  NEW_PG="$(ext_tags "$NEW_COMPOSE" | awk '$1=="postgres" {split($2,a,/[.-]/); print a[1]}')" || true
  if [[ -n "$CUR_PG" && -n "$NEW_PG" && "$CUR_PG" != "$NEW_PG" ]]; then
    echo "  !! PostgreSQL major version changes (${CUR_PG} -> ${NEW_PG}): the existing data directory is NOT"
    echo "     compatible — back up with pg_dumpall and restore instead of applying this in place."
  fi
  prompt APPLY_EXT "Apply the new tags and recreate those containers now? (yes/no)" "no"
  if [[ "${APPLY_EXT,,}" == "yes" ]]; then
    while read -r SVC TAG; do
      if ! registry_has "$SVC" "$TAG"; then
        echo "  ERROR: ${REGISTRY}/${SVC}:${TAG} is not in the registry — run 02b first."
        exit 1
      fi
    done < <(ext_tags "$NEW_COMPOSE")
    cp "$CUR_COMPOSE" "${CUR_COMPOSE}.before-upgrade"
    while read -r SVC TAG; do
      sed -i -E "s#(image:[[:space:]]+${REGISTRY}/${SVC}:)[^[:space:]]*#\1${TAG}#" "$CUR_COMPOSE"
    done < <(ext_tags "$NEW_COMPOSE")
    (cd "$HOME/external-services" && docker compose up -d)
    echo "  External services recreated (old compose file kept as ${CUR_COMPOSE}.before-upgrade)."
  else
    echo "  Left as is."
  fi
fi


# ==============================================================================
step "6/9  Copy new model files"
# ==============================================================================
MODELS_DIR="$BASE_DIR/lv_models-offline"
if compgen -G "$MODELS_DIR/*.manifest" > /dev/null; then
  # Before the upgrade so the resource service finds them when its pod restarts.
  # Manifests with the same name are replaced; archives of older versions stay.
  sudo mkdir -p /data/lang/manifests /data/lang/downloads
  sudo cp -p "$MODELS_DIR"/*.manifest /data/lang/manifests/
  sudo cp -p "$MODELS_DIR"/*.tar.gz   /data/lang/downloads/
  echo "  Model manifests and archives copied to /data/lang/."
else
  echo "  No model files in $MODELS_DIR — skipping (existing models stay in /data/lang)."
fi


# ==============================================================================
step "7/9  helm upgrade"
# ==============================================================================
if ! helm upgrade lumenvox "$HELM_CHART" "${UPGRADE_ARGS[@]}" --timeout 10m; then
  echo ""
  echo "  ERROR: helm upgrade failed. The release may be partly upgraded. To go back:"
  echo "    helm rollback lumenvox ${CUR_REV} -n $NAMESPACE"
  echo "  Review: helm history lumenvox -n $NAMESPACE ; kubectl get po -n $NAMESPACE"
  exit 1
fi
# An upgrade can leave the namespace without its injection label; restart so every
# pod is (re)created with its Istio sidecar
kubectl label namespace "$NAMESPACE" istio-injection=enabled --overwrite
echo "  Restarting deployments..."
kubectl rollout restart deployment -n "$NAMESPACE"
echo "  Waiting for deployments to roll out (up to 10 min)..."
kubectl rollout status deployment -n "$NAMESPACE" --timeout=600s 2>/dev/null || true


# ==============================================================================
step "8/9  MRCP-API version"
# ==============================================================================
MRCP_ENV="$HOME/mrcp-api/docker/.env"
if [[ -f "$MRCP_ENV" ]]; then
  sed -i "s|^PRODUCT_VERSION=.*|PRODUCT_VERSION=${NEW_VERSION}|g" "$MRCP_ENV"
  echo "  PRODUCT_VERSION=${NEW_VERSION} set in $MRCP_ENV."
  if [[ -n "$(cd "$HOME/mrcp-api/docker" && docker compose ps -q 2>/dev/null)" ]]; then
    if registry_has "mrcp-api" "$NEW_VERSION"; then
      (cd "$HOME/mrcp-api/docker" && docker compose up -d)
      echo "  MRCP-API was running — recreated on ${NEW_VERSION}."
    else
      echo "  WARNING: ${REGISTRY}/mrcp-api:${NEW_VERSION} is not in the registry; MRCP-API left on the old version."
    fi
  else
    echo "  MRCP-API is not running — it will use ${NEW_VERSION} when started."
  fi
else
  echo "  No MRCP-API configured on this server — skipping."
fi


# ==============================================================================
step "9/9  Verify"
# ==============================================================================
# The gateway Service must still be exposed on the node IP (the chart's gateway-patch
# job re-applies it on upgrade; this is the safety net, same as 04 step 11).
GATEWAY_SVC="$(kubectl get svc -n "$GATEWAY_NAMESPACE" -l gateway.networking.k8s.io/gateway-name \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -n "$GATEWAY_SVC" ]]; then
  if [[ -z "$(kubectl get svc "$GATEWAY_SVC" -n "$GATEWAY_NAMESPACE" -o jsonpath='{.spec.externalIPs[0]}' 2>/dev/null || true)" ]]; then
    NODE_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
    kubectl patch svc "$GATEWAY_SVC" -n "$GATEWAY_NAMESPACE" -p "{\"spec\":{\"externalIPs\":[\"${NODE_IP}\"]}}"
    echo "  Gateway Service '$GATEWAY_SVC' re-exposed on ${NODE_IP}."
  else
    echo "  Gateway Service '$GATEWAY_SVC' is exposed on $(kubectl get svc "$GATEWAY_SVC" -n "$GATEWAY_NAMESPACE" -o jsonpath='{.spec.externalIPs[0]}')."
  fi
else
  echo "  WARNING: no gateway Service found in $GATEWAY_NAMESPACE — check: kubectl get gateway,svc,po -n $GATEWAY_NAMESPACE"
fi

kubectl get po -n "$NAMESPACE"
NOT_READY="$(kubectl get po -n "$NAMESPACE" --no-headers 2>/dev/null \
  | awk '$3!="Completed" {split($2,a,"/"); if (a[1]!=a[2] || $3!="Running") print $1" ("$2", "$3")"}')"
helm list -n "$NAMESPACE"

echo ""
echo "=========================================="
if [[ -z "$NOT_READY" ]]; then
  echo " Upgrade complete: ${CUR_CHART} -> lumenvox-${NEW_CHART_VER} (images :${NEW_VERSION})."
else
  echo " Upgrade applied (${CUR_CHART} -> lumenvox-${NEW_CHART_VER}), but these pods are not Ready yet:"
  echo "$NOT_READY" | sed 's/^/   /'
  echo " Give them a few minutes (ASR/TTS load models on start); then check:"
  echo "   kubectl get po -n $NAMESPACE ; kubectl describe po <pod> -n $NAMESPACE"
fi
echo ""
echo " Values used for this upgrade: $SAVED_VALUES"
echo " To roll back:  helm rollback lumenvox ${CUR_REV} -n $NAMESPACE"
echo "                (then: kubectl rollout restart deployment -n $NAMESPACE)"
echo "=========================================="
