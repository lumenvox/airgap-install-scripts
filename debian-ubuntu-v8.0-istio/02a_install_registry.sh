#!/bin/bash
# =============================================================================
# 02a_install_registry.sh  —  Run on the customer's REGISTRY server
#                             (Debian 12 / Ubuntu 24.04, no internet) — OPTIONAL
#
# Only needed when the registry server does NOT already run a Docker
# registry. Uses only files from the transfer bundle:
#   1. Opens the registry port in UFW (if UFW is active)
#   2. Installs Docker from the bundled .deb packages (if not installed)
#   3. Loads the bundled registry image and starts it (auto-restarts on boot)
#   4. Verifies the registry answers
#
# Afterwards, run 02b_push_existing_registry.sh as normal.
# =============================================================================
set -euo pipefail

if [ -r /etc/os-release ]; then
    RELEASE_FILES="/etc/os-release"
else
    RELEASE_FILES="/etc/*-release"
fi
DISTRO="$(grep ^ID= $RELEASE_FILES | cut -d'=' -f2 | tr -d '"' | head -1)"
case "$DISTRO" in
  ubuntu|debian) ;;
  *) echo "ERROR: Unsupported OS '${DISTRO}'. This script supports Ubuntu and Debian only."; exit 1 ;;
esac

REGISTRY_IMAGE="registry:2.8.3"   # must match REGISTRY_IMAGE in 01_online_download.sh
CONTAINER_NAME="registry"

prompt() {
  local var="$1" label="$2" default="$3"
  read -rp "  ${label} [${default}]: " _input
  printf -v "$var" '%s' "${_input:-$default}"
}

# Install local .deb files offline, skipping packages already installed.
install_local_debs() {
  local TO_INSTALL=() debfile name
  for debfile in "$@"; do
    [[ -e "$debfile" ]] || continue
    name="$(dpkg-deb -f "$debfile" Package 2>/dev/null || true)"
    if [[ -n "$name" ]] && dpkg -s "$name" >/dev/null 2>&1; then
      echo "  $name already installed — skipping."
    else
      TO_INSTALL+=("$debfile")
    fi
  done
  if [[ ${#TO_INSTALL[@]} -gt 0 ]]; then
    echo "  Installing: ${TO_INSTALL[*]##*/}"
    sudo dpkg -i "${TO_INSTALL[@]}"
  else
    echo "  All packages already installed."
  fi
}

echo ""
echo "=============================================="
echo " 02a_install_registry.sh — Configuration"
echo " Press Enter to accept the value in [brackets]"
echo "=============================================="
prompt BASE_DIR      "Base directory (extracted bundle)"   "/lumenvox"
prompt REGISTRY_PORT "Registry port"                       "5000"
prompt REGISTRY_DATA "Directory to store registry images"  "/var/lib/registry"
echo ""

step() { echo; echo "==== $* ===="; }

REGISTRY_TAR="$BASE_DIR/registry-offline/$(echo "$REGISTRY_IMAGE" | tr ':' '_').tar"
if [[ ! -f "$REGISTRY_TAR" ]]; then
  echo "ERROR: $REGISTRY_TAR not found."
  echo "       Extract the transfer bundle to $(dirname "$BASE_DIR") first, or ask"
  echo "       Capacity for a bundle that includes the registry image."
  exit 1
fi

if curl -sf "http://localhost:${REGISTRY_PORT}/v2/" > /dev/null 2>&1; then
  echo "A registry is already answering on port ${REGISTRY_PORT} — nothing to do."
  echo "Run $BASE_DIR/scripts/02b_push_existing_registry.sh next."
  exit 0
fi

# ==============================================================================
step "1/4  Open port ${REGISTRY_PORT} in UFW"
# ==============================================================================
# The platform server pulls images from this port.
if command -v ufw &>/dev/null && sudo ufw status 2>/dev/null | grep -q "Status: active"; then
  sudo ufw allow "${REGISTRY_PORT}/tcp" > /dev/null
  echo "  Port ${REGISTRY_PORT}/tcp opened."
else
  echo "  UFW not active — skipping."
fi

# ==============================================================================
step "2/4  Install Docker from bundled packages"
# ==============================================================================
if command -v docker &>/dev/null; then
  echo "  Docker already installed — skipping."
else
  if [[ "$DISTRO" == "debian" ]]; then
    install_local_debs "$BASE_DIR"/deb-deps-offline/*.deb
  fi
  install_local_debs "$BASE_DIR"/docker-offline/*.deb
fi
sudo systemctl enable --now docker
echo "  Docker running."

# ==============================================================================
step "3/4  Load and start the registry"
# ==============================================================================
sudo docker load -i "$REGISTRY_TAR"
sudo mkdir -p "$REGISTRY_DATA"

if sudo docker container inspect "$CONTAINER_NAME" &>/dev/null; then
  echo "  Container '$CONTAINER_NAME' exists — starting it."
  sudo docker start "$CONTAINER_NAME" > /dev/null
else
  sudo docker run -d --restart=always --name "$CONTAINER_NAME" \
    -p "${REGISTRY_PORT}:5000" \
    -v "${REGISTRY_DATA}:/var/lib/registry" \
    "$REGISTRY_IMAGE" > /dev/null
fi
echo "  Registry container started (images stored in ${REGISTRY_DATA})."

# ==============================================================================
step "4/4  Verify"
# ==============================================================================
for i in $(seq 1 10); do
  if curl -sf "http://localhost:${REGISTRY_PORT}/v2/" > /dev/null; then
    echo "  Registry answering on http://localhost:${REGISTRY_PORT}/v2/ — OK"
    break
  fi
  if [[ $i -eq 10 ]]; then
    echo "  ERROR: registry did not answer. Check: sudo docker logs ${CONTAINER_NAME}"
    exit 1
  fi
  sleep 2
done

echo ""
echo "=========================================="
echo " Docker registry is running on port ${REGISTRY_PORT}."
echo ""
echo " NEXT STEP:"
echo "   $BASE_DIR/scripts/02b_push_existing_registry.sh"
echo "   — answer 'localhost' for the registry host, ${REGISTRY_PORT} for the port,"
echo "     'no' for TLS, and leave the username blank."
echo "=========================================="
