#!/bin/bash
# =============================================================================
# 01b_prepare_transfer_bundle_rhel9.sh  —  (v8.0 + Istio)  Run on an INTERNET-CONNECTED machine
#                                          (Capacity side), AFTER
#                                          01_online_download_rhel9.sh
#
# Variant for customers whose "online" server has NO internet access but runs
# a Docker registry and accepts file copies.
#
# What it does:
#   1. Stages the crane binary tarball (02b needs it offline to push images)
#   2. Validates every staged image tarball and repairs incomplete ones by
#      re-pulling with crane (Docker 27+ `docker save` can emit tarballs that
#      reference blobs missing from the archive — unusable offline)
#   3. Copies the install scripts + READMEs into the bundle so the customer
#      receives everything in one artifact
#   4. Packages the entire BASE_DIR into a single .tar transfer bundle
#      (with a SHA-256 checksum for integrity verification after transfer)
#
# The resulting bundle is delivered to the customer, copied onto their
# registry server, and extracted there. See CUSTOMER-INSTALL-GUIDE-rhel9.md.
#
# IMPORTANT: 01_online_download_rhel9.sh must be run on the SAME distro/version
# as the customer's servers (the staged .rpm packages are distro-specific).
# =============================================================================
set -euo pipefail

CRANE_VERSION="v0.20.6"
CRANE_TARBALL="go-containerregistry_Linux_x86_64.tar.gz"
CRANE_URL="https://github.com/google/go-containerregistry/releases/download/${CRANE_VERSION}/${CRANE_TARBALL}"

# ---------------------------------------------------------------------------
# Helper: prompt with visible default
# ---------------------------------------------------------------------------
prompt() {
  local var="$1" label="$2" default="$3"
  read -rp "  ${label} [${default}]: " _input
  printf -v "$var" '%s' "${_input:-$default}"
}

echo ""
echo "=============================================="
echo " 01b_prepare_transfer_bundle_rhel9.sh — Configuration"
echo " Press Enter to accept the value in [brackets]"
echo "=============================================="
prompt BASE_DIR   "Base directory used by 01_online_download_rhel9.sh" "/lumenvox"
BUNDLE_PARENT="$(dirname "$BASE_DIR")"
prompt BUNDLE_OUT "Output path for the transfer bundle"                 "${BUNDLE_PARENT%/}/lumenvox-transfer-bundle-8.0.tar"
echo ""

if [[ ! -d "$BASE_DIR" ]]; then
  echo "ERROR: $BASE_DIR not found. Run 01_online_download_rhel9.sh first."
  exit 1
fi
if [[ ! -d "$BASE_DIR/lv_images-offline" ]]; then
  echo "ERROR: $BASE_DIR/lv_images-offline not found — 01_online_download_rhel9.sh did not complete."
  exit 1
fi
if [[ ! -d "$BASE_DIR/lv_models-offline" ]] || ! ls "$BASE_DIR/lv_models-offline"/*.tar.gz &>/dev/null; then
  echo "ERROR: $BASE_DIR/lv_models-offline is missing or empty — model files were not downloaded."
  echo "       Run:  BASE_DIR=$BASE_DIR bash $BASE_DIR/download_lv_models.sh"
  exit 1
fi

# Warn early about a default values.yaml — shipping it unedited guarantees
# ImagePullBackOff on the offline server (chart pulls from docker.io).
if [[ -f "$BASE_DIR/values.yaml" ]] && ! grep -q 'my-docker-registry.com' "$BASE_DIR/values.yaml"; then
  echo "WARNING: $BASE_DIR/values.yaml does not reference my-docker-registry.com —"
  echo "         the image repository block has not been set. The customer (or you)"
  echo "         must edit it before 'helm install' runs on the offline server:"
  echo "           image:"
  echo "             repository: \"my-docker-registry.com:5000\""
  echo "             pullPolicy: IfNotPresent"
  echo "             tag: \":8.0\""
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
step "1/4  Stage crane binary for offline use"
# ==============================================================================
CRANE_DIR="$BASE_DIR/crane-offline"
mkdir -p "$CRANE_DIR"
if [[ ! -f "$CRANE_DIR/$CRANE_TARBALL" ]]; then
  echo "  Downloading crane ${CRANE_VERSION}..."
  curl -fLo "$CRANE_DIR/$CRANE_TARBALL" "$CRANE_URL"
else
  echo "  crane tarball already staged — skipping."
fi

# ==============================================================================
step "2/4  Validate staged image tarballs (repair incomplete ones with crane)"
# ==============================================================================
# Docker 27+ `docker save` can produce tarballs whose manifest references blobs
# that were never written into the archive ("file blobs/sha256/... not found in
# tar" when pushing). With no internet on the customer side, broken tarballs
# must be caught and repaired HERE, while we still have internet.

# Install crane locally from the staged tarball if not present
if ! command -v crane &>/dev/null; then
  tar -xzf "$CRANE_DIR/$CRANE_TARBALL" -C /tmp crane
  sudo mv /tmp/crane /usr/local/bin/crane
  echo "  crane installed locally: $(crane version)"
fi

VALIDATE_DIRS=(lv_images-offline istio-offline k8s-images calico-offline registry-offline)
REPAIRED=0
FAILED=0
for DIR in "${VALIDATE_DIRS[@]}"; do
  for TAR in "$BASE_DIR/$DIR"/*.tar; do
    [[ -e "$TAR" ]] || continue
    if crane validate --tarball "$TAR" >/dev/null 2>&1; then
      echo "  OK      $DIR/$(basename "$TAR")"
      continue
    fi
    # Broken — re-pull a self-contained tarball with crane
    if ! REF="$(image_name_from_tar "$TAR")"; then
      echo "  BROKEN  $DIR/$(basename "$TAR") — and could not read image name; fix manually."
      FAILED=$((FAILED + 1))
      continue
    fi
    echo "  BROKEN  $DIR/$(basename "$TAR") — re-pulling $REF with crane..."
    if crane pull --platform linux/amd64 "$REF" "${TAR}.new"; then
      mv "${TAR}.new" "$TAR"
      echo "          repaired."
      REPAIRED=$((REPAIRED + 1))
    else
      rm -f "${TAR}.new"
      echo "          ERROR: crane pull failed for $REF"
      FAILED=$((FAILED + 1))
    fi
  done
done
echo "  Validation done. Repaired: $REPAIRED, unrepairable: $FAILED."
if [[ $FAILED -gt 0 ]]; then
  echo "ERROR: $FAILED tarball(s) could not be repaired — do NOT ship this bundle."
  exit 1
fi

# The compressed duplicate created by download_lv_images.sh would double the
# bundle size and may now be stale after repairs — drop it.
if [[ -f "$BASE_DIR/lv_images-offline.tar.gz" ]]; then
  rm -f "$BASE_DIR/lv_images-offline.tar.gz"
  echo "  Removed redundant lv_images-offline.tar.gz (contents already in lv_images-offline/)."
fi

# ==============================================================================
step "3/4  Copy install scripts into the bundle"
# ==============================================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DEST="$BASE_DIR/scripts"
mkdir -p "$SCRIPTS_DEST"
MISSING_SCRIPTS=()
# 02b is OS-agnostic (crane/curl/tar only), so the shared script is bundled.
for F in 00_system_prereqs_rhel9.sh 02a_install_registry_rhel9.sh 02b_push_existing_registry.sh \
         03_offline_install_infra_rhel9.sh 04_offline_install_platform_rhel9.sh \
         05_offline_uninstall_rhel9.sh 06_offline_upgrade_rhel9.sh \
         README.md CUSTOMER-INSTALL-GUIDE-rhel9.md; do
  if [[ -f "$SCRIPT_DIR/$F" ]]; then
    cp "$SCRIPT_DIR/$F" "$SCRIPTS_DEST/"
    # strip Windows line endings — scripts copied from a Windows checkout fail with "bad interpreter"
    [[ "$F" == *.sh ]] && sed -i 's/\r$//' "$SCRIPTS_DEST/$F"
    echo "  Copied $F"
  elif [[ "$F" == *.sh ]]; then
    MISSING_SCRIPTS+=("$F")
  else
    echo "  WARNING: $F not found next to this script — not included in bundle."
  fi
done
chmod +x "$SCRIPTS_DEST"/*.sh 2>/dev/null || true

# A bundle without every install script is unusable on the customer side — stop
# here, before the long packaging step.
if [[ ${#MISSING_SCRIPTS[@]} -gt 0 ]]; then
  echo ""
  echo "ERROR: these scripts were not found in $SCRIPT_DIR:"
  printf '         %s\n' "${MISSING_SCRIPTS[@]}"
  echo "       Copy them next to $(basename "${BASH_SOURCE[0]}") and re-run."
  exit 1
fi

# ==============================================================================
step "4/4  Package BASE_DIR into transfer bundle"
# ==============================================================================
# e.g. BASE_DIR=/lumenvox puts the default bundle in / — pre-create it via sudo
if [[ ! -w "$(dirname "$BUNDLE_OUT")" ]]; then
  sudo touch "$BUNDLE_OUT" "${BUNDLE_OUT}.sha256"
  sudo chown "$USER":"$USER" "$BUNDLE_OUT" "${BUNDLE_OUT}.sha256"
fi

echo "  Creating $BUNDLE_OUT (this may take a while — the bundle is large)..."
tar cf "$BUNDLE_OUT" -C "$(dirname "$BASE_DIR")" "$(basename "$BASE_DIR")"

echo "  Generating SHA-256 checksum..."
# Record the bare filename so `sha256sum -c` works wherever the customer saves the files
(cd "$(dirname "$BUNDLE_OUT")" && sha256sum "$(basename "$BUNDLE_OUT")") > "${BUNDLE_OUT}.sha256"

BUNDLE_SIZE=$(du -h "$BUNDLE_OUT" | cut -f1)

echo ""
echo "=========================================="
echo " Transfer bundle ready: $BUNDLE_OUT (${BUNDLE_SIZE})"
echo " Checksum:              ${BUNDLE_OUT}.sha256"
echo ""
echo " DELIVER BOTH FILES to the customer. On their registry"
echo " ('online') server they should:"
echo "   1. Verify:  sha256sum -c $(basename "$BUNDLE_OUT").sha256"
echo "   2. Create the base directory (once), then extract:"
echo "        sudo mkdir -p $BASE_DIR && sudo chown \"\$USER\": $BASE_DIR"
echo "        tar xf $(basename "$BUNDLE_OUT") -C $(dirname "$BASE_DIR")"
echo "      (the bundle already contains the $(basename "$BASE_DIR")/ folder, so this"
echo "       creates $BASE_DIR — do NOT use -C $BASE_DIR)"
echo "   3. Run $BASE_DIR/scripts/02b_push_existing_registry.sh"
echo ""
echo " See CUSTOMER-INSTALL-GUIDE-rhel9.md for the full procedure."
echo "=========================================="
