#!/bin/bash
# =============================================================================
# 02b_push_existing_registry.sh  —  Run on the customer's REGISTRY server
#                                   (the "online" server WITHOUT internet)
#
# Pushes the images from the transfer bundle into a Docker registry on a server
# with NO internet access (install one first with 02a if there is none).
#
# Requires NO internet and NO Docker daemon. It:
#   1. Installs crane from the staged tarball in the transfer bundle
#   2. Optionally logs in to the registry (if it requires auth)
#   3. Pushes all staged LumenVox platform images to the existing registry
#   4. Pushes the Istio images (istiod pilot + proxyv2)
#   5. Prints the registry catalog and the follow-up steps
#
# Prerequisites:
#   • The transfer bundle (created by 01b_prepare_transfer_bundle_rhel9.sh) has been
#     copied to this server and extracted, e.g. to /home/lvroot/lumenvox
#   • The Docker registry is running and reachable from this server
# =============================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Helper: prompt with visible default
# ---------------------------------------------------------------------------
prompt() {
  local var="$1" label="$2" default="$3"
  read -rp "  ${label} [${default}]: " _input
  printf -v "$var" '%s' "${_input:-$default}"
}

# ---------------------------------------------------------------------------
# Interactive configuration
# ---------------------------------------------------------------------------
echo ""
echo "=============================================="
echo " 02b_push_existing_registry.sh — Configuration"
echo " Press Enter to accept the value in [brackets]"
echo "=============================================="
# Default to the bundle this script was extracted with (<base-dir>/scripts/02b_...)
BUNDLE_BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -d "$BUNDLE_BASE/lv_images-offline" ]] || BUNDLE_BASE="/home/lvroot/lumenvox"
prompt BASE_DIR      "Base directory (extracted bundle)"        "$BUNDLE_BASE"
prompt REGISTRY_HOST "Registry hostname or IP (this machine)"   "localhost"
prompt REGISTRY_PORT "Registry port"                            "5000"
prompt REGISTRY_TLS  "Registry uses TLS/HTTPS? (yes/no)"        "no"
prompt REGISTRY_USER "Registry username (leave blank if no auth)" ""
REGISTRY_PASS=""
if [[ -n "$REGISTRY_USER" ]]; then
  read -rsp "  Registry password: " REGISTRY_PASS; echo
fi

REGISTRY="${REGISTRY_HOST}:${REGISTRY_PORT}"
SCHEME="http"
CRANE_ARGS=()
if [[ "${REGISTRY_TLS,,}" == "yes" || "${REGISTRY_TLS,,}" == "y" ]]; then
  SCHEME="https"
else
  # plain HTTP or self-signed TLS
  CRANE_ARGS+=(--insecure)
fi

echo ""
echo "  Base dir  : ${BASE_DIR}"
echo "  Registry  : ${SCHEME}://${REGISTRY}"
echo "=============================================="
echo ""

if [[ ! -d "$BASE_DIR/lv_images-offline" ]]; then
  echo "ERROR: $BASE_DIR/lv_images-offline not found."
  echo "       Extract the transfer bundle to $BASE_DIR first."
  exit 1
fi

step() { echo; echo "==== $* ===="; }

# ---------------------------------------------------------------------------
# Helper: read the image name (RepoTags[0]) out of a docker-save tarball
# ---------------------------------------------------------------------------
image_name_from_tar() {
  local tarfile="$1" manifest name
  manifest="$(tar -xOf "$tarfile" manifest.json 2>/dev/null || true)"
  [[ -z "$manifest" ]] && return 1
  if command -v python3 &>/dev/null; then
    name="$(printf '%s' "$manifest" \
      | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["RepoTags"][0])' 2>/dev/null || true)"
  else
    name="$(printf '%s' "$manifest" \
      | sed -n 's/.*"RepoTags":[[:space:]]*\[[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
  fi
  [[ -z "$name" ]] && return 1
  printf '%s' "$name"
}

# ==============================================================================
step "1/4  Install crane from staged tarball (no internet needed)"
# ==============================================================================
CRANE_TARBALL="$BASE_DIR/crane-offline/go-containerregistry_Linux_x86_64.tar.gz"
if ! command -v crane &>/dev/null; then
  if [[ ! -f "$CRANE_TARBALL" ]]; then
    echo "ERROR: crane not installed and $CRANE_TARBALL not found."
    echo "       Re-create the bundle with 01b_prepare_transfer_bundle_rhel9.sh."
    exit 1
  fi
  tar -xzf "$CRANE_TARBALL" -C /tmp crane
  sudo mv /tmp/crane /usr/local/bin/crane
  echo "  crane installed: $(crane version)"
else
  echo "  crane already installed ($(crane version)) — skipping."
fi

# ==============================================================================
step "2/4  Registry connectivity check"
# ==============================================================================
if [[ -n "$REGISTRY_USER" ]]; then
  crane auth login "$REGISTRY" -u "$REGISTRY_USER" -p "$REGISTRY_PASS" "${CRANE_ARGS[@]}"
  echo "  Logged in to $REGISTRY as $REGISTRY_USER."
fi

if curl -sf ${REGISTRY_USER:+-u "$REGISTRY_USER:$REGISTRY_PASS"} -k "${SCHEME}://${REGISTRY}/v2/" > /dev/null; then
  echo "  Registry reachable — OK"
else
  echo "  ERROR: Cannot reach ${SCHEME}://${REGISTRY}/v2/"
  echo "         Check that the registry is running and the host/port/TLS settings are correct."
  exit 1
fi

# ==============================================================================
step "3/4  Push all LumenVox platform images"
# ==============================================================================
IMAGE_DIR="$BASE_DIR/lv_images-offline"
PUSH_ERRORS=0

for TAR in "$IMAGE_DIR"/*.tar; do
  echo "----------------------------------------------------------"
  echo "Processing $(basename "$TAR")..."

  if ! IMAGE_FULL_NAME="$(image_name_from_tar "$TAR")"; then
    echo "  ERROR: Could not read image name from $TAR"
    PUSH_ERRORS=$((PUSH_ERRORS + 1))
    continue
  fi
  echo "  Image: $IMAGE_FULL_NAME"

  # Keep only the final path segment so tags in the registry are clean
  # (lumenvox/asr:8.0 -> asr:8.0, docker.io/mongo:8.3.4 -> mongo:8.3.4,
  # bitnami/kubectl:latest -> kubectl:latest — 04 points the chart's hook jobs at these names)
  CLEAN="${IMAGE_FULL_NAME##*/}"
  TARGET="${REGISTRY}/${CLEAN}"

  echo "  Pushing: $TARGET"
  if crane push "$TAR" "$TARGET" "${CRANE_ARGS[@]}"; then
    echo "  OK"
  else
    echo "  ERROR: push failed for $TARGET"
    PUSH_ERRORS=$((PUSH_ERRORS + 1))
  fi
done

# ==============================================================================
step "4/4  Push Istio images"
# ==============================================================================
ISTIO_IMG_DIR="$BASE_DIR/istio-offline"

for TAR in "$ISTIO_IMG_DIR"/*.tar; do
  [[ -e "$TAR" ]] || continue
  echo "Processing $(basename "$TAR")..."
  if ! IMAGE_FULL_NAME="$(image_name_from_tar "$TAR")"; then
    echo "  ERROR: Could not read image name from $TAR"
    PUSH_ERRORS=$((PUSH_ERRORS + 1))
    continue
  fi
  CLEAN="${IMAGE_FULL_NAME##*/}"     # pilot:1.32.1, proxyv2:1.32.1 (Istio hub = the registry root)
  TARGET="${REGISTRY}/${CLEAN}"
  echo "  Pushing: $TARGET"
  if crane push "$TAR" "$TARGET" "${CRANE_ARGS[@]}"; then
    echo "  OK"
  else
    echo "  ERROR: push failed for $TARGET"
    PUSH_ERRORS=$((PUSH_ERRORS + 1))
  fi
done

echo ""
echo "=========================================="
echo " Registry catalog:"
crane catalog "$REGISTRY" "${CRANE_ARGS[@]}" 2>/dev/null \
  || curl -s ${REGISTRY_USER:+-u "$REGISTRY_USER:$REGISTRY_PASS"} -k "${SCHEME}://${REGISTRY}/v2/_catalog"
echo ""
if [[ $PUSH_ERRORS -eq 0 ]]; then
  echo " All images pushed successfully."
else
  echo " WARNING: $PUSH_ERRORS push(es) failed — check output above."
fi
# Name the follow-up scripts for this OS (the bundle ships *_rhel9.sh on RHEL)
SFX=""
case "$(. /etc/os-release 2>/dev/null; echo "${ID:-}")" in
  rhel|centos|rocky|almalinux) SFX="_rhel9" ;;
esac
S="$BASE_DIR/scripts"

echo ""
echo " NEXT STEPS:"
echo "  1. Check $BASE_DIR/values.yaml — the image block must read:"
echo ""
echo "       image:"
echo "         repository: \"my-docker-registry.com:${REGISTRY_PORT}\""
echo "         pullPolicy: IfNotPresent"
echo "         tag: \":8.0\""
echo ""
echo "     (my-docker-registry.com is an alias the offline server maps to"
echo "      THIS server's IP in /etc/hosts — script 03 adds it automatically.)"
if [[ "$REGISTRY_PORT" != "5000" ]]; then
echo ""
echo "  !! Your registry port is ${REGISTRY_PORT}, not 5000. Also edit"
echo "     REGISTRY_PORT=\"5000\" -> \"${REGISTRY_PORT}\" in the CONFIG section of"
echo "     03_offline_install_infra${SFX}.sh and 04_offline_install_platform${SFX}.sh."
fi
if [[ "$SCHEME" == "https" ]]; then
echo ""
echo "  !! Your registry uses TLS. After running script 03 on the offline"
echo "     server, edit /etc/containerd/certs.d/my-docker-registry.com:${REGISTRY_PORT}/hosts.toml"
echo "     to use https:// URLs (and remove skip_verify if the cert is trusted),"
echo "     then: sudo systemctl restart containerd"
fi
echo ""
echo "  2. Sync assets to the offline server (run from THIS server;"
echo "     skip if THIS server is also the offline server):"
echo "     rsync -avzP ${BASE_DIR}/ ${USER}@<offline-server-ip>:${BASE_DIR}/"
echo ""
echo "  3. On the offline server run:"
echo "     ${S}/00_system_prereqs${SFX}.sh   (if not already done)"
echo "     ${S}/03_offline_install_infra${SFX}.sh"
echo "     ${S}/04_offline_install_platform${SFX}.sh"
echo "     — when 03 prompts for 'Online server IP', enter THIS server's IP."
echo "=========================================="
