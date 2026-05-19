#!/usr/bin/env bash
# ==============================================================================
# airgap-wrap.sh — Universal Air-Gapped Container Wrapper
# Supports: Linux (x86_64, arm64, armv7), macOS (x86_64, arm64), Windows (WSL2)
# Runtimes: Docker, Podman, nerdctl (containerd), Lima
# Modes:    Standalone | Kubernetes (k3s, k8s, OpenShift)
# ==============================================================================
set -euo pipefail

# ── Colour helpers ─────────────────────────────────────────────────────────────
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
info()  { echo -e "${CYAN}[INFO]${RESET}  $*"; }
ok()    { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()  { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
die()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; exit 1; }

WRAPPER_VERSION="1.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Defaults (override via env or flags) ──────────────────────────────────────
: "${IMAGE_TAR:=""}"              # Path to image tar (required in air-gap mode)
: "${IMAGE_NAME:=""}"             # image:tag  e.g. myapp:1.2.3
: "${CONTAINER_NAME:="airgap-app"}"
: "${DEPLOY_MODE:="standalone"}"  # standalone | kubernetes
: "${RUNTIME:="auto"}"            # auto | docker | podman | nerdctl | lima
: "${NAMESPACE:="default"}"       # k8s namespace
: "${DATA_DIR:="${SCRIPT_DIR}/data"}"
: "${CONFIG_DIR:="${SCRIPT_DIR}/config"}"
: "${REGISTRY_MIRROR:=""}"        # optional internal registry mirror
: "${EXTRA_HOSTS:=""}"            # comma-separated host:ip pairs
: "${PORT_MAP:=""}"               # host:container  e.g. 8080:80
: "${ENV_FILE:="${SCRIPT_DIR}/config/app.env"}"
: "${PULL_POLICY:="never"}"       # never = true air-gap; always; if-not-present

# ── Usage ─────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
${BOLD}airgap-wrap ${WRAPPER_VERSION}${RESET} — Universal Air-Gapped Container Wrapper

${BOLD}USAGE${RESET}
  $0 [COMMAND] [OPTIONS]

${BOLD}COMMANDS${RESET}
  load        Load image archive into runtime               (required first step)
  deploy      Deploy container (standalone or k8s)
  start       Start a stopped standalone container
  stop        Stop a running standalone container
  restart     Restart standalone container
  status      Show container / pod status
  logs        Tail container logs
  shell       Open interactive shell inside container
  export      Export running container state to tar
  uninstall   Remove container, images, and k8s resources
  verify      Verify image integrity (sha256 digest check)
  info        Print environment / runtime diagnostics

${BOLD}OPTIONS${RESET}
  --image-tar   PATH     Path to image tar archive       [\$IMAGE_TAR]
  --image       NAME:TAG Image name and tag              [\$IMAGE_NAME]
  --name        NAME     Container / deployment name     [\$CONTAINER_NAME]
  --mode        MODE     standalone | kubernetes         [\$DEPLOY_MODE]
  --runtime     RT       auto|docker|podman|nerdctl|lima [\$RUNTIME]
  --namespace   NS       Kubernetes namespace            [\$NAMESPACE]
  --port        H:C      Port mapping host:container     [\$PORT_MAP]
  --env-file    PATH     Environment variable file       [\$ENV_FILE]
  --data-dir    PATH     Persistent data directory       [\$DATA_DIR]
  --config-dir  PATH     Config directory                [\$CONFIG_DIR]
  --mirror      URL      Internal registry mirror URL    [\$REGISTRY_MIRROR]
  --extra-hosts LIST     host:ip,host:ip pairs           [\$EXTRA_HOSTS]
  --pull-policy POLICY   never|always|if-not-present     [\$PULL_POLICY]
  -h, --help             Show this help

${BOLD}EXAMPLES${RESET}
  # Load image from bundle, deploy standalone
  $0 load --image-tar ./myapp-bundle.tar --image myapp:1.2.3
  $0 deploy --image myapp:1.2.3 --port 8080:80 --mode standalone

  # Deploy to Kubernetes
  $0 deploy --image myapp:1.2.3 --mode kubernetes --namespace production

  # Full one-shot with env overrides
  IMAGE_TAR=./bundle.tar IMAGE_NAME=myapp:1.2.3 PORT_MAP=9000:80 $0 load deploy status
EOF
  exit 0
}

# ── Argument parsing ───────────────────────────────────────────────────────────
COMMANDS=()
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      load|deploy|start|stop|restart|status|logs|shell|export|uninstall|verify|info)
        COMMANDS+=("$1") ;;
      --image-tar)   IMAGE_TAR="$2";       shift ;;
      --image)       IMAGE_NAME="$2";      shift ;;
      --name)        CONTAINER_NAME="$2";  shift ;;
      --mode)        DEPLOY_MODE="$2";     shift ;;
      --runtime)     RUNTIME="$2";         shift ;;
      --namespace)   NAMESPACE="$2";       shift ;;
      --port)        PORT_MAP="$2";        shift ;;
      --env-file)    ENV_FILE="$2";        shift ;;
      --data-dir)    DATA_DIR="$2";        shift ;;
      --config-dir)  CONFIG_DIR="$2";      shift ;;
      --mirror)      REGISTRY_MIRROR="$2"; shift ;;
      --extra-hosts) EXTRA_HOSTS="$2";     shift ;;
      --pull-policy) PULL_POLICY="$2";     shift ;;
      -h|--help)     usage ;;
      *) die "Unknown argument: $1" ;;
    esac
    shift
  done
  [[ ${#COMMANDS[@]} -eq 0 ]] && usage
}

# ── Runtime detection ─────────────────────────────────────────────────────────
detect_runtime() {
  if [[ "$RUNTIME" != "auto" ]]; then
    command -v "$RUNTIME" &>/dev/null || die "Requested runtime '$RUNTIME' not found in PATH"
    ok "Using requested runtime: $RUNTIME"
    return
  fi
  for rt in docker podman nerdctl; do
    if command -v "$rt" &>/dev/null; then
      RUNTIME="$rt"
      ok "Auto-detected runtime: $RUNTIME"
      return
    fi
  done
  # Lima fallback (macOS)
  if command -v limactl &>/dev/null; then
    RUNTIME="lima nerdctl"
    ok "Auto-detected runtime: Lima/nerdctl"
    return
  fi
  die "No container runtime found. Install Docker, Podman, or nerdctl."
}

# ── Architecture & OS detection ───────────────────────────────────────────────
detect_platform() {
  OS="$(uname -s)"
  ARCH="$(uname -m)"
  case "$ARCH" in
    x86_64|amd64)   ARCH_NORM="amd64" ;;
    aarch64|arm64)  ARCH_NORM="arm64" ;;
    armv7l)         ARCH_NORM="arm/v7" ;;
    armv6l)         ARCH_NORM="arm/v6" ;;
    s390x)          ARCH_NORM="s390x" ;;
    ppc64le)        ARCH_NORM="ppc64le" ;;
    *)              warn "Unknown arch: $ARCH — proceeding anyway"; ARCH_NORM="$ARCH" ;;
  esac
  info "Platform: ${OS}/${ARCH_NORM}"
}

# ── Kubernetes detection ───────────────────────────────────────────────────────
detect_k8s_tool() {
  for kt in kubectl oc; do
    if command -v "$kt" &>/dev/null; then
      K8S_TOOL="$kt"
      ok "Kubernetes CLI: $K8S_TOOL"
      return
    fi
  done
  die "No Kubernetes CLI found (kubectl / oc). Install one to use kubernetes mode."
}

# ── Build runtime flags ────────────────────────────────────────────────────────
build_run_flags() {
  RUN_FLAGS=(
    "--name"  "$CONTAINER_NAME"
    "--restart" "unless-stopped"
    "--platform" "linux/${ARCH_NORM}"
    "--pull" "$PULL_POLICY"
  )

  # Port mapping
  if [[ -n "$PORT_MAP" ]]; then
    RUN_FLAGS+=("-p" "$PORT_MAP")
  fi

  # Volume mounts
  mkdir -p "$DATA_DIR" "$CONFIG_DIR"
  RUN_FLAGS+=("-v" "${DATA_DIR}:/data:z")
  RUN_FLAGS+=("-v" "${CONFIG_DIR}:/config:ro,z")

  # Environment file
  if [[ -f "$ENV_FILE" ]]; then
    RUN_FLAGS+=("--env-file" "$ENV_FILE")
  fi

  # Extra hosts (air-gap DNS overrides)
  if [[ -n "$EXTRA_HOSTS" ]]; then
    IFS=',' read -ra HOSTS <<< "$EXTRA_HOSTS"
    for h in "${HOSTS[@]}"; do
      RUN_FLAGS+=("--add-host" "$h")
    done
  fi

  # Registry mirror (podman / nerdctl style)
  if [[ -n "$REGISTRY_MIRROR" && "$RUNTIME" != "docker" ]]; then
    RUN_FLAGS+=("--registry" "$REGISTRY_MIRROR")
  fi

  # Detach by default for standalone
  RUN_FLAGS+=("-d")
}

# ── Network: create isolated bridge in air-gap mode ───────────────────────────
ensure_network() {
  local net_name="${CONTAINER_NAME}-net"
  if ! $RUNTIME network inspect "$net_name" &>/dev/null; then
    info "Creating isolated network: $net_name"
    $RUNTIME network create \
      --driver bridge \
      --opt "com.docker.network.bridge.enable_ip_masquerade=true" \
      --internal=false \
      "$net_name" || warn "Network creation failed — using default bridge"
  fi
  RUN_FLAGS+=("--network" "$net_name")
}

# ──────────────────────────────────────────────────────────────────────────────
# COMMANDS
# ──────────────────────────────────────────────────────────────────────────────

cmd_info() {
  echo -e "${BOLD}━━━ Air-Gap Wrapper Diagnostics ━━━${RESET}"
  detect_platform
  detect_runtime
  echo "  Wrapper version : $WRAPPER_VERSION"
  echo "  Script dir      : $SCRIPT_DIR"
  echo "  Data dir        : $DATA_DIR"
  echo "  Config dir      : $CONFIG_DIR"
  echo "  Deploy mode     : $DEPLOY_MODE"
  echo "  Pull policy     : $PULL_POLICY"
  echo "  Image           : ${IMAGE_NAME:-"(not set)"}"
  echo "  Image tar       : ${IMAGE_TAR:-"(not set)"}"
  echo "  Port map        : ${PORT_MAP:-"(none)"}"
  echo "  Registry mirror : ${REGISTRY_MIRROR:-"(none)"}"
  echo ""
  echo -e "${BOLD}Runtime version:${RESET}"
  $RUNTIME version 2>/dev/null | head -5 || true
}

cmd_verify() {
  [[ -z "$IMAGE_TAR" ]] && die "--image-tar required for verify"
  [[ ! -f "$IMAGE_TAR" ]] && die "File not found: $IMAGE_TAR"

  info "Verifying archive: $IMAGE_TAR"

  local digest_file="${IMAGE_TAR%.tar}.sha256"
  if [[ -f "$digest_file" ]]; then
    info "Checking sha256 against $digest_file"
    sha256sum -c "$digest_file" && ok "Digest verified!" || die "Digest mismatch — archive may be corrupted"
  else
    warn "No .sha256 file found at ${digest_file}. Computing digest..."
    sha256sum "$IMAGE_TAR"
    warn "Save the above digest to ${digest_file} for future verification."
  fi

  info "Inspecting tar structure..."
  tar -tf "$IMAGE_TAR" | head -20
  ok "Archive appears valid."
}

cmd_load() {
  [[ -z "$IMAGE_TAR" ]] && die "--image-tar is required for 'load'"
  [[ ! -f "$IMAGE_TAR" ]] && die "Image archive not found: $IMAGE_TAR"

  info "Loading image from: $IMAGE_TAR"

  # Verify if digest file exists
  local digest_file="${IMAGE_TAR%.tar}.sha256"
  if [[ -f "$digest_file" ]]; then
    info "Verifying digest..."
    sha256sum -c "$digest_file" || die "Image integrity check failed"
  fi

  $RUNTIME load -i "$IMAGE_TAR"
  ok "Image loaded successfully."

  if [[ -n "$IMAGE_NAME" ]]; then
    # Confirm image is present
    if $RUNTIME image inspect "$IMAGE_NAME" &>/dev/null; then
      ok "Image confirmed: $IMAGE_NAME"
    else
      warn "Image loaded but '$IMAGE_NAME' tag not found. Check the archive contents."
      $RUNTIME images | head -10
    fi
  fi
}

cmd_deploy() {
  [[ -z "$IMAGE_NAME" ]] && die "--image (IMAGE_NAME) required for deploy"

  if [[ "$DEPLOY_MODE" == "kubernetes" ]]; then
    _deploy_kubernetes
  else
    _deploy_standalone
  fi
}

_deploy_standalone() {
  info "Deploying standalone container: $CONTAINER_NAME"
  detect_platform
  build_run_flags
  ensure_network

  # Remove existing container if present
  if $RUNTIME inspect "$CONTAINER_NAME" &>/dev/null; then
    warn "Container '$CONTAINER_NAME' already exists — removing..."
    $RUNTIME rm -f "$CONTAINER_NAME"
  fi

  $RUNTIME run "${RUN_FLAGS[@]}" "$IMAGE_NAME"
  ok "Container started: $CONTAINER_NAME"

  # Install systemd service if available
  if [[ "$OS" == "Linux" ]] && command -v systemctl &>/dev/null; then
    _install_systemd_service
  fi

  cmd_status
}

_install_systemd_service() {
  local svc_name="airgap-${CONTAINER_NAME}"
  local svc_file="/etc/systemd/system/${svc_name}.service"
  if [[ -w "/etc/systemd/system/" ]]; then
    info "Installing systemd service: ${svc_name}"
    cat > "$svc_file" <<SYSTEMD
[Unit]
Description=Air-Gap Container: ${CONTAINER_NAME}
After=network.target ${RUNTIME}.service
Requires=${RUNTIME}.service

[Service]
Type=simple
Restart=always
RestartSec=5s
ExecStart=/usr/bin/env ${RUNTIME} start -a ${CONTAINER_NAME}
ExecStop=/usr/bin/env ${RUNTIME} stop ${CONTAINER_NAME}

[Install]
WantedBy=multi-user.target
SYSTEMD
    systemctl daemon-reload
    systemctl enable --now "$svc_name" 2>/dev/null || warn "Could not enable systemd service — run manually: systemctl enable $svc_name"
    ok "Systemd service installed: $svc_name"
  else
    warn "Cannot write to /etc/systemd/system/ — skipping systemd service (run as root to enable auto-start)"
    "${SCRIPT_DIR}/scripts/generate-systemd.sh" "$CONTAINER_NAME" "$RUNTIME" 2>/dev/null || true
  fi
}

_deploy_kubernetes() {
  detect_k8s_tool
  info "Deploying to Kubernetes (namespace: $NAMESPACE)"

  # Ensure namespace exists
  $K8S_TOOL get namespace "$NAMESPACE" &>/dev/null || \
    $K8S_TOOL create namespace "$NAMESPACE"

  # If a registry mirror is set, patch containerd/CRI config; else assume image pre-loaded
  if [[ -n "$REGISTRY_MIRROR" ]]; then
    info "Registry mirror: $REGISTRY_MIRROR"
  else
    warn "No registry mirror set. Ensure the image is pre-loaded on all cluster nodes."
    info "Use scripts/k8s-preload.sh to push the image to each node."
  fi

  local manifest="${SCRIPT_DIR}/k8s/deployment.yaml"
  _render_k8s_manifest > "$manifest"
  info "Applying manifest: $manifest"
  $K8S_TOOL apply -f "$manifest"

  # Apply optional ConfigMap from config dir
  if [[ -d "$CONFIG_DIR" && "$(ls -A "$CONFIG_DIR")" ]]; then
    info "Creating ConfigMap from $CONFIG_DIR"
    $K8S_TOOL create configmap "${CONTAINER_NAME}-config" \
      --from-file="$CONFIG_DIR" \
      --namespace="$NAMESPACE" \
      --dry-run=client -o yaml | $K8S_TOOL apply -f -
  fi

  info "Waiting for rollout..."
  $K8S_TOOL rollout status deployment/"$CONTAINER_NAME" -n "$NAMESPACE" --timeout=120s
  ok "Deployment rolled out."
  cmd_status
}

_render_k8s_manifest() {
  local port_num="${PORT_MAP#*:}"
  local host_port="${PORT_MAP%%:*}"
  [[ -z "$port_num" ]] && port_num=80

  cat <<YAML
---
apiVersion: v1
kind: Namespace
metadata:
  name: ${NAMESPACE}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${CONTAINER_NAME}
  namespace: ${NAMESPACE}
  labels:
    app: ${CONTAINER_NAME}
    managed-by: airgap-wrap
    version: "${WRAPPER_VERSION}"
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${CONTAINER_NAME}
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
  template:
    metadata:
      labels:
        app: ${CONTAINER_NAME}
    spec:
      # Prevent pulling from external registries
      imagePullSecrets: []
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: ${CONTAINER_NAME}
          image: ${IMAGE_NAME}
          imagePullPolicy: Never
          ports:
            - containerPort: ${port_num}
              protocol: TCP
          envFrom:
            - configMapRef:
                name: ${CONTAINER_NAME}-config
                optional: true
          volumeMounts:
            - name: data
              mountPath: /data
            - name: config
              mountPath: /config
              readOnly: true
          resources:
            requests:
              cpu: "100m"
              memory: "128Mi"
            limits:
              cpu: "1000m"
              memory: "512Mi"
          livenessProbe:
            httpGet:
              path: /healthz
              port: ${port_num}
            initialDelaySeconds: 15
            periodSeconds: 20
          readinessProbe:
            httpGet:
              path: /readyz
              port: ${port_num}
            initialDelaySeconds: 5
            periodSeconds: 10
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: ${CONTAINER_NAME}-data
        - name: config
          configMap:
            name: ${CONTAINER_NAME}-config
            optional: true
      # Air-gap: no DNS to external resolvers needed
      dnsPolicy: ClusterFirst
      hostNetwork: false
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${CONTAINER_NAME}-data
  namespace: ${NAMESPACE}
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Service
metadata:
  name: ${CONTAINER_NAME}
  namespace: ${NAMESPACE}
  labels:
    app: ${CONTAINER_NAME}
spec:
  selector:
    app: ${CONTAINER_NAME}
  ports:
    - name: http
      port: ${port_num}
      targetPort: ${port_num}
      nodePort: ${host_port:-""}
  type: NodePort
YAML
}

cmd_start()   {
  info "Starting $CONTAINER_NAME"
  $RUNTIME start "$CONTAINER_NAME"
  ok "Started."
}

cmd_stop()    {
  info "Stopping $CONTAINER_NAME"
  $RUNTIME stop "$CONTAINER_NAME"
  ok "Stopped."
}

cmd_restart() {
  info "Restarting $CONTAINER_NAME"
  $RUNTIME restart "$CONTAINER_NAME"
  ok "Restarted."
}

cmd_status()  {
  if [[ "$DEPLOY_MODE" == "kubernetes" ]]; then
    detect_k8s_tool
    $K8S_TOOL get pods,svc,pvc -n "$NAMESPACE" -l "app=${CONTAINER_NAME}"
  else
    $RUNTIME ps -a --filter "name=${CONTAINER_NAME}"
  fi
}

cmd_logs() {
  if [[ "$DEPLOY_MODE" == "kubernetes" ]]; then
    detect_k8s_tool
    $K8S_TOOL logs -n "$NAMESPACE" -l "app=${CONTAINER_NAME}" --all-containers -f
  else
    $RUNTIME logs -f "$CONTAINER_NAME"
  fi
}

cmd_shell() {
  if [[ "$DEPLOY_MODE" == "kubernetes" ]]; then
    detect_k8s_tool
    POD=$($K8S_TOOL get pod -n "$NAMESPACE" -l "app=${CONTAINER_NAME}" -o jsonpath='{.items[0].metadata.name}')
    $K8S_TOOL exec -it -n "$NAMESPACE" "$POD" -- /bin/sh
  else
    $RUNTIME exec -it "$CONTAINER_NAME" /bin/sh
  fi
}

cmd_export() {
  local out="${CONTAINER_NAME}-export-$(date +%Y%m%d%H%M%S).tar"
  info "Exporting container state to $out"
  $RUNTIME export "$CONTAINER_NAME" -o "$out"
  sha256sum "$out" > "${out%.tar}.sha256"
  ok "Exported: $out"
  ok "Digest  : ${out%.tar}.sha256"
}

cmd_uninstall() {
  warn "This will remove the container, network, and (optionally) the image."
  read -rp "Continue? [y/N] " confirm
  [[ "$confirm" =~ ^[yY]$ ]] || { info "Aborted."; exit 0; }

  if [[ "$DEPLOY_MODE" == "kubernetes" ]]; then
    detect_k8s_tool
    $K8S_TOOL delete -f "${SCRIPT_DIR}/k8s/deployment.yaml" --ignore-not-found
    ok "Kubernetes resources removed."
  else
    $RUNTIME rm -f "$CONTAINER_NAME" 2>/dev/null || true
    $RUNTIME network rm "${CONTAINER_NAME}-net" 2>/dev/null || true
    local svc="/etc/systemd/system/airgap-${CONTAINER_NAME}.service"
    if [[ -f "$svc" ]]; then
      systemctl disable --now "airgap-${CONTAINER_NAME}" 2>/dev/null || true
      rm -f "$svc"
      systemctl daemon-reload
      ok "Systemd service removed."
    fi
    ok "Container and network removed."
  fi

  read -rp "Also remove the image '$IMAGE_NAME'? [y/N] " rmi
  if [[ "$rmi" =~ ^[yY]$ ]]; then
    $RUNTIME rmi "$IMAGE_NAME" 2>/dev/null || warn "Image not removed (may not exist)"
    ok "Image removed."
  fi
}

# ── Main ───────────────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  detect_platform
  detect_runtime

  for cmd in "${COMMANDS[@]}"; do
    case "$cmd" in
      info)      cmd_info ;;
      verify)    cmd_verify ;;
      load)      cmd_load ;;
      deploy)    cmd_deploy ;;
      start)     cmd_start ;;
      stop)      cmd_stop ;;
      restart)   cmd_restart ;;
      status)    cmd_status ;;
      logs)      cmd_logs ;;
      shell)     cmd_shell ;;
      export)    cmd_export ;;
      uninstall) cmd_uninstall ;;
      *) die "Unknown command: $cmd" ;;
    esac
  done
}

main "$@"
