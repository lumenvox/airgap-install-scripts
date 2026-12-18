#!/bin/bash
# =============================================================================
# 02a_install_registry_rhel9.sh  —  Run on the customer's REGISTRY server
#                                   (RHEL 9, no internet) — OPTIONAL
#
# Only needed when the registry server does NOT already run a Docker
# registry. Uses only files from the transfer bundle:
#   1. Opens the registry port in firewalld (if firewalld is running)
#   2. Installs Docker from the bundled .rpm packages (if not installed)
#   3. Loads the bundled registry image and starts it (auto-restarts on boot)
#   4. Verifies the registry answers
#
# Afterwards, run 02b_push_existing_registry.sh as normal.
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

REGISTRY_IMAGE="registry:2.8.3"   # must match REGISTRY_IMAGE in 01_online_download_rhel9.sh
CONTAINER_NAME="registry"

prompt() {
  local var="$1" label="$2" default="$3"
  read -rp "  ${label} [${default}]: " _input
  printf -v "$var" '%s' "${_input:-$default}"
}

# Install local .rpm files offline, skipping packages already installed.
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

echo ""
echo "=============================================="
echo " 02a_install_registry_rhel9.sh — Configuration"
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
step "1/4  Open port ${REGISTRY_PORT} in firewalld"
# ==============================================================================
# The platform server pulls images from this port. Done before Docker starts:
# a firewalld reload while Docker is running can drop Docker's network rules.
if systemctl is-active --quiet firewalld; then
  sudo firewall-cmd --permanent --add-port="${REGISTRY_PORT}/tcp" > /dev/null
  sudo firewall-cmd --reload > /dev/null
  echo "  Port ${REGISTRY_PORT}/tcp opened."
else
  echo "  firewalld not running — skipping."
fi

# ==============================================================================
step "2/4  Install Docker from bundled packages"
# ==============================================================================
if command -v docker &>/dev/null; then
  echo "  Docker already installed — skipping."
else
  install_local_rpms "$BASE_DIR"/rpm-deps-offline/*.rpm "$BASE_DIR"/docker-offline/*.rpm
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
  # :Z relabels the data dir for SELinux (this server may be Enforcing)
  sudo docker run -d --restart=always --name "$CONTAINER_NAME" \
    -p "${REGISTRY_PORT}:5000" \
    -v "${REGISTRY_DATA}:/var/lib/registry:Z" \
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
