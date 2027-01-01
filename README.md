# Lots Release (`kesokaj/lots-release`)

Public installation manifests, pinned container digests, public signing keys, and operational scripts for deploying **Lots** on any Kubernetes `v1.37+` cluster with zero cloud registry prerequisites.

## Quick Start

```shell
git clone https://github.com/kesokaj/lots-release.git
cd lots-release
cp config.env.example config.env
# Edit config.env: PORTAL_DOMAIN, BROKER_DOMAIN, ADMIN_EMAILS, OAUTH_CLIENT_ID, OAUTH_CLIENT_SECRET
make k8s-install-cp
make install-session-image SESSION_IMAGE_FLAGS="--image <REF_OR_TAR>"
make status
```

1. **Install the control plane (`make k8s-install-cp`):** Deploys Portal, PostgreSQL 18, SeaweedFS S3, in-cluster HTTPS Zot, Caddy + `oauth2-proxy`, five sandbox gateways, `kube-gateway`, `lots-updater`, and LGTM observability using the pinned `@sha256:` digests in `images.env` and public verification keys in `update-bundle-jwks.json`.
2. **Populate golden session images (`make install-session-image`):** Pushes `session-base:vN` (and optional custom or addon images) into in-cluster CP Zot (`zot.lots.svc.cluster.local:5000/golden/*`) and updates `SESSION_IMAGE` on the control plane. In a public `lots-release` clone (which does not include private sandbox Dockerfiles), pass `SESSION_IMAGE_FLAGS="--image <REF_OR_TAR>"` with a prebuilt container reference or OCI/docker-save tarball, or import an external OCI image in **Admin -> Golden images -> Import into Zot**. Building `session-base:vN` or addons directly from source Dockerfiles runs from the private `kesokaj/lots` repository.
3. **Adopt microVM broker clusters:** Open **Admin -> Kubernetes -> Adopt cluster** in the Portal UI, apply the single-use `kubectl apply -f https://<PORTAL_DOMAIN>/adopt/<token>.yaml` manifest on any Kubernetes `v1.37+` `/dev/kvm` broker cluster, and click **Install and setup**.

## Prerequisites

- **Kubernetes `v1.37+`:** Hard prerequisite for GA `certificates.k8s.io/v1` `PodCertificateRequest` and `ClusterTrustBundle` (works on K3s, `kubeadm`, or managed Kubernetes).
- **Broker worker nodes:** Linux kernel `>= 6.8` and `/dev/kvm` for Vanilla Agent Substrate `v1.1.0` Cloud Hypervisor microVMs.
- **Workstation tools:** `bash` 4.4 or later, GNU `make` 3.82 or later (`gmake` on macOS), `kubectl`, `docker`, `python3`, `openssl`, `envsubst`, `jq`, and `curl`.
- **DNS and OIDC:** `PORTAL_DOMAIN` (`lots.example.com`), DNS-only (unproxied TCP/TLS passthrough) `BROKER_DOMAIN` (`brokers.lots.example.com`) for TLS 1.3 mTLS, `*.app.<PORTAL_DOMAIN>`, and any HTTPS OIDC issuer (`OIDC_ISSUER_URL`, defaulting to Google OAuth).

## Container Registries

| Registry | Default | Contents | Auth |
|---|---|---|---|
| Public GHCR | `ghcr.io/kesokaj/lots-release` | 14 platform images (`portal`, gateways, `lots-updater`, `lots-agent`, `kube-gateway`, `taskd`, `lots-runner-volume`, etc.) + signed `bundle:stable` | Anonymous public pull by default; override `IMAGE_REGISTRY` + `IMAGE_PULL_*` for a private mirror |
| In-cluster Zot | `zot.lots.svc.cluster.local:5000/golden` | `golden/*` session runtime images (`session-base:vN`, optional addon volumes, custom golden images) + user/task builds | Populated via `make install-session-image SESSION_IMAGE_FLAGS="--image <REF_OR_TAR>"` or **Admin -> Golden images**; served to owned brokers via `/v2/zot/golden/*` |

## Operator Targets

Run `make help` for the full target list. Common lifecycle commands:

- `make k8s-install-cp` (`PLATFORM_FLAGS="--ingress-external-ip <IP>"` when exposing Caddy without a cloud `LoadBalancer`)
- `make install-session-image SESSION_IMAGE_FLAGS="--image <REF_OR_TAR>"` (push prebuilt golden session image or OCI tarball into in-cluster CP Zot)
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
- [Golden Image Guide](docs/GUIDE-golden-images.md) — Building, pushing, importing, warming, and promoting `golden/*` session images in CP Zot.
- [Platform Stack Versions](docs/versions.md) — Locked upstream versions, configuration precedence, and digest verification.
- [FAQ](docs/faq.md) — Security boundaries, limits, and troubleshooting.
