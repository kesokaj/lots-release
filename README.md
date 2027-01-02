# Lots Release (`kesokaj/lots-release`)

Public installation manifests, pinned container digests, public signing keys, `docker/Dockerfile.addons`, and operational scripts for deploying **Lots** on any Kubernetes `v1.37+` cluster with zero cloud registry prerequisites.

## Quick Start

```shell
git clone https://github.com/kesokaj/lots-release.git
cd lots-release
cp config.env.example config.env
# Edit config.env: PORTAL_DOMAIN, BROKER_DOMAIN, ADMIN_EMAILS, OAUTH_CLIENT_ID, OAUTH_CLIENT_SECRET
make k8s-install-cp
make status
```

1. **Install the control plane and seed Zot (`make k8s-install-cp`):** Deploys Portal, PostgreSQL 18, SeaweedFS S3, in-cluster HTTPS Zot, Caddy + `oauth2-proxy`, five sandbox gateways, `kube-gateway`, `lots-updater` (`lots-cp`), BuildKit (`lots-builders`), Grafana LGTM (`grafana`), and OpenTelemetry (`otel-system`, `otel-logs`) using the pinned `@sha256:` digests in `images.env` and public verification keys in `update-bundle-jwks.json`. Every Lots-deployed Kubernetes resource carries `lots.dev/managed-by: lots` and `lots.dev/control-plane: https://<PORTAL_DOMAIN>` annotations. On first install, it automatically mirrors `session-base:v10` from public GHCR (`SESSION_BASE_UPSTREAM_IMAGE`) into in-cluster CP Zot via zero-Docker Python and builds/pushes `docker/Dockerfile.addons` (Chrome, `claude`, and `agy`) by default (opt out with `PLATFORM_FLAGS="--no-addons"` or `INSTALL_SESSION_ADDONS=0`).
2. **Add local proprietary addons from a Docker workstation (headless CP hosts):** If `make k8s-install-cp` runs on a baremetal control-plane VM without local `docker`, it still seeds `golden/session-base:v10` into CP Zot and prints a warning with the exact workstation command. Run `make install-session-addons` from a Linux `x86_64` or Apple Silicon macOS workstation with `docker` and `kubectl` access to build `docker/Dockerfile.addons` natively (zero QEMU) and push both read-only addon layers into CP Zot.
3. **Build custom golden images (`make build-golden-image`):** Extend `FROM ghcr.io/kesokaj/lots-release/session-base:v10` in a custom `Dockerfile` and run `make build-golden-image GOLDEN_IMAGE_FLAGS="--dockerfile ./Dockerfile --repo golden/my-team --tag v1"` to build locally and push into CP Zot, or import an external OCI image in **Admin -> Golden images -> Import into Zot**.
4. **Adopt microVM broker clusters:** Open **Admin -> Kubernetes -> Adopt cluster** in the Portal UI, apply the single-use `kubectl apply -f https://<PORTAL_DOMAIN>/adopt/<token>.yaml` manifest on any Kubernetes `v1.37+` `/dev/kvm` broker cluster, and click **Install and setup**.

## Prerequisites

- **Kubernetes `v1.37+`:** Hard prerequisite for GA `certificates.k8s.io/v1` `PodCertificateRequest` and `ClusterTrustBundle` (works on K3s, `kubeadm`, or managed Kubernetes).
- **Broker worker nodes:** Linux kernel `>= 6.8` and `/dev/kvm` for Vanilla Agent Substrate `v1.1.0` Cloud Hypervisor microVMs.
- **Workstation tools:** `bash` 4.4 or later, GNU `make` 3.82 or later (`gmake` on macOS), `kubectl`, `python3`, `openssl`, `envsubst`, `jq`, and `curl`. Local `docker` is optional on the control-plane host (required only when building `docker/Dockerfile.addons` or custom golden images).
- **DNS and OIDC:** `PORTAL_DOMAIN` (`lots.example.com`), DNS-only (unproxied TCP/TLS passthrough) `BROKER_DOMAIN` (`brokers.lots.example.com`) for TLS 1.3 mTLS, `*.app.<PORTAL_DOMAIN>`, and any HTTPS OIDC issuer (`OIDC_ISSUER_URL`, defaulting to Google OAuth).

## Container Registries

| Registry | Default | Contents | Auth |
|---|---|---|---|
| Public GHCR | `ghcr.io/kesokaj/lots-release` | 14 platform images (`portal`, gateways, `lots-updater`, `lots-agent`, `kube-gateway`, `taskd`, `lots-runner-volume`, and `lots-cri-cred-provider`), redistributable OSS `session-base:v10`, and signed `bundle:stable` | Anonymous public pull by default; override `IMAGE_REGISTRY` + `IMAGE_PULL_*` for a private mirror |
| In-cluster Zot | `zot.lots-cp.svc.cluster.local:5000/golden` | Primary runtime registry: `golden/session-base:v10` (seeded automatically from GHCR), locally built `golden/session-addons-{chrome,agents}:v10`, custom golden images, and user/task builds | Seeded by `make k8s-install-cp`, `make install-session-image`, `make install-session-addons`, `make build-golden-image`, or **Admin -> Golden images**; served to owned brokers via `/v2/zot/golden/*` |

## Operator Targets

Run `make help` for the full target list. Common lifecycle commands:

- `make k8s-install-cp` (installs the control plane and automatically seeds CP Zot `golden/session-base:v10` + local addons; pass `PLATFORM_FLAGS="--ingress-external-ip <IP>"` without a cloud `LoadBalancer` or `PLATFORM_FLAGS="--no-addons"` to skip addons)
- `make install-session-image` (re-seed `golden/session-base:v10` from GHCR via zero-Docker Python + build/push local addons into CP Zot; pass `SESSION_IMAGE_FLAGS="--no-addons"` or `--image <REF_OR_TAR>`)
- `make install-session-addons` (build `docker/Dockerfile.addons` locally and push read-only Chrome + `claude`/`agy` addon layers into CP Zot)
- `make build-golden-image GOLDEN_IMAGE_FLAGS="--dockerfile ./Dockerfile --repo golden/<name> --tag v1"` (build a custom `FROM ghcr.io/kesokaj/lots-release/session-base:v10` image and push into CP Zot)
- `make status` (control-plane pods, URLs, and registered brokers)
- `make backup-drill` (PostgreSQL restore drill; pass `DRILL=seaweedfs-backup` or `DRILL=seaweedfs-verify` for SeaweedFS drills)
- `make stack-install` (combined single-cluster control plane + colocated broker)

> [!CAUTION]
> `make stack-uninstall` removes all registered brokers, control-plane workloads, and local platform state from the active cluster.

```shell
make stack-uninstall
```

## Documentation

- [What is Lots](docs/what-is-lots.md) — Sandbox isolation, three session modes, and platform controls.
- [Deploy Guide](docs/deploy.md) — Control-plane installation, broker adoption, HA, upgrades, and backup drills.
- [Golden Image Guide](docs/GUIDE-golden-images.md) — Automatic Zot seeding, local addon builds, custom golden Dockerfiles, importing, warming, and promoting `golden/*` session images.
- [Platform Stack Versions](docs/versions.md) — Locked upstream versions, configuration precedence, and digest verification.
- [FAQ](docs/faq.md) — Security boundaries, limits, and troubleshooting.
