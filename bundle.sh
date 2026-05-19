#!/usr/bin/env bash
# ==============================================================================
# bundle.sh — Create a self-contained air-gap deployment bundle
# Packages: image tar, wrapper scripts, configs, sha256 digests, docs
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
info() { echo -e "${CYAN}[INFO]${RESET}  $*"; }
ok()   { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
die()  { echo -e "${RED}[ERROR]${RESET} $*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
  cat <<EOF
${BOLD}bundle.sh${RESET} — Create portable air-gap deployment bundle

USAGE
  $0 --image IMAGE:TAG [OPTIONS]

OPTIONS
  --image     IMAGE:TAG   Image to export (required)
  --name      BUNDLE      Output bundle name (default: image name + timestamp)
  --runtime   RUNTIME     docker|podman|nerdctl (default: auto-detect)
  --platforms LIST        Comma-separated platforms (default: current host only)
                          e.g. linux/amd64,linux/arm64
  --include   PATH        Extra file/dir to include in bundle (repeatable)
  --sign                  Sign bundle with gpg (requires GPG_KEY_ID env var)
  --compress  ALG         gzip|zstd|none (default: gzip)
  -h, --help

EXAMPLES
  $0 --image myapp:1.0.0
  $0 --image myapp:1.0.0 --platforms linux/amd64,linux/arm64 --compress zstd
  $0 --image myapp:1.0.0 --include ./extra-certs --sign
EOF
  exit 0
}

# ── Defaults ──────────────────────────────────────────────────────────────────
IMAGE_NAME=""
BUNDLE_NAME=""
RUNTIME="auto"
PLATFORMS=""
EXTRA_INCLUDES=()
SIGN=false
COMPRESS="gzip"

# ── Parse args ────────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --image)     IMAGE_NAME="$2";            shift ;;
    --name)      BUNDLE_NAME="$2";           shift ;;
    --runtime)   RUNTIME="$2";              shift ;;
    --platforms) PLATFORMS="$2";            shift ;;
    --include)   EXTRA_INCLUDES+=("$2");    shift ;;
    --sign)      SIGN=true ;;
    --compress)  COMPRESS="$2";             shift ;;
    -h|--help)   usage ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done

[[ -z "$IMAGE_NAME" ]] && die "--image is required"

# ── Runtime detection ─────────────────────────────────────────────────────────
if [[ "$RUNTIME" == "auto" ]]; then
  for rt in docker podman nerdctl; do
    command -v "$rt" &>/dev/null && RUNTIME="$rt" && break
  done
  [[ "$RUNTIME" == "auto" ]] && die "No container runtime found"
fi
ok "Runtime: $RUNTIME"

# ── Derive names ──────────────────────────────────────────────────────────────
SAFE_NAME="${IMAGE_NAME//[:\/]/-}"
TIMESTAMP="$(date +%Y%m%d%H%M%S)"
[[ -z "$BUNDLE_NAME" ]] && BUNDLE_NAME="${SAFE_NAME}-airgap-${TIMESTAMP}"
BUILD_DIR="$(mktemp -d /tmp/airgap-bundle.XXXXXX)"
trap 'rm -rf "$BUILD_DIR"' EXIT

info "Bundle name : $BUNDLE_NAME"
info "Build dir   : $BUILD_DIR"

# ── Export image(s) ───────────────────────────────────────────────────────────
IMAGE_TAR="${BUILD_DIR}/image.tar"

if [[ -n "$PLATFORMS" ]] && [[ "$RUNTIME" == "docker" ]]; then
  info "Saving multi-platform image (buildx) for: $PLATFORMS"
  IFS=',' read -ra PLATS <<< "$PLATFORMS"
  # Build and export multi-platform with buildx
  # Requires the image to have been built with buildx --platform
  docker buildx imagetools inspect "$IMAGE_NAME" &>/dev/null || \
    warn "Image may not be multi-platform; exporting current host image"
  docker save "$IMAGE_NAME" -o "$IMAGE_TAR"
elif [[ -n "$PLATFORMS" ]] && [[ "$RUNTIME" == "podman" ]]; then
  info "Saving multi-platform manifest for: $PLATFORMS"
  podman save --multi-image-archive "$IMAGE_NAME" -o "$IMAGE_TAR"
else
  info "Saving image: $IMAGE_NAME"
  $RUNTIME save "$IMAGE_NAME" -o "$IMAGE_TAR"
fi
ok "Image saved: $(du -sh "$IMAGE_TAR" | cut -f1)"

# ── Compute digest ────────────────────────────────────────────────────────────
sha256sum "$IMAGE_TAR" > "${IMAGE_TAR}.sha256"
ok "Image digest: $(cat "${IMAGE_TAR}.sha256" | awk '{print $1}')"

# ── Copy wrapper scripts ──────────────────────────────────────────────────────
info "Copying wrapper scripts..."
cp -r "$ROOT_DIR"/* "$BUILD_DIR/" 2>/dev/null || true
# Overwrite the image tar reference
echo "IMAGE_TAR=./image.tar" > "${BUILD_DIR}/config/defaults.env"

# ── Copy extra includes ───────────────────────────────────────────────────────
for inc in "${EXTRA_INCLUDES[@]}"; do
  if [[ -e "$inc" ]]; then
    cp -r "$inc" "$BUILD_DIR/"
    info "Included: $inc"
  else
    warn "Include path not found, skipping: $inc"
  fi
done

# ── Write bundle manifest ─────────────────────────────────────────────────────
cat > "${BUILD_DIR}/MANIFEST.json" <<MANIFEST
{
  "bundle_name": "${BUNDLE_NAME}",
  "created_at": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "image": "${IMAGE_NAME}",
  "platforms": "${PLATFORMS:-"$(uname -m)"}",
  "image_sha256": "$(cat "${IMAGE_TAR}.sha256" | awk '{print $1}')",
  "wrapper_version": "1.0.0",
  "compress": "${COMPRESS}"
}
MANIFEST

# ── Write quick-start README ──────────────────────────────────────────────────
cat > "${BUILD_DIR}/QUICKSTART.txt" <<QS
Air-Gap Bundle: ${BUNDLE_NAME}
Image: ${IMAGE_NAME}
Created: $(date -u)

QUICK START
-----------
1. Transfer this bundle to the target host (USB, SCP, etc.)
2. Extract: tar -xzf ${BUNDLE_NAME}.tar.gz
3. Load image:  ./airgap-wrap.sh load --image-tar image.tar --image ${IMAGE_NAME}
4. Deploy:      ./airgap-wrap.sh deploy --image ${IMAGE_NAME} --port 8080:80

For Kubernetes:
  ./airgap-wrap.sh deploy --image ${IMAGE_NAME} --mode kubernetes --namespace myns

See README.md or run:  ./airgap-wrap.sh --help
QS

# ── Compress ──────────────────────────────────────────────────────────────────
OUT_DIR="$(pwd)"
cd "$(dirname "$BUILD_DIR")"
BUNDLE_BASE="$(basename "$BUILD_DIR")"

case "$COMPRESS" in
  gzip)
    OUT_FILE="${OUT_DIR}/${BUNDLE_NAME}.tar.gz"
    info "Compressing with gzip..."
    tar -czf "$OUT_FILE" -C "$(dirname "$BUILD_DIR")" "$BUNDLE_BASE"
    ;;
  zstd)
    OUT_FILE="${OUT_DIR}/${BUNDLE_NAME}.tar.zst"
    command -v zstd &>/dev/null || die "zstd not found — install it or use --compress gzip"
    info "Compressing with zstd..."
    tar -c -C "$(dirname "$BUILD_DIR")" "$BUNDLE_BASE" | zstd -T0 -o "$OUT_FILE"
    ;;
  none)
    OUT_FILE="${OUT_DIR}/${BUNDLE_NAME}.tar"
    info "Packaging (no compression)..."
    tar -cf "$OUT_FILE" -C "$(dirname "$BUILD_DIR")" "$BUNDLE_BASE"
    ;;
  *)
    die "Unknown compression: $COMPRESS"
    ;;
esac

# ── Bundle digest ─────────────────────────────────────────────────────────────
sha256sum "$OUT_FILE" > "${OUT_FILE%.tar*}.sha256"
ok "Bundle: $OUT_FILE  ($(du -sh "$OUT_FILE" | cut -f1))"
ok "Digest: ${OUT_FILE%.tar*}.sha256"

# ── GPG Sign ──────────────────────────────────────────────────────────────────
if [[ "$SIGN" == "true" ]]; then
  [[ -z "${GPG_KEY_ID:-}" ]] && die "GPG_KEY_ID env var required for signing"
  command -v gpg &>/dev/null || die "gpg not found"
  info "Signing bundle with key: $GPG_KEY_ID"
  gpg --default-key "$GPG_KEY_ID" --detach-sign --armor "$OUT_FILE"
  ok "Signature: ${OUT_FILE}.asc"
fi

echo ""
ok "Bundle created successfully!"
echo -e "  ${BOLD}File:${RESET}   $OUT_FILE"
echo -e "  ${BOLD}Digest:${RESET} $(cat "${OUT_FILE%.tar*}.sha256" | awk '{print $1}')"
