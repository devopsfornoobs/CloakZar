
# Air-Gap Container Wrapper — Cloakzar

A **universal, runtime-agnostic wrapper** for deploying containerised applications in fully air-gapped environments — no internet access required at any stage after bundling.

---

## UI — Control Panel

Cloakzar ships with a self-contained web dashboard (`ui/index.html`) for generating and managing all deployment commands without touching the CLI directly.

**Open it by simply double-clicking `ui/index.html`** in any browser — no server, no build step, no internet.

### Dashboard sections

| Section | What it does |
|---|---|
| **Dashboard** | Live summary of configured image, runtime, deploy mode, and activity log |
| **Bundle** | Form builder for `scripts/bundle.sh` — compression, platforms, GPG signing |
| **Deploy** | 4-step wizard: Image → Target → Network & Env → Review & copy commands |
| **Manage** | One-click command generator for start / stop / restart / logs / shell / export / uninstall |
| **K8s Preload** | Build the `scripts/k8s-preload.sh` invocation — nodes, SSH key, runtime, parallel flag |
| **Network Policy** | Visual Kubernetes NetworkPolicy configurator — toggle egress rules, copy rendered YAML |
| **Verify** | Generates `sha256sum` check and `airgap-wrap.sh verify` command |
| **Settings** | Configure wrapper path, scripts path, and global defaults |

Every command panel has syntax-highlighted output and a **copy** button. All state is kept in-memory; nothing is sent anywhere.

```
ui/
└── index.html    ← Open in any browser — zero dependencies
```

---

## Features

| Capability | Details |
|---|---|
| **OS support** | Linux, macOS, Windows (WSL2) |
| **Architectures** | x86_64, arm64, armv7, s390x, ppc64le |
| **Runtimes** | Docker, Podman, nerdctl (containerd), Lima |
| **Deploy modes** | Standalone (single host) or Kubernetes (k3s, upstream k8s, OpenShift) |
| **Auto-start** | Systemd service installed automatically on Linux |
| **Image integrity** | SHA-256 verification before every load |
| **Bundle signing** | Optional GPG signing of bundles |
| **True air-gap** | `--pull-policy never` prevents any external pull attempt |
| **Network isolation** | Isolated bridge network (standalone) or NetworkPolicy (k8s) |

---

## Directory Layout

```
airgap-wrapper/
├── airgap-wrap.sh          ← Main entry point
├── ui/
│   └── index.html          ← Web control panel (open in any browser)
├── scripts/
│   ├── bundle.sh           ← Create a portable deployment bundle
│   ├── k8s-preload.sh      ← Push image to every cluster node via SSH
│   └── generate-systemd.sh ← Generate systemd unit (root or rootless)
├── k8s/
│   ├── values.yaml         ← Kubernetes tuning (replicas, resources, probes…)
│   ├── network-policy.yaml ← Air-gap NetworkPolicy manifest
│   └── deployment.yaml     ← Auto-generated at deploy time
├── config/
│   └── app.env             ← Application environment variables
└── data/                   ← Persistent volume (bind-mounted into container)
```

---

## Workflow

### 1. On the internet-connected build machine

```bash
# Pull & export your image
docker pull myapp:1.2.3
./scripts/bundle.sh --image myapp:1.2.3 --compress zstd

# Optionally sign it
GPG_KEY_ID=ABCD1234 ./scripts/bundle.sh --image myapp:1.2.3 --sign

# Multi-platform bundle (needs buildx)
./scripts/bundle.sh --image myapp:1.2.3 --platforms linux/amd64,linux/arm64
```

This produces:
- `myapp-1.2.3-airgap-<timestamp>.tar.zst`
- `myapp-1.2.3-airgap-<timestamp>.sha256`
- `myapp-1.2.3-airgap-<timestamp>.tar.zst.asc` (if signed)

### 2. Transfer to the air-gapped environment

Use USB, SCP over a one-way data diode, or any approved transfer method.

### 3. On the target host

```bash
# Extract
tar -xf myapp-1.2.3-airgap-<timestamp>.tar.zst

# Verify integrity
./airgap-wrap.sh verify --image-tar image.tar

# Load image into runtime
./airgap-wrap.sh load --image-tar image.tar --image myapp:1.2.3

# Deploy standalone
./airgap-wrap.sh deploy \
  --image myapp:1.2.3 \
  --name myapp \
  --port 8080:80 \
  --mode standalone

# Check status
./airgap-wrap.sh status
./airgap-wrap.sh logs
```

---

## Kubernetes Deployment

### Option A — Single-node / k3s (image on master only)

```bash
./airgap-wrap.sh load --image-tar image.tar --image myapp:1.2.3
./airgap-wrap.sh deploy --image myapp:1.2.3 --mode kubernetes --namespace prod
```

### Option B — Multi-node cluster (push to all nodes first)

```bash
# Auto-detect nodes via kubectl, push image to each over SSH
./scripts/k8s-preload.sh \
  --image-tar image.tar \
  --image myapp:1.2.3 \
  --user ubuntu \
  --key ~/.ssh/cluster-key \
  --runtime containerd \
  --parallel

# Then deploy
./airgap-wrap.sh deploy --image myapp:1.2.3 --mode kubernetes --namespace prod
```

### Generated Kubernetes Resources

- `Namespace`
- `Deployment` (imagePullPolicy: Never)
- `Service` (NodePort by default)
- `PersistentVolumeClaim`
- `ConfigMap` (from `./config/`)

Apply the NetworkPolicy for true isolation:
```bash
kubectl apply -f k8s/network-policy.yaml
```

---

## All Commands

```
load        Load image archive into runtime
deploy      Deploy container (standalone or kubernetes)
start       Start a stopped container
stop        Stop a running container
restart     Restart container
status      Show container/pod status
logs        Tail logs
shell       Open interactive shell
export      Export container state to tar + digest
uninstall   Remove all deployed resources
verify      Verify image archive integrity
info        Print diagnostics (runtime, platform, config)
```

---

## Environment Variables

All CLI flags can be set via environment variables:

| Env Var | Default | Description |
|---|---|---|
| `IMAGE_TAR` | — | Path to image archive |
| `IMAGE_NAME` | — | `image:tag` |
| `CONTAINER_NAME` | `airgap-app` | Container/deployment name |
| `DEPLOY_MODE` | `standalone` | `standalone` or `kubernetes` |
| `RUNTIME` | `auto` | `docker`, `podman`, `nerdctl`, `lima` |
| `NAMESPACE` | `default` | Kubernetes namespace |
| `PORT_MAP` | — | `host:container` port mapping |
| `ENV_FILE` | `config/app.env` | Environment variable file |
| `DATA_DIR` | `./data` | Persistent data directory |
| `CONFIG_DIR` | `./config` | Config directory |
| `REGISTRY_MIRROR` | — | Internal registry mirror URL |
| `EXTRA_HOSTS` | — | `host:ip,host:ip` DNS overrides |
| `PULL_POLICY` | `never` | `never`, `always`, `if-not-present` |

---

## Security Notes

- **`imagePullPolicy: Never`** is set on all Kubernetes workloads — the cluster will fail fast rather than attempt an external pull.
- The standalone runtime uses `--pull never` (Docker/Podman/nerdctl syntax).
- Containers run as **non-root** with a **read-only root filesystem** and **all capabilities dropped**.
- A dedicated **bridge network** is created per deployment (standalone) or a **NetworkPolicy** is applied (Kubernetes).
- **SHA-256 digests** are computed for every image archive and bundle. Verify before loading.
- For highest assurance, sign bundles with GPG (`--sign`) and verify signatures on the target host before extraction.

---

## Compatibility Matrix

| Runtime | Standalone | K8s Preload | Notes |
|---|---|---|---|
| Docker | ✅ | ✅ | `docker save/load` |
| Podman | ✅ | ✅ | rootless supported |
| nerdctl | ✅ | ✅ | `ctr import` on node |
| Lima | ✅ | — | macOS only |
| k3s | — | ✅ | `k3s ctr images import` |
| OpenShift | — | ✅ | use `oc` instead of `kubectl` |
