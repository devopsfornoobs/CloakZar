#!/usr/bin/env bash
# ==============================================================================
# k8s-preload.sh — Push air-gapped image to every node in a Kubernetes cluster
#
# Strategy: SCP the image tar to each node, then import it into the node's
# container runtime (containerd/crio/docker) directly — no registry needed.
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
info() { echo -e "${CYAN}[INFO]${RESET}  $*"; }
ok()   { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
die()  { echo -e "${RED}[ERROR]${RESET} $*" >&2; exit 1; }

usage() {
  cat <<EOF
${BOLD}k8s-preload.sh${RESET} — Load image onto all Kubernetes nodes (air-gap)

USAGE
  $0 --image-tar PATH --image NAME:TAG [OPTIONS]

OPTIONS
  --image-tar  PATH      Local image archive               (required)
  --image      NAME:TAG  Image name and tag                (required)
  --nodes      LIST      Comma-separated node IPs/hostnames
                         Default: auto-detect via kubectl
  --user       USER      SSH user for nodes (default: root)
  --key        PATH      SSH private key (default: ~/.ssh/id_rsa)
  --runtime    RT        containerd|crio|docker (default: containerd)
  --namespace  NS        Namespace for k3s import (default: k8s.io)
  --parallel             Load all nodes in parallel (default: serial)
  --dry-run              Print commands without executing
  -h, --help

EXAMPLES
  # Auto-detect nodes and load
  $0 --image-tar ./myapp.tar --image myapp:1.0

  # Explicit nodes, parallel, non-root user
  $0 --image-tar ./myapp.tar --image myapp:1.0 \\
     --nodes 192.168.1.10,192.168.1.11 --user ubuntu --parallel
EOF
  exit 0
}

# ── Defaults ──────────────────────────────────────────────────────────────────
IMAGE_TAR=""
IMAGE_NAME=""
NODES=""
SSH_USER="root"
SSH_KEY="${HOME}/.ssh/id_rsa"
NODE_RUNTIME="containerd"
NAMESPACE="k8s.io"
PARALLEL=false
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image-tar)  IMAGE_TAR="$2";     shift ;;
    --image)      IMAGE_NAME="$2";    shift ;;
    --nodes)      NODES="$2";         shift ;;
    --user)       SSH_USER="$2";      shift ;;
    --key)        SSH_KEY="$2";       shift ;;
    --runtime)    NODE_RUNTIME="$2";  shift ;;
    --namespace)  NAMESPACE="$2";     shift ;;
    --parallel)   PARALLEL=true ;;
    --dry-run)    DRY_RUN=true ;;
    -h|--help)    usage ;;
    *) die "Unknown arg: $1" ;;
  esac
  shift
done

[[ -z "$IMAGE_TAR" ]]  && die "--image-tar required"
[[ -z "$IMAGE_NAME" ]] && die "--image required"
[[ -f "$IMAGE_TAR" ]]  || die "File not found: $IMAGE_TAR"

run() {
  if [[ "$DRY_RUN" == "true" ]]; then
    echo -e "${YELLOW}[DRY-RUN]${RESET} $*"
  else
    "$@"
  fi
}

# ── Get node list ─────────────────────────────────────────────────────────────
if [[ -z "$NODES" ]]; then
  command -v kubectl &>/dev/null || die "kubectl not found; provide --nodes manually"
  info "Auto-detecting nodes via kubectl..."
  NODES="$(kubectl get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}' | tr ' ' ',')"
  [[ -z "$NODES" ]] && die "No nodes found via kubectl"
  info "Detected nodes: $NODES"
fi

IFS=',' read -ra NODE_LIST <<< "$NODES"
REMOTE_TMP="/tmp/airgap-image-$$.tar"

# ── Import command per runtime ────────────────────────────────────────────────
import_cmd() {
  case "$NODE_RUNTIME" in
    containerd) echo "ctr -n ${NAMESPACE} images import ${REMOTE_TMP}" ;;
    crio)       echo "skopeo copy docker-archive:${REMOTE_TMP} containers-storage:${IMAGE_NAME}" ;;
    docker)     echo "docker load -i ${REMOTE_TMP}" ;;
    k3s)        echo "k3s ctr images import ${REMOTE_TMP}" ;;
    *)          die "Unknown node runtime: $NODE_RUNTIME" ;;
  esac
}

ssh_opts=(-o StrictHostKeyChecking=no -o BatchMode=yes)
[[ -f "$SSH_KEY" ]] && ssh_opts+=(-i "$SSH_KEY")

# ── Per-node logic ────────────────────────────────────────────────────────────
load_on_node() {
  local node="$1"
  info "[$node] Uploading image tar..."
  run scp "${ssh_opts[@]}" "$IMAGE_TAR" "${SSH_USER}@${node}:${REMOTE_TMP}"

  info "[$node] Importing into $NODE_RUNTIME..."
  local icmd
  icmd="$(import_cmd)"
  run ssh "${ssh_opts[@]}" "${SSH_USER}@${node}" "
    set -e
    ${icmd}
    rm -f ${REMOTE_TMP}
    echo '[OK] Import complete on \$(hostname)'
  "
  ok "[$node] Done."
}

# ── Verify digest ─────────────────────────────────────────────────────────────
digest_file="${IMAGE_TAR%.tar}.sha256"
if [[ -f "$digest_file" ]]; then
  info "Verifying local archive digest..."
  sha256sum -c "$digest_file" || die "Digest mismatch"
  ok "Digest verified."
fi

# ── Load across nodes ─────────────────────────────────────────────────────────
if [[ "$PARALLEL" == "true" ]]; then
  info "Loading on ${#NODE_LIST[@]} nodes in parallel..."
  pids=()
  for node in "${NODE_LIST[@]}"; do
    load_on_node "$node" &
    pids+=($!)
  done
  failed=0
  for pid in "${pids[@]}"; do
    wait "$pid" || { warn "A node failed (pid $pid)"; ((failed++)); }
  done
  [[ $failed -gt 0 ]] && die "$failed node(s) failed to load image."
else
  info "Loading on ${#NODE_LIST[@]} nodes serially..."
  for node in "${NODE_LIST[@]}"; do
    load_on_node "$node"
  done
fi

ok "Image '$IMAGE_NAME' loaded on all nodes."
echo ""
info "Verify with:"
echo "  kubectl get nodes -o wide"
echo "  ssh ${SSH_USER}@<node> 'ctr -n ${NAMESPACE} images ls | grep ${IMAGE_NAME%%:*}'"
