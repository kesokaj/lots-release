# Deploy Lots

Deploy Lots into any Kubernetes `v1.37+` cluster (`K3s`, `kubeadm`, or managed Kubernetes) using the single **"Install in Kubernetes"** mode (`ADR-020`). Install the control plane once via `make k8s-install-cp`, then adopt remote or colocated microVM broker clusters via one Rancher-style `kubectl apply` command with zero open inbound ports on brokers.

Lots deploys directly with pure Kustomize manifests under `k8s/` (zero Helm charts, zero Terraform modules, and zero GitHub Actions workflows).

## Prerequisites

Install these required command-line tools before building or deploying Lots to any Kubernetes cluster.

*   **Shell and build tools:** `bash` 4.4 or later, `make` 3.82 or later, `go`, and `git`.
*   **Container and cluster tools:** `docker` (24.0 or later) and `kubectl`.
*   **Utilities and optional cloud CLI:** `openssl`, `python3`, `curl`, `envsubst`, `zstd`, `jq`, `npm`, and (optional, for GCP Vertex AI) `gcloud`.
*   **Registry credential hashing:** `htpasswd` (`apache2-utils` on Ubuntu/Debian) or `python3-bcrypt` for generating in-cluster Zot `htpasswd` credentials.
*   **Cluster requirements for microVM brokers:** Kubernetes `v1.37+` (`certificates.k8s.io/v1` GA `PodCertificateRequest` and `ClusterTrustBundle`), Linux kernel `6.8` or later (Ubuntu 24.04 LTS) for Agent Substrate OverlayFS `lowerdir+`, a `NetworkPolicy`-capable CNI (such as Cilium), and `/dev/kvm` on worker nodes. Generic Linux and cluster prerequisites live under `k8s/prereqs/`.

## Registry Layout and Optional GCP Setup (`ADR-022`, `ADR-023`, `ADR-025`, `ADR-036`, `ADR-039`, `ADR-040`)

Core Lots requires zero cloud or registry credentials (`ADR-039`, `ADR-040`). Public GHCR (`ghcr.io/kesokaj/lots-release`) serves the 14 platform images, redistributable OSS `session-base:v10`, and signed `bundle:stable` artifacts anonymously, while in-cluster HTTPS Zot (`zot.lots-cp.svc.cluster.local:5000/golden/*`) stays the primary runtime registry hosting seeded `golden/session-base:v10`, locally built proprietary addons, custom golden images, and sandbox builds. GCP is strictly optional (only for optional Google OIDC, Vertex AI Model Garden, or additive GCP observability).

| Registry | Config / Default | Tag Policy | Contents | Access |
|---|---|---|---|---|
| Public GHCR | `IMAGE_REGISTRY` (`ghcr.io/kesokaj/lots-release`) | Mutable `bundle:<channel>`, `:<shortsha>@sha256:` platform images, immutable `session-base:vN@sha256:` | 14 platform images (including `taskd` and `lots-runner-volume`), redistributable OSS `session-base:v10` (`SESSION_BASE_UPSTREAM_IMAGE`), and signed `bundle:stable` | Anonymous public pull; linked strictly to public `kesokaj/lots-release`. Override `IMAGE_REGISTRY` + `IMAGE_PULL_*` for a private mirror |
| In-cluster Zot | `SESSION_IMAGE_REGISTRY` (`zot.lots-cp.svc.cluster.local:5000/golden`) + SeaweedFS `lots-images` (HTTPS) | Immutable sequential `vN` (`^v[1-9][0-9]*$`) + `htpasswd` RBAC | Primary runtime registry: `golden/session-base:v10`, locally built `golden/session-addons-{chrome,agents}:v10`, custom golden images, and sandbox builds | Auto-seeded by `make k8s-install-cp`, updated via `make install-session-image`, `make install-session-addons`, `make build-golden-image`, or **Admin -> Golden images -> Import into Zot**; owned brokers pull via `/v2/zot/golden/*` |

Use `session-base` for new golden image builds (not `runtime`). Legacy `session:vN` images remain readable for pinned workspaces, and the `sessionkey` KDF label stays unchanged (`ADR-023`, `ADR-036`). Portal removed **Admin -> Golden images** `Upload tarball` and ships a generic OCI v2 **Runtime Registry** browser (`GET /api/admin/golden/registry`) plus admin-only **Import into Zot** (`ADR-024`, `ADR-039`).

### Optional GCP Vertex AI Setup

Skip this section unless you enable Vertex AI Model Garden (`PROJECT_ID` + `GCP_CREDENTIALS_FILE`). Every `gcloud` call passes `--project="${PROJECT_ID}"` so your global CLI default stays untouched.

| # | Optional Item | Requirement (when using optional GCP features) |
|---|---|---|
| 1 | One GCP project | Holds optional Google OIDC and Vertex AI in one `PROJECT_ID` |
| 2 | Google OIDC | OAuth 2.0 Web Client in `PROJECT_ID` (or any HTTPS `OIDC_ISSUER_URL`) |
| 3 | Vertex AI Model Garden | `lots-model-gateway` service account with `roles/aiplatform.user` |
| 4 | DNS anywhere | `PORTAL_DOMAIN`, DNS-only `BROKER_DOMAIN`, and `*.app.<PORTAL_DOMAIN>` at any DNS provider |

1. Set your target project and enable Vertex AI (and optionally Cloud Billing public SKU catalog pricing):

```shell
export PROJECT_ID="<PROJECT_ID>"
gcloud services enable aiplatform.googleapis.com --project="${PROJECT_ID}"

# Optional: enable public SKU pricing sync in model-gateway
gcloud services enable cloudbilling.googleapis.com --project="${PROJECT_ID}"
```

2. Create `lots-model-gateway` and grant `roles/aiplatform.user` for Vertex AI Model Garden. On baremetal or `--no-service-account` control-plane hosts, mint a `0600` JSON key at `~/.lots/model-gateway-key.json` (never copy this key to brokers) and set `GCP_CREDENTIALS_FILE=/home/<user>/.lots/model-gateway-key.json` in `config.env`. Whenever `PROJECT_ID` is set, `install-cp` and `install-portal` fail closed if `GCP_CREDENTIALS_FILE` is unset, symlinked, unreadable, or not valid service account JSON (`BUG-076`, `ADR-038`) unless you explicitly pass `--allow-no-gcp-credentials` or `ALLOW_NO_GCP_CREDENTIALS=1`:

```shell
gcloud iam service-accounts create lots-model-gateway \
  --project="${PROJECT_ID}" \
  --display-name="Lots Model Gateway Vertex AI runtime"

gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --project="${PROJECT_ID}" \
  --member="serviceAccount:lots-model-gateway@${PROJECT_ID}.iam.gserviceaccount.com" \
  --role="roles/aiplatform.user"

# Required on baremetal / --no-service-account CP hosts (set GCP_CREDENTIALS_FILE in config.env)
mkdir -p ~/.lots
(umask 077 && gcloud iam service-accounts keys create ~/.lots/model-gateway-key.json \
  --project="${PROJECT_ID}" \
  --iam-account="lots-model-gateway@${PROJECT_ID}.iam.gserviceaccount.com")
chmod 0600 ~/.lots/model-gateway-key.json
```

### OIDC and DNS-Anywhere Setup

Complete identity and DNS wiring before running `make k8s-install-cp`.

*   **OIDC Web Client:** Configure any HTTPS OIDC issuer (`OIDC_ISSUER_URL`, defaulting to Google OAuth `https://accounts.google.com`) with redirect URI `https://lots.example.com/oauth2/callback` (replace with `PORTAL_DOMAIN`). Store `OAUTH_CLIENT_ID` and `OAUTH_CLIENT_SECRET` in `config.env`.
*   **DNS anywhere:** Host DNS at any provider. Point `A` records for `PORTAL_DOMAIN` (`lots.example.com`), `BROKER_DOMAIN` (`brokers.lots.example.com`), and `*.app.<PORTAL_DOMAIN>` to your ingress IP.
*   **Unproxied `BROKER_DOMAIN`:** Keep `BROKER_DOMAIN` DNS-only (unproxied) so Caddy terminates TLS 1.3 mTLS directly.
*   **Token-free wildcard TLS:** Set `CADDY_DNS_PROVIDER=on_demand` to issue HTTP-01 certificates with stock Caddy and no DNS API token.

## Configuration Setup

Lots uses three environment files with strict precedence: `CLI > config.env > stack.env > versions.env`.

1. Copy the instance template to your gitignored `config.env` file:

```shell
cp config.env.example config.env
```

2. Edit `config.env` to set `PORTAL_DOMAIN` (for example `lots.example.com`), `BROKER_DOMAIN` (DNS-only, for example `brokers.lots.example.com`), `ADMIN_EMAILS` (non-removable bootstrap `Super Admin` emails per `ADR-024`), and OIDC credentials (`OAUTH_CLIENT_ID`, `OAUTH_CLIENT_SECRET`, and optional `OIDC_ISSUER_URL`, defaulting to `https://accounts.google.com`). Leave `IMAGE_REGISTRY` and `SESSION_IMAGE_REGISTRY` blank to use public GHCR (`ghcr.io/kesokaj/lots-release`) and in-cluster CP Zot (`zot.lots-cp.svc.cluster.local:5000/golden`). Set `PROJECT_ID` only when enabling optional Vertex AI Model Garden or additive GCP observability.
3. Keep all secret keys and credential-file paths strictly inside `config.env` (`0600`, gitignored; never copy to remote brokers). These are `COOKIE_SECRET`, `OAUTH_CLIENT_SECRET`, `IMAGE_PULL_PASSWORD`, `CLOUDFLARE_API_TOKEN`, `KUBE_GATEWAY_TOKEN`, `LOTS_UPDATER_TOKEN`, `UPDATE_BUNDLE_SIGNING_KEY_FILE`, `GHCR_TOKEN`, and `GCP_CREDENTIALS_FILE`. Leave `COOKIE_SECRET` blank because `scripts/platform.sh` auto-generates Portal `cookie_secret` and `oauth2-proxy` `oauth_cookie_secret` under `${LOTS_STATE_DIR}/secrets/`. On baremetal or `--no-service-account` CP hosts with `PROJECT_ID` set, set `GCP_CREDENTIALS_FILE=/home/<user>/.lots/model-gateway-key.json` (`0600`, or unquoted `~/.lots/model-gateway-key.json`) so `install-cp` mounts `Secret/model-gateway-gcp-adc` (`ADR-038`).
4. By default (`ADR-039`, `ADR-042`), `IMAGE_REGISTRY` resolves to `ghcr.io/kesokaj/lots-release` and `SESSION_IMAGE_REGISTRY` resolves to `zot.lots-cp.svc.cluster.local:5000/golden` (never derived from `PROJECT_ID`). `scripts/platform.sh` writes `IMAGE_REGISTRY`, `SESSION_IMAGE_REGISTRY`, and `PORTAL_DOMAIN` into `ConfigMap/portal-settings` for `Deployment/portal` and `Deployment/lots-updater`. Leave `IMAGE_PULL_*` unset for anonymous public GHCR pulls; Portal treats a missing default `OCI_REGISTRY_DOCKER_CONFIG_FILE` (`/var/run/secrets/lots-registry-pull/.dockerconfigjson`) as anonymous public OCI mode while failing closed on unreadable or malformed files. When overriding `IMAGE_REGISTRY` to a private mirror, set `IMAGE_PULL_USERNAME` and `IMAGE_PULL_SECRET_FILE` (or `IMAGE_PULL_PASSWORD`) to mount optional `Secret/lots-registry-pull`. For custom cross-origin OCI registries, configure `OCI_ALLOWED_REALM_HOSTS` (`<origin>=<realm>` bindings or exact lowercase DNS hostnames; no wildcards) and `OCI_ALLOWED_BLOB_REDIRECT_HOSTS` (exact hostnames or narrow `*.<domain>` patterns; broad multi-tenant cloud/CDN wildcards and 2-label public suffixes are rejected).
5. Leave `OAUTH_ALLOWED_EMAILS` and `OAUTH_ALLOWED_DOMAINS` optional. Bootstrap `Super Admin` accounts in `ADMIN_EMAILS` manage users, domains, `Admin`s, `Super Admin`s, and groups live in **Admin -> Access** and **Admin -> Groups** (existing dynamic `admin` rows stay `Admin` after migration `000026`).
6. Add models and pricing overrides live in **Admin -> Model Gateway** because Model Gateway starts with an empty mutable catalog (`models: {}`) and syncs Google Cloud Billing SKU `C7E2-9256-1C43` daily when `cloudbilling.googleapis.com` is enabled (falling back cleanly to built-in list rates otherwise).
7. Verify the AEAD Key-Encryption-Key (KEK) Secret `lots-user-secrets-kek` (AES-256-GCM, mounted `0440` to Portal, Model Gateway, `cred-provider`, and `git-gateway`). Back up `Secret/broker-ca-key`, `Secret/lots-cp-pki-ca`, and your offline `UPDATE_BUNDLE_SIGNING_KEY_FILE` off-cluster for disaster recovery (`zot-broker-ca` and offline `zot-ca.key` were removed in `ADR-028`).
8. Signed OCI auto-update (`ADR-025`, `ADR-039`) reads `UPDATE_BUNDLE_JWKS_FILE` (falling back automatically to `$ROOT/update-bundle-jwks.json` in `kesokaj/lots-release`). Release publishers in private `kesokaj/lots` generate a dedicated ES256 keypair and set `UPDATE_BUNDLE_SIGNING_KEY_FILE` and `UPDATE_BUNDLE_JWKS_FILE` in `config.env` (see [Signed OCI Auto-Update and Broker Upgrades](#signed-oci-auto-update-and-broker-upgrades-adr-025-adr-039)).

> [!WARNING]
> Setting `SESSION_BUDGET_USD=0` leaves the hard per-session spending limit disabled by default (the $10 soft alert stays active). Before granting access to untrusted or large user groups, set a non-zero budget in `config.env`, **Admin -> Settings**, or **Admin -> Groups**, and enable GCP Billing alerts.

Runtime state and generated local secrets reside in `LOTS_STATE_DIR` (default `~/.lots`).

### Binary Download Checksum Pins

`versions.env` pins immutable SHA-256 digests for external binary downloads on both `amd64` and `arm64` Linux hosts.

*   **Go toolchain (`GO_*`):** `GO_VERSION` and `GO_LINUX_AMD64_SHA256` pin the Go tarball installed in `sandboxes/coding-agents/Dockerfile` (checked by `tests/versions_test.go`). `GO_LINUX_ARM64_SHA256` stays pinned for `arm64` release schema parity in `scripts/lib/versions.py`, `tests/config_test.go`, and `tests/versions_test.go`.
*   **Kata Containers (`KATA_*`):** `KATA_VERSION`, `KATA_LINUX_AMD64_SHA256`, `KATA_LINUX_ARM64_SHA256`, `KATA_SUBSTRATE_LINUX_AMD64_SHA256`, and `KATA_SUBSTRATE_LINUX_ARM64_SHA256` pin the microVM guest assets (`kata-static` for `virtiofsd` and `kata-static-substrate` for `vmlinux` + `rootfs.img`) staged by `scripts/platform.sh`.
*   **Cloud Hypervisor (`CLOUD_HYPERVISOR_*`):** `CLOUD_HYPERVISOR_VERSION`, `CLOUD_HYPERVISOR_LINUX_AMD64_SHA256`, and `CLOUD_HYPERVISOR_LINUX_ARM64_SHA256` pin the VMM binary staged by `scripts/platform.sh`.
*   **Bundled `ate-setup` in `lots-agent`:** `apps/lots-agent/Dockerfile` clones `github.com/agent-substrate/substrate` at pinned `SUBSTRATE_COMMIT` (`v1.1.0` GA), verifies `git rev-parse HEAD` unconditionally at build time, bundles `go.mod` + `manifests/` under `/etc/lots-agent/substrate` (optional `ATE_SETUP_SHA256` build arg adds a per-arch binary pin), records the compiled binary SHA-256 at `/etc/lots-agent/ate-setup.sha256`, and verifies it fail-closed at runtime before `--mode=install-job` runs.
*   **Fail-closed verification:** Downloads abort before extraction when an upstream tarball or binary fails SHA-256 verification or disagrees with pinned versions.

### User Vault Storage

Lots stores encrypted user Vault credentials in SeaweedFS bucket `user-vault` (`VAULT_BUCKET=user-vault` on Portal and `git-gateway`; `S3_BUCKET=user-vault` on `cred-provider`). Model Gateway encrypts hot-swappable GCP credentials with `LOTS_USER_SECRETS_KEK_FILE` (`CredsAAD = "lots:mg-creds:v1"`) and persists them in `portal-postgres` (`mg_credentials`, accessed exclusively via the `model_gateway_app` role; zero PVCs, `ADR-016`).

*   **Immutable bucket & objects:** `user-vault` is protected and immutable against bucket deletion, object mutation, and raw Portal object download (`apps/portal/internal/server/storage.go`, `apps/portal/internal/server/storage_admin.go`).
*   **Fail-closed enforcement:** `DELETE /api/admin/storage/buckets/user-vault` and `GET`, `PUT`, and `DELETE` on `/api/admin/storage/object` for `bucket=user-vault` return `403` (`immutable-system-bucket`), even with `X-Lots-Confirm-Protected: true`, while bucket and object metadata listing remains allowed.
*   **Retired home sync (`D18`):** Cross-session persistent home-archive sync is retired. Sessions keep per-session `/workspace/.home` snapshots and encrypted Vault credentials.

## Step 1: Install the Lots Control Plane in Kubernetes (`ADR-020`, `ADR-021`, `ADR-038`)

Install the Lots Control Plane into any Kubernetes cluster (`K3s`, `kubeadm`, or managed Kubernetes). Under `ADR-038` and `ADR-042`, baremetal mode is the default and workloads partition across four namespace pillars: Lots (`lots-cp`, `lots-builders`), Grafana LGTM (`grafana`), and OpenTelemetry (`otel-system`, `otel-logs` labeled `lots.dev/component=cp-otel`), with every Lots-deployed resource annotated `lots.dev/managed-by: lots` and `lots.dev/control-plane: https://<PORTAL_DOMAIN>`. `make k8s-install-cp` always installs Portal (HPA `2..8`), `lots-updater` (`1x`, zero ingress, `ADR-025`), `kube-gateway` (`2x`, default `KUBE_ACCESS_CP_MODE=admin` scoped strictly to `Super Admin`), single central PostgreSQL 18 (`ADR-019`), SeaweedFS S3, in-cluster HTTPS Zot, Caddy + `oauth2-proxy`, Model/Git/Build/SSH gateways, `cred-provider`, and the local LGTM observability stack. Control plane assumes node ownership (`lots.dev/ingress=true`, TCP `80`/`443`/`2222`, default `StorageClass`) while allowing unrelated workloads in separate namespaces; `install-cp` runs a non-blocking `check_cp_node_ownership_advisory` preflight warning on StorageClass, ingress label, or port conflicts.

1. Ensure your target cluster has a default `StorageClass` (apply `k8s/prereqs/local-path-provisioner.yaml.tmpl` on bare-metal or VM clusters) and a `NetworkPolicy`-capable CNI.
2. Point DNS `A` records for `PORTAL_DOMAIN`, `BROKER_DOMAIN`, and `*.app.<PORTAL_DOMAIN>` (or `*.<APP_DOMAIN>`) at your ingress IP. Set `BROKER_DOMAIN` to **DNS-only (unproxied TCP passthrough)** so Caddy terminates TLS 1.3 mTLS directly.
3. When installing from public `kesokaj/lots-release`, skip building — `make k8s-install-cp` reads the committed pinned GHCR digests in `$ROOT/images.env`, `scripts/ARCHIVE_COMMIT`, and `$ROOT/update-bundle-jwks.json` directly. When building from private `kesokaj/lots`, run `scripts/platform.sh build` to build and push the 14 platform images (`--skip-session`) plus signed `bundle:stable`:

```shell
scripts/platform.sh build [--skip-session] [--session-tag vN] [--force-session-tag] \
  [--no-push] [--skip-login] [--short-sha <hex>] \
  [--publish-channel stable|canary] [--requires-installer|--no-requires-installer] \
  [--seq N] [--notes "<text>"]
```

*   **Platform images (`IMAGE_REGISTRY`):** The 14 platform images (including `lots-updater`, `taskd`, and `lots-runner-volume`) push to `IMAGE_REGISTRY` (default `ghcr.io/kesokaj/lots-release`) tagged `:<shortsha>` and record `@sha256:` digests in `${LOTS_STATE_DIR}/images.env`. Builds attach `--label org.opencontainers.image.source=https://github.com/kesokaj/lots-release` when targeting `ghcr.io/kesokaj/lots-release` (rejecting private `kesokaj/lots`).
*   **Upgrading across the `ADR-042` 4-pillar namespace cutover:** Because `ADR-042` partitions namespaces (`lots` -> `lots-cp` + `grafana` + `otel-system`/`otel-logs`; broker namespaces -> `lots-broker-gateway`, `lots-taskd`, `lots-sessions`), updates CP PKI `nameConstraints` (`.lots-cp.svc`), SPIFFE IDs (`spiffe://cp.lots.local/ns/lots-cp/sa/*`), and internal FQDNs (`zot.lots-cp.svc.cluster.local:5000`), publish the cutover bundle with `--requires-installer`, publish a fresh `session-base:vN` + 14 platform images, and perform a clean CP + broker reinstall (`lots-agent` uninstall performs best-effort cleanup of legacy `lots`, `lots-logs`, `broker-gateway`, `taskd`, `agent-sessions`, `lots-tasks`, and `ax-system` namespaces and RBAC).
*   **Golden `session-base` and local addons (`ADR-040`):** `make k8s-install-cp` automatically seeds `golden/session-base:v10` into CP Zot from `SESSION_BASE_UPSTREAM_IMAGE` via pure-Python OCI streaming (zero Docker) and builds/pushes local proprietary Chrome + `claude`/`agy` addons from `Dockerfile.addons` by default (opt out via `--no-addons` or `INSTALL_SESSION_ADDONS=0`; `--skip-session-seed` skips all seeding). On a Docker-less control-plane host, `session-base:v10` still seeds cleanly and `install-cp` prints `make install-session-addons` to run from a workstation with Docker. Extend `FROM ghcr.io/kesokaj/lots-release/session-base:v10` with `make build-golden-image` (see [Golden Image Guide](GUIDE-golden-images.md)).
*   **No baked project ID:** Builds omit `GOOGLE_CLOUD_PROJECT` so `session-base:vN` stays portable across environments. Portal injects `GOOGLE_CLOUD_PROJECT` per session at runtime only when configured.
*   **Immutable `vN` guard:** `--session-tag vN` checks the remote manifest and refuses to overwrite a different digest without `--force-session-tag`. Advance broken builds to `vN+1`.
*   **Platform-only rebuilds:** `--skip-session` builds strictly the 14 platform images and preserves any existing `@sha256:`-pinned `SESSION_IMAGE`.
*   **Baremetal / `git archive` build flags:** On a `--no-service-account` `x86_64` build VM fed via `git archive` (no `.git` directory), pass `--no-push --short-sha <hex>` (or `LOTS_BUILD_SHORT_SHA=<hex>`) to build and tag images locally without registry login or overwriting `${LOTS_STATE_DIR}/images.env` (`--no-push` implies `--skip-login`). Pass `--skip-login` for a full rebuild and push against a pre-authenticated short-lived `DOCKER_CONFIG` (run `docker logout` and remove the temporary `DOCKER_CONFIG` afterward so `~/.docker/config.json` keeps `auths` as `{}`). None of `--no-push`, `--skip-login`, or `--short-sha` / `LOTS_BUILD_SHORT_SHA` can be combined with `--publish-channel` (release bundle publishing requires isolated transient registry auth and a real git `HEAD`).
*   **Apple Silicon cross-builds:** The 12 Go Dockerfiles (plus Portal's `web` stage and `lots-agent` `ate-setup`) use `FROM --platform=$BUILDPLATFORM` with `TARGETOS`/`TARGETARCH`. This avoids QEMU Go `1.27` `modindex` panics while keeping `-trimpath -ldflags="-s -w"`. Build `linux/amd64` `session-base` natively on an `x86_64` Linux host or VM.
*   **Transient GHCR auth:** For `ghcr.io` pushes, `scripts/platform.sh build` reads `GHCR_TOKEN` (falling back to `GITHUB_TOKEN` or `gh auth token`), pipes it via stdin into an isolated temp `DOCKER_CONFIG`, and runs a `docker logout ghcr.io` trap on exit so `~/.docker/config.json` keeps `auths` as `{}`.

4. Install the control plane into `CP_CONTEXT`. Always-on Caddy + `oauth2-proxy`, local LGTM, and automatic idempotent CP Zot seeding (`golden/session-base:v10` via zero-Docker Python + local `Dockerfile.addons` when `docker` is present) run by default (`--with-ingress` and `--with-observability` remain accepted as no-op aliases; pass `--with-gcp-observability` for additive GCP OTLP export; pass `--no-addons` or `INSTALL_SESSION_ADDONS=0` to skip addons). When `PROJECT_ID` is set without `GCP_CREDENTIALS_FILE`, pass `--allow-no-gcp-credentials` (or `ALLOW_NO_GCP_CREDENTIALS=1`) only on GCE VM metadata, Workload Identity, or intentional offline clusters:

```shell
# Install control plane + auto-seed CP Zot golden/session-base:v10 and local addons
make k8s-install-cp

# If the CP host has no local Docker, run addons later from a workstation with kubectl + docker
make install-session-addons

# Optional: build a custom golden Dockerfile (FROM ghcr.io/kesokaj/lots-release/session-base:v10)
make build-golden-image GOLDEN_IMAGE_FLAGS="--dockerfile ./Dockerfile --repo golden/team-dev --tag v1"
```

5. If your cluster has no cloud `LoadBalancer` controller, label the ingress node `lots.dev/ingress=true` and pass `--ingress-external-ip`. The atomic `k8s/control-plane/patches/caddy-ingress-pinned` (default) and `k8s/control-plane/patches/caddy-cloudflare-pinned` (Cloudflare DNS-01) overlays pin Caddy during apply (`BUG-049`). `ssh-gateway-ingress-node-pin.yaml` pins `ssh-gateway` to that node, matching `externalTrafficPolicy: Local` on both Services.
   *   **1:1 VPC NAT VMs:** Pass the VM internal NIC IP so Cilium matches incoming packets.
   *   **Private `--no-address` VMs behind a Regional External Passthrough NLB (`hacks/gcp-cp-k3s/`):** Pass the reserved NLB IP (`--ingress-external-ip <NLB_IP>`) so Cilium matches L4 TCP passthrough packets (`80`, `443`, `2222`, `9443`). After `make k8s-install-cp`, read `svc/caddy`'s allocated `spec.healthCheckNodePort` and update the regional HTTP `/healthz` health check and firewall rule (restricted to GCP health-check source ranges `35.191.0.0/16` and `130.211.0.0/22`, narrowed from `tcp:30000-32767` to `tcp:${HC_PORT}`):

```shell
kubectl --context <CP_CONTEXT> label node <INGRESS_NODE> lots.dev/ingress=true
make k8s-install-cp PLATFORM_FLAGS="--ingress-external-ip <INGRESS_OR_NLB_IP>"

# For Regional External Passthrough NLB: read Caddy's allocated healthCheckNodePort
HC_PORT="$(kubectl --context <CP_CONTEXT> -n lots-cp get svc caddy -o jsonpath='{.spec.healthCheckNodePort}')"
echo "Update NLB regional HTTP health check (/healthz) to port ${HC_PORT}"
```

   On multi-node Control Plane clusters, label one non-ingress node `lots.dev/cp-role=core` and another `lots.dev/cp-role=observability` so soft pod affinity spreads `portal-postgres`/`seaweedfs`/`zot` and `loki`/`mimir`/`tempo`/`grafana` across nodes.

6. Control Plane remote `kubectl` access (`ADR-021`, `ADR-038`): Base `Deployment/kube-gateway` manifests stay least-privilege (`automountServiceAccountToken: false`, `ENABLE_CONTROL_PLANE_ACCESS=false`), while `make k8s-install-cp` applies `k8s/control-plane/patches/kube-gateway-cp-admin` by default (`KUBE_ACCESS_CP_MODE=admin`, scoped strictly to `Super Admin` in Portal; regular `Admin` remains restricted to broker `view` only). Override to read-only (`--with-cp-kube-access=view`, `lots:k8s-readonly`, zero CP Secret reads) or disable CP kubeconfig access completely (`--with-cp-kube-access=disabled`):

> [!WARNING]
> Default `KUBE_ACCESS_CP_MODE=admin` grants `kube-gateway` `impersonate` rights for `lots:k8s-admin` (`ClusterRole/cluster-admin`) on the Control Plane cluster (including Secrets in `lots-cp` and foreign namespaces on shared CP clusters), gated strictly to `Super Admin` accounts in Portal with fail-closed SSE revocation. Pass `--with-cp-kube-access=view` or `--with-cp-kube-access=disabled` if you do not want CP `cluster-admin` equivalence on `kube-gateway`.

```shell
# Optional restriction overrides (default is admin, super_admin-only)
make k8s-install-cp PLATFORM_FLAGS="--with-cp-kube-access=view"
make k8s-install-cp PLATFORM_FLAGS="--with-cp-kube-access=disabled"
```

*   **Precedence on re-runs:** `install-cp` resolves CP access as `--with-cp-kube-access=<mode>` > `KUBE_ACCESS_CP_MODE` in CLI env/`config.env` > `admin`. Standalone `scripts/platform.sh install-portal` preserves live `ConfigMap/portal-settings` (`KUBE_ACCESS_CP_MODE` and `KUBE_ACCESS_MAX_TTL_SECONDS`, keeping legacy pre-`ADR-021` clusters that omit `KUBE_ACCESS_CP_MODE` fail-closed at `disabled`) and prints a warning when env/`config.env` differs; re-run `install-cp` to switch modes or update the TTL cap.
*   **CP `kube-apiserver` egress (`kube-gateway-cp-apiserver`):** When `view` or `admin` is enabled, `k8s/control-plane/patches/kube-gateway-cp-view/network-policy.yaml` allows `kube-gateway` egress on TCP `443` and `6443` without an `ipBlock` (`0.0.0.0/0`), matching `portal-control-plane` so `kubernetes.default.svc` post-DNAT traffic works across K3s, `kubeadm`, and managed Kubernetes. Hardened clusters can patch an explicit `ipBlock` CIDR restricting TCP `443`/`6443` to their control-plane API server VIP or node IPs.

### K3s `v1.37` + Cilium Bootstrap

Use K3s `v1.37.4+k3s1` on 1-node, 2-node (`1 server + 1 agent`), or 3-node embedded-etcd HA clusters to run the Lots control plane, Vanilla Agent Substrate `v1.1.0`, standalone `apps/taskd`, and Cloud Hypervisor microVMs natively without a host containerd override or `kubeadm` fallback. On 2-node clusters, run 1 K3s `server` plus 1 K3s `agent` to avoid 2-node embedded-etcd quorum deadlock. In Kubernetes `1.37+`, `PodCertificateRequest` and `ClusterTrustBundle` are GA `v1` (`Default: true`), so K3s needs no feature-gate or `runtime-config` flags on server or agent nodes.

1. Apply host prerequisites (`k8s/prereqs/udev-kvm.rules`, `modules-k8s.conf`, `sysctl-k8s.conf`) on Ubuntu 24.04 (`kernel >= 6.8`). Broker nodes need nested virtualization enabled and `/dev/kvm` mode `0666`; GCP `e2-standard-4` CP nodes use `pd-ssd` (`--no-enable-nested-virtualization`), and **`c4-standard-16` Intel broker nodes** (recommended for On-Demand/CUD; **`n4-standard-16`** for Spot or `64 GiB` RAM density; both preferred over AMD `n4d` due to GCP nested-VMX `enable_shadow_vmcs=Y`/`vpid=Y`/`vnmi=Y` vs. `kvm_amd` `vls=0`/`vgif=0`/`avic=N`, with `c4` adding Titanium IPU offload for `230 ms` `MEMORY` UI ready and `11.4 ms` `fsync`; default `SNAPSHOT_FIDELITY=MEMORY` ahead of `ROOTFS` — see `docs/broker-cpu-and-snapshot-fidelity.md`) use `hyperdisk-balanced` (`--no-address --no-service-account --no-scopes`, zero inbound firewall rules).
2. Download the K3s `v1.37.4+k3s1` binary and verify its SHA-256 checksum on every node before installing `/usr/local/bin/k3s` (see `hacks/gcp-cp-k3s/03-bootstrap-k3s-cilium.sh` for the complete static systemd unit reference):

```shell
K3S_VER="v1.37.4+k3s1"
K3S_SHA256="ad6b0a993104a25431e33689048daa021c446e0dbe084da22ab3efe4cea65107"
tmp_dir="$(mktemp -d)"
(
  trap 'rm -f "${tmp_dir}/k3s" && rmdir "${tmp_dir}" 2>/dev/null || true' EXIT
  curl -fsSLo "${tmp_dir}/k3s" "https://github.com/k3s-io/k3s/releases/download/${K3S_VER//+/%2B}/k3s"
  printf '%s  %s\n' "${K3S_SHA256}" "${tmp_dir}/k3s" | sha256sum -c -
  sudo install -m 0755 "${tmp_dir}/k3s" /usr/local/bin/k3s
)
for link in kubectl crictl ctr; do sudo ln -sf /usr/local/bin/k3s "/usr/local/bin/${link}"; done
```

3. Start K3s `server` with Cilium CNI replacement (`--flannel-backend=none --disable-network-policy --disable-kube-proxy --disable=traefik --disable=servicelb --disable=local-storage --cluster-cidr=10.244.0.0/16 --service-cidr=10.96.0.0/12`). Pin `--node-name="$(hostname -f)"` on every node so FQDN node names stay consistent across Cilium and Kubernetes labels:
   *   **3-server embedded-etcd HA Control Plane (recommended):** Start node 1 with `--cluster-init --node-name="$(hostname -f)" --node-ip="<CP1_INTERNAL_IP>"`, copy `/var/lib/rancher/k3s/server/node-token` to `/etc/rancher/k3s/join-token` (`0600`) on nodes 2 and 3, then start nodes 2 and 3 as `k3s server --server="https://<CP1_INTERNAL_IP>:6443" --token-file=/etc/rancher/k3s/join-token --node-name="$(hostname -f)" --node-ip="<NODE_INTERNAL_IP>"` with the same Cilium replacement flags above.
   *   **1-node or 2-node cluster:** Start node 1 as `k3s server --node-name="$(hostname -f)" --node-ip="<SERVER_INTERNAL_IP>"` (without `--cluster-init`, keeping the same Cilium replacement flags above), and join an optional second node as `k3s agent --server="https://<SERVER_INTERNAL_IP>:6443" --token-file=/etc/rancher/k3s/join-token --node-name="$(hostname -f)" --node-ip="<AGENT_INTERNAL_IP>"`.
4. Copy `/etc/rancher/k3s/k3s.yaml` to `0600 ~/.kube/config` on node 1 before running `cilium` or `make k8s-install-cp`:

```shell
install -d -m 0700 ~/.kube
sudo install -m 0600 -o "$(id -u)" -g "$(id -g)" /etc/rancher/k3s/k3s.yaml ~/.kube/config
export KUBECONFIG=~/.kube/config
```

5. Install Cilium (`v1.20.6`) with `--set kubeProxyReplacement=true` and `--set loadBalancer.serviceTopology=true` so Cilium honors `trafficDistribution: PreferSameNode` on Control Plane and broker Services (first verify the `cilium` CLI binary against `CILIUM_CLI_VERSION` and `CILIUM_CLI_LINUX_AMD64_SHA256` pinned in `versions.env`; see `hacks/gcp-cp-k3s/03-bootstrap-k3s-cilium.sh`). On 3-server HA clusters, point Cilium at K3s's local API supervisor proxy (`--set k8sServiceHost=127.0.0.1 --set k8sServicePort=6444`) so Cilium survives a single-server failure; on 1-server or 2-node clusters, use `--set k8sServiceHost=<SERVER_INTERNAL_IP> --set k8sServicePort=6443`:

```shell
# 3-server HA: use k8sServiceHost=127.0.0.1 and k8sServicePort=6444
# 1-server / 2-node: use k8sServiceHost=<SERVER_INTERNAL_IP> and k8sServicePort=6443
cilium install \
  --version v1.20.6 \
  --set kubeProxyReplacement=true \
  --set k8sServiceHost=127.0.0.1 \
  --set k8sServicePort=6444 \
  --set externalIPs.enabled=true \
  --set loadBalancer.serviceTopology=true \
  --set encryption.enabled=true \
  --set encryption.type=wireguard \
  --set encryption.nodeEncryption=true \
  --set ipam.operator.clusterPoolIPv4PodCIDRList=10.244.0.0/16
```

   With `--flannel-backend=none`, K3s containerd (`version = 3`) uses `/etc/cni/net.d` and `/opt/cni/bin` natively.
6. Apply `k8s/prereqs/local-path-provisioner.yaml.tmpl` on Control Plane clusters (such as `hacks/gcp-cp-k3s/`). Disabling K3s `local-storage` avoids non-root PVC errors on Postgres and Caddy. Ephemeral broker clusters (`hacks/examples/{k3s,kubeadm}-local-bootstrap/`) need zero `StorageClass` and zero `local-path-provisioner` (`ADR-026`). Verify `kubectl api-resources | grep podcertificaterequests`.
7. Adopt any broker cluster via Step 2. `lots-agent` `host-prep` seeds `/etc/srv/kubernetes/cri_auth_config.yaml` on non-GKE hosts before `ate-setup` runs, so stock `atelet` boots cleanly on K3s containerd (`/run/k3s/containerd/containerd.sock`) and supports live intra-cluster RAM migration across broker nodes.

### Verify Control-Plane Readiness

Check pod readiness and control-plane endpoints:

```shell
make status
```

For single-cluster combined development (control plane + colocated broker on one cluster), run:

```shell
make stack-install
```

## Step 2: Adopt MicroVM Broker Clusters (Rancher-Style, Zero Inbound Ports)

Adopt any remote or colocated Kubernetes `v1.37+` `/dev/kvm` cluster from Portal UI with zero inbound firewall ports or `LoadBalancer`s on the broker cluster (`ADR-020`).

*   **Single central PostgreSQL 18, 100% ephemeral `local-wal-sync` & high-scale `pgproxy` (`ADR-019`, `ADR-026`, `ADR-030`, `ADR-031`, `ADR-033`, `ADR-041`):** `StatefulSet/portal-postgres` (`postgres:18`, `PGDATA=/var/lib/postgresql/18/docker`) runs with a fail-closed `pg-version-guard` initContainer and a `20Gi` PVC. It sets `max_connections=1000`, `superuser_reserved_connections=10`, `reserved_connections=5`, `shared_buffers=1GB`, `work_mem=4MB`, `2Gi` RAM request, and `8Gi` limit. It hosts `portal` (schema `37`, migrations `000001`–`000037`) plus optional isolated per-broker `ate_<dbID>` databases (`CONNECTION LIMIT 128`). `pgproxy` defaults to `DefaultMaxConnsATE=128` (`PGPROXY_MAX_CONNS_ATE`, range `16..1024`), while `apps/taskd` uses local `etcd` CRDs (`ADR-030`). Adopted brokers default to 100% ephemeral Option A `local-wal-sync` (`PUT /api/admin/brokers/{id}/db-mode`; `central` stays selectable). Each broker runs `StatefulSet/broker-postgres` (`postgres:18`, `max_connections=300`, `shared_buffers=256MB`, `work_mem=4MB`, `3Gi` limit) on a `5Gi` `emptyDir`. It declares zero `volumeClaimTemplates` and requires zero broker `StorageClass` or PVCs. A `PreStop` hook runs `CHECKPOINT; SELECT pg_switch_wal();` (`terminationGracePeriodSeconds: 60`) before shutdown. Option D soft anti-Spot `nodeAffinity` prefers On-Demand nodes when available. Continuous async WAL and basebackups stream to CP SeaweedFS S3 (`pg-wal-<brokerID>/*`). `wal-restore` runs fail-closed cross-major `PG_VERSION` checks and automatic S3 PITR restore on cold start. `wal-sidecar` exposes `:9187` metrics to CP Mimir and syncs `postgres` and `ate` SCRAM passwords over Unix-socket peer auth (`/var/run/postgresql`). Its `/readyz` probe gates traffic until auth sync and TCP checks pass. Purge `latest.json`, `base/*`, and `wal/*` in `pg-wal-<brokerID>` before reusing a decommissioned broker ID or changing PG major versions (keep `Secret/broker-postgres-auth` per `BUG-046`). Expanding a CP PVC fails closed in `scripts/platform.sh` unless the `StorageClass` enables `allowVolumeExpansion=true`.
*   **Cluster ownership modes, Option D placement, WorkerPool auto-clamp & autonomous `bootID` node prep (`ADR-021`, `ADR-026`, `ADR-041`):** Adopted brokers default to `nodeOwnership` (`mode: "full"`, the baremetal/on-prem default). In `full` mode, Lots owns every node and enforces strict dedicated-cluster isolation (colocated Control Plane plus Broker on one cluster is allowlisted). `lots-agent` probes for foreign non-system namespaces, any of the 14 checked built-in kinds in `default`, any of the 22 checked built-in kinds inside claimed `lots.dev/atespace=true` namespaces, and `ConfigMap/lots-cluster-ownership` split-brain conflicts, failing closed without auto-deleting foreign workloads. Because brokers are 100% ephemeral (`emptyDir` `broker-postgres` plus S3 PITR), `lots-agent` probe and Adopt UI require zero broker `StorageClass` or PVCs. Baremetal broker examples (`hacks/examples/{k3s,kubeadm}-local-bootstrap/`) omit `local-path-provisioner`, while CP `hacks/gcp-cp-k3s/` retains it. For custom cluster infrastructure namespaces (such as `metallb-system` or `longhorn-system`), set `ALLOWED_SYSTEM_NAMESPACES` on the standing `lots-agent` Deployment **and** pass the same list in `allowedSystemNamespaces` on install (`--mode=install-job` reads only the ES256-signed `spec.jws`). For operator-owned clusters running other workloads, opt into `nodeOwnership` (`mode: "shared"`) during install by selecting a baremetal node label (`key=value`) or GKE node pools (`cloud.google.com/gke-nodepool`). In `shared` mode, Lots confines `host-prep`, `atelet`, `lots.dev/worker-shape`, `WorkerPool/microvm*`, and Portal `ate_sizing` strictly to claimed nodes while keeping `lots-cluster-ownership` split-brain guards active. `Super Admin`s can edit node ownership live post-install via **Edit ownership** (`PUT /api/admin/brokers/{id}/node-ownership`). Across both modes, `lots-agent` watches owned node `bootID` values and runs ephemeral `lots-agent-hostprep` automatically after node reboots or joins, writing symlink-safe `/etc/udev/rules.d/99-lots-kvm.rules` and `/etc/sysctl.d/99-lots-k8s.conf` (skipping cleanly on read-only hosts such as GKE COS) and deleting `Namespace/lots-agent-hostprep` on exit. Option D soft anti-Spot `nodeAffinity` (`gke-spot`, `eks capacityType`, `azure scalesetpriority`, plus optional `controlNodePool`) steers broker control pods (`lots-agent`, `broker-gateway`, `taskd`, `ate-*`, `broker-postgres`) onto On-Demand nodes while still scheduling on Spot-only pools. `lots-agent` also clamps `WorkerPool` `ephemeral-storage` requests and limits automatically to `<= 80%` of minimum owned-node allocatable storage (capped at `60Gi`, `10Gi` fallback). That lets 100 GB Spot boot disks (~45 GiB allocatable) adopt and run cleanly with zero manual override.
*   **Outbound-only `revtunnel`, `BROKER_DOMAIN` mTLS & CP SPIFFE mTLS (`ADR-020`, `ADR-028`):** `lots-agent` and `broker-gateway` dial strictly outbound to `https://${BROKER_DOMAIN}:443` (`wss://${BROKER_DOMAIN}/cp/tunnel`) using TLS 1.3 mTLS (`ConfigMap/broker-ca` `optional: false`), ES256 JWTs, and SPIFFE URI SAN `spiffe://lots.local/broker/<bid>/<role>`. Caddy stamps `X-Lots-Client-Cert-San` (`{http.request.tls.client.san.uris.0}`) and `X-Lots-Client-Cert-Serial` (`{http.request.tls.client.serial}`, unsigned decimal), forwarding exclusively to `portal:8089` (NetworkPolicy-locked to `caddy`). Portal fails closed (`403`) when a recorded cert serial is missing or mismatched. `portal-headless:8090` forwards cross-replica streams over TLS 1.3 SPIFFE mTLS (`spiffe://cp.lots.local/ns/lots-cp/sa/portal`) with `target` claim binding, `jti` replay checks, and server-side `EndpointSlice` remote-IP checks.
*   **Native K8s `1.37+` CP PKI (`cp.podcert.lots.dev/identity`), zero `zot-broker-ca` & `/v2/zot/*` (`ADR-028`):** Control-plane internal TLS (`portal-postgres:5432` `hostssl`/`hostnossl reject` with tmpfs `0600` staging + `pg-cert-reloader`, `seaweedfs-s3:8333` HTTPS-only, `zot:5000`, `portal:8445` internal mTLS, `portal-headless:8090` peer mTLS) uses native `certificates.k8s.io/v1` `PodCertificateRequest` and `ClusterTrustBundle/cp.podcert.lots.dev:identity:live` signed by single-replica `Deployment/lots-podcert-signer` (holding only `Secret/lots-cp-pki-ca` with NameConstraints). `zot-broker-ca`, `zot-bridge`, static `zot-ca`/`zot-tls`, `portal-webhook-tls`, and `broker-gateway-{tls,webhook-tls}` are removed; remote brokers pull internal Zot images over Let's Encrypt `https://${PORTAL_DOMAIN}/v2/zot/*` gated on active broker workloads, and the broker worker webhook serves `:9443` via Substrate `servicedns.podcert.ate.dev/identity` with `caBundle` synced by `lots-agent`.

1. Open **Admin -> Kubernetes -> Adopt cluster**. Enter an optional label and `brokerIdHint` (1–32 lowercase RFC 1123 characters), then mint a single-use adopt command.
2. Run the printed one-line command on the target broker cluster. You do not need to copy `lots-registry-pull` manually. For remote brokers, `/adopt/<token>.yaml` embeds a short-lived `bootstrap` OCI pull token (`ADR-025`). It creates `Secret/lots-registry-pull` and attaches it to `ServiceAccount/lots-agent`. The token is pinned solely to `lots-agent` at its `@sha256:` digest. Portal rewrites `LOTS_AGENT_IMAGE` to `${PORTAL_DOMAIN}/<prefix>/lots-agent@sha256:...`. Colocated CP+Broker clusters pull directly from `IMAGE_REGISTRY` (anonymously for public GHCR) and CP Zot.

> [!WARNING]
> Under the accepted `ADR-020` `D10` A2 trade-off, this single-apply `ClusterRole` grants CRD, webhook, and namespace write permissions. It is effectively cluster-admin-equivalent on the target broker cluster. Lots mitigates this scope with `restricted` Pod Security, minimal egress `NetworkPolicy`, and ES256-signed install, upgrade, and uninstall specs verified against pinned Portal JWKS. Verify `PORTAL_DOMAIN` TLS before applying. Treat the adopt URL and its embedded bootstrap pull token as a single-use secret, and never paste it into shared tickets, chat, or CI logs.

```shell
kubectl --context <BROKER_CONTEXT> apply -f https://<PORTAL_DOMAIN>/adopt/<token>.yaml
```

3. Caddy strips `X-Forwarded-*` on `/adopt/*` and stamps `X-Forwarded-For {http.request.remote.host}` and `X-Forwarded-Proto https`. Portal applies single-hop IPv6 `/64`-masked per-IP rate limiting before DB lookup and per-token-hash limiting after DB lookup. `lots-agent` redeems the token once, persists its ECDSA P-256 key in `Secret/lots-agent-key`, runs an ephemeral capability and platform/node-pool probe, and reports `discovered` (`adopted=FALSE`) in **Admin -> Kubernetes**. Waiting in `discovered` state never burns Portal's OCI mint quota (`BUG-082`): `lots-agent` suppresses background OCI rotation while uninstalled and Portal checks eligibility before charging the `6/hr` mint bucket.
4. Verify probe checks pass, keep the default **Fully owned (all nodes)** mode (or choose **Operator-owned (shared)** and pick a baremetal node label or GKE node pools), then click **Install and setup**. Portal provisions `ate_<dbID>`. It queues an ES256-signed install spec requiring `@sha256:` digests, including `lotsAgent`, `taskd`, `lotsRunnerVolume`, and `ateworkerMicrovm`, and excluding `portal`. On remote brokers, `lots-agent` mints a 12h `broker` OCI pull token over mTLS `/cp/agent/oci-token` (`:8089`), failing fast if minting fails instead of propagating a `bootstrap` token (`BUG-082`). It refreshes the token every 4h, skips startup mint when `> 8h` remains, and honors `Retry-After` on `429`. It writes `Secret/lots-registry-pull` across 6 namespaces (`lots-agent`, `lots-agent-hostprep`, `lots-broker-gateway`, `lots-taskd`, `lots-sessions`, `ate-system`) and updates `ate-system/Secret/lots-registry-auth`. `lots-agent` passes `spec.jws` in `ConfigMap/lots-agent-install-spec` to `--mode=install-job`. That job re-verifies the JWS against `portal-jwks.json`, checks `/etc/lots-agent/ate-setup.sha256`, installs Substrate, `taskd` (`lots-taskd`), `broker-gateway` (`lots-broker-gateway`), and per-shape `WorkerPool/microvm-<shape>` (`lots-sessions`) confined to owned nodes (stamping `lots.dev/managed-by: lots`, `lots.dev/control-plane`, and `lots.dev/broker-id` on broker-scoped resources per `ADR-042 A5`, and skipping Broker OTel when CP OTel carries `lots.dev/component=cp-otel` on colocated clusters), and deletes the `ConfigMap`. The broker moves to `online` (`adopted=TRUE`), shows per-node `bootID` prep badges (`Prepped`/`Pending`/`Failed`), and revokes the `bootstrap` pull token on the next `broker` token rotation.
5. To uninstall or remove an adopted broker, use **Admin -> Kubernetes**:
   * **Uninstall** keeps the broker entry in Portal while revoking `RoleBrokerGateway` and all `broker_oci_pull_tokens` in one transaction (`adopted=false`). `RoleLotsAgent` stays enabled to fetch `signedUninstallSpec`, clean up workloads and `lots-cluster-ownership`, and report `phase == "uninstalled"`, after which Portal disables the allowlist entry.
   * **Remove** (`DELETE /api/admin/brokers/{id}`) defaults to graceful removal (`202`, `removeAfterUninstall: true`, `selfDeleteAgent: true`). `lots-agent` cleans up broker workloads, CRDs, and `lots-cluster-ownership`, posts `phase == "uninstalled"`, and then self-deletes `lots-agent` RBAC and `Namespace/lots-agent` while Portal automatically removes the broker row. For unreachable or deleted clusters, check **Skip graceful uninstall** (or click **Force remove now** during an active uninstall) to pass `?skipUninstall=true` and remove the broker from Portal immediately (`200`).
6. For CLI broker installs without `lots-agent`, run `scripts/platform.sh install-broker <broker-id>` (2-step colocated bootstrap). For remote CLI installs, run `prepare-broker` -> CP `adopt-bundle` -> `prepare-broker --enrolled` with HTTPS-only `PORTAL_UPSTREAM_URL`.

### Remote `kubectl` Access (`Admin -> Kubernetes -> Access`, `ADR-021`, `ADR-024`, `ADR-038`)

Portal administrators can mint time-limited kubeconfigs for eligible clusters without exposing inbound Kubernetes API ports on brokers. Under `ADR-024` and `ADR-038`, `make k8s-install-cp` defaults to `KUBE_ACCESS_CP_MODE=admin` scoped strictly to `Super Admin`: regular `Admin`s can mint, list, and revoke broker `view` kubeconfigs only, while `control-plane` (any role) and `cluster-admin` (any cluster) kubeconfigs require `Super Admin` (enforced on mint, list, revoke, and live verification).

1. Open **Admin -> Kubernetes -> Access**, select the target cluster, choose `view` (`lots:k8s-readonly`, zero Secret reads) or `cluster-admin` (`Super Admin` only; `lots:k8s-admin`, requires broker install approval, while `discovered` dedicated brokers allow `view` only), pick a TTL (`1h` to `7d`, bounded by `KUBE_ACCESS_MAX_TTL_SECONDS`, default `604800`), and click **Generate kubeconfig**.
2. Download the one-time `.kubeconfig.yaml` file (Portal stores only its SHA-256 hash in `kube_access_tokens` and never allows re-download) and run `KUBECONFIG=./lots-<cluster>-<role>.kubeconfig.yaml kubectl get nodes`.
3. Requests cross Caddy `/k8s/clusters/*` (stripping all untrusted `Impersonate-*`, `X-Remote-*`, `X-Forwarded-*`, `X-Lots-*`, and `Cookie` headers) to `Deployment/kube-gateway` (`:8086`, authenticated to `portal:8445` over TLS 1.3 SPIFFE mTLS `spiffe://cp.lots.local/ns/lots-cp/sa/kube-gateway` plus `Secret/kube-gateway-token`, zero Postgres credentials), then over `lots-agent`'s outbound TLS 1.3 mTLS `/cp/agent/tunnel` (`TargetKubeAPIServer`) with Portal-signed short-lived ES256 `proxyJwt` (`<=20s`) and Kubernetes `Impersonate-Extra-Lots-Email` audit headers.
4. Click **Revoke** in **Admin -> Kubernetes -> Access** to immediately emit `lots_kube_revocations` over PostgreSQL `LISTEN/NOTIFY` and terminate active `kubectl exec`, `logs -f`, `watch`, and `port-forward` streams across all `kube-gateway` replicas.

### Signed OCI Auto-Update and Broker Upgrades (`ADR-025`, `ADR-039`)

`apps/lots-updater` verifies ES256-signed `bundle:stable` and `bundle:canary` OCI artifacts in `IMAGE_REGISTRY` (default public `ghcr.io/kesokaj/lots-release`) and rolls out platform updates safely. The built-in `cmd/lots-bundle` Go CLI signs, pushes, and verifies bundles without extra OCI tools.

| Variable | Where Set | Default | Purpose |
|---|---|---|---|
| `UPDATE_BUNDLE_SIGNING_KEY_FILE` | `config.env` (secret, never in `stack.env`) | Unset | Operator-held ECDSA P-256 private key PEM used by `build --publish-channel`; never mount on a cluster |
| `UPDATE_BUNDLE_JWKS_FILE` | `config.env` | Unset | Matching public JWKS JSON (`<= 64 KiB`, distinct `kid` from `portal-broker-signing`) installed as `ConfigMap/lots-update-bundle-jwks` |
| `UPDATE_CHANNEL` | `stack.env` / `config.env` | `stable` | Default release bundle channel (`stable` or `canary`) |
| `LOTS_UPDATER_TOKEN` | Auto-provisioned (`Secret/lots-updater-token`) | 32-byte random hex | Service token for `/internal/updater/*` (`>= 32` chars in prod; must differ from `KUBE_GATEWAY_TOKEN` and `SSH_GATEWAY_TOKEN`) |
| `LOTS_UPDATER_IMAGE` | `${LOTS_STATE_DIR}/images.env` (optional override) | Built digest | Digest-pinned image for `Deployment/lots-updater` (`replicas: 1`, `Recreate`, UID `65532`) |

1. Generate a dedicated operator-held ES256 P-256 signing key (`0600`) and public JWKS (`0644`). `keygen` refuses to overwrite existing files or symlinks unless you pass `--force`:

```shell
go -C apps/lots-updater run ./cmd/lots-bundle keygen \
  --key-out "$HOME/.lots/update-bundle-signing.key" \
  --jwks-out "$HOME/.lots/update-bundle-jwks.json"
```

2. Set `UPDATE_BUNDLE_SIGNING_KEY_FILE` and `UPDATE_BUNDLE_JWKS_FILE` in `config.env`. Run `make k8s-install-cp` (or `scripts/platform.sh install-portal`). This installs `ConfigMap/lots-update-bundle-jwks`, seeds `ConfigMap/lots-updater-state` (`lastAppliedSeq=0`), and creates `Secret/lots-updater-token`. The installer rejects private keys (`d`), non-P-256 keys, and `portal-broker-signing` `kid` collisions.
3. Build and publish a signed release bundle to `<IMAGE_REGISTRY>/bundle:<channel>` (`stable` or `canary`):

```shell
scripts/platform.sh build --skip-session --publish-channel stable \
  --notes "Platform rollout from main"
```

   Pass `--requires-installer` or `--no-requires-installer` to override `git diff` auto-detection on `k8s/` and `scripts/platform.sh` (which also fails closed to `requiresInstaller=true` with a warning when `UPDATE_BUNDLE_JWKS_FILE` is unset or unreadable, the previous published commit is unreachable, `lots-bundle verify` fails for a reason other than `404`, or `git diff` errors). Pass `--seq <N>` to set an explicit monotonic sequence number (default `0` auto-increments from the remote bundle, starting at `1` on `404`). To publish directly from an existing `images.env` without rebuilding, run `lots-bundle publish` (pass `--forbidden-jwks` with the `portal-broker-signing` public JWKS to enforce key separation at publish time; `scripts/platform.sh build --publish-channel` supplies it automatically when `$STATE_DIR/secrets/portal_broker_signing.pub.pem` exists):

```shell
go -C apps/lots-updater run ./cmd/lots-bundle publish \
  --channel stable \
  --images-env "$HOME/.lots/images.env" \
  --key-file "$HOME/.lots/update-bundle-signing.key" \
  --registry "<IMAGE_REGISTRY>" \
  --session-registry "<SESSION_IMAGE_REGISTRY>" \
  --commit "$(git rev-parse --short=12 HEAD)" \
  --schema-version 36 \
  --forbidden-jwks "$HOME/.lots/portal-broker-signing-jwks.json"
```

4. Verify a published bundle from your OCI registry (works anonymously against public `ghcr.io/kesokaj/lots-release`; pass `--file <path>` for a local compact JWS). Include `--session-registry` when the bundle sets `recommendedSessionImage`, and pass `--forbidden-jwks` to verify key separation against `portal-broker-signing`:

```shell
go -C apps/lots-updater run ./cmd/lots-bundle verify \
  --registry "<IMAGE_REGISTRY>" \
  --session-registry "<SESSION_IMAGE_REGISTRY>" \
  --channel stable \
  --jwks-file "$HOME/.lots/update-bundle-jwks.json" \
  --forbidden-jwks "$HOME/.lots/portal-broker-signing-jwks.json"
```

5. Open **Admin -> Updates** (`/admin/updates`, `Super Admin` only). `lots-updater` starts in `notify` mode. It polls Portal every 15s and the OCI registry every 5m (or on **Check now**, debounced 10s). **Prove 1 to 2 live updates in `notify` mode** before switching to `auto`.
6. When `requiresInstaller` is `true`, `lots-updater` hard-pauses. `POST /api/admin/updates/apply` returns `409 installer_required`. Run `make k8s-install-cp` to apply control-plane RBAC, CRD, NetworkPolicy, or Caddy changes; upon completion, `install-cp` stamps `installedCommit` in `ConfigMap/lots-updater-state`. After `make k8s-install-cp` finishes (both on a fresh cluster matching `seq 1` and after an installer upgrade), `lots-updater` automatically verifies live cluster convergence fail-closed (`BUG-077`): matching `installedCommit` (for `requiresInstaller=true` bundles, preventing manifest-only releases or manual image patches from skipping `install-cp`), all 10 allowlisted CP Deployments at exact pinned `@sha256:` digests and ready, `Deployment/portal` `PORTAL_IMAGE` env, all 6 `ConfigMap/portal-settings` broker image keys, clean `schema_migrations >= bundle.schemaVersion`, and healthy Portal `/healthz`. Once every check matches the verified signed bundle, `lots-updater` advances `ConfigMap/lots-updater-state` (`lastAppliedSeq=b.Seq`) and reports `cp_ready` automatically without manual `kubectl patch` or SQL edits; any mismatch, missing stamp, unready rollout, or dirty schema stays fail-closed in `installer_required`. For broker RBAC expansions such as `ADR-029` (`seq 6`, which adds `nodes` `patch` for `lots-agent` shape labeling plus `metrics.k8s.io` `nodes`/`pods` read and `workerpools` `create`/`delete` for `broker-gateway`), apply the updated `k8s/broker/lots-agent/rbac.yaml` and `k8s/broker/broker-gateway/broker-gateway.yaml` RBAC manifests on existing brokers before rolling out the new images because Kubernetes RBAC escalation prevention forbids `upgrade-job` from self-granting new privileges.
7. After `cp_ready`, set each broker's `update_policy` (`auto` or `manual-approve`, DB default `manual-approve`) on `BrokerClusterCard` in **Admin -> Kubernetes**. Approve or retry pending broker upgrades on `BrokerClusterCard` (and track bundle status in **Admin -> Updates**). Broker upgrades run `Job/lots-agent-upgrade-gen-<N>` in place and preserve `adopted=true`, `online`, microVMs, and `ActiveImageProfile`. After `Deployment/lots-agent` rolls onto `seq N+1`, the new agent spawns `Job/lots-agent-reconcile-gen-<N>` (`--mode=reconcile-post-upgrade`). That job converges manifests, Option D anti-Spot placement, `broker-postgres` PreStop WAL flush, and WorkerPool ephemeral-storage clamps with zero release lag, then stamps `last-reconciled-seq` in `ConfigMap/lots-agent-state`.

#### Recovering from `failed_migration_hold`

When a `Deployment/portal` rollout fails, `lots-updater` re-queries live `schema_migrations`. It auto-reverts `Deployment/portal` and `portal-settings` only when `bundle.schemaVersion == preSchema && liveSchema == preSchema && !dirty`. Otherwise it enters `failed_migration_hold` (and `POST /api/admin/updates/apply` returns `409 migration_hold` while held or dirty) so an older binary never runs against a newer or dirty schema.

1. Set the update mode to `paused` in **Admin -> Updates** (or scale `deploy/lots-updater` to `0` if Portal is unreachable).
2. Inspect `Deployment/portal` logs, the completed `portal-pg-backup-preupdate-*` Job, and `schema_migrations` in `portal-postgres-0`:

```shell
kubectl --context <CP_CONTEXT> -n lots-cp get jobs -l app.kubernetes.io/managed-by=lots-updater
kubectl --context <CP_CONTEXT> -n lots-cp logs deploy/portal --tail=100
kubectl --context <CP_CONTEXT> -n lots-cp exec portal-postgres-0 -- \
  psql -U portal_migrate -d portal -c "SELECT version, dirty FROM schema_migrations;"
```

3. To fix forward without data loss, run `make k8s-install-cp` with a patched image. Or publish a higher `seq` bundle.

> [!CAUTION]
> Restoring a pre-migration dump overwrites writes made after the `portal-pg-backup-preupdate-*` Job ran. Scale `deploy/portal` and `deploy/lots-updater` to `0` and verify the `.sha256` sidecar before running `pg_restore`.

4. To revert a failed or dirty migration, restore the pre-migration dump from `portal-pg-backups`. Follow [Portal PostgreSQL Backups and Restore](#portal-postgresql-backups-and-restore). Then restore the prior `Deployment/portal` digest and 6 broker image keys in `ConfigMap/portal-settings`.
5. Confirm `schema_migrations` shows `dirty = false` and `make status` is healthy. Then switch the update mode back to `notify` before retrying a newer `seq`.

#### Cleaning Up Orphaned Pre-Migration Backup Jobs

Before a schema bump, `lots-updater` clones `CronJob/portal-pg-backup` into `Job/portal-pg-backup-preupdate-<seq>-<suffix>` and waits up to 35 minutes. `Role/lots-updater` intentionally omits `delete` on `batch/jobs` (`ADR-025`). When a backup Job fails or times out, it stays in namespace `lots-cp` until you remove it.

1. List updater-created backup Jobs and inspect the failed or stalled Job logs:

```shell
kubectl --context <CP_CONTEXT> -n lots-cp get jobs \
  -l app.kubernetes.io/managed-by=lots-updater,app.kubernetes.io/name=portal-pg-backup
kubectl --context <CP_CONTEXT> -n lots-cp logs job/<JOB_NAME> --tail=100
```

> [!CAUTION]
> Deleting an active backup Job terminates its running `pg_dump` pod and removes its pod logs. Confirm the Job is failed, timed out, or no longer needed before deleting it.

2. Delete the orphaned Job by name (stored dumps in `portal-pg-backups` remain untouched):

```shell
kubectl --context <CP_CONTEXT> -n lots-cp delete job <JOB_NAME>
```

#### Native `linux/amd64` Build, Push, and Portal Rollout

Build and push digest-pinned images natively on an `x86_64` host (`<CP_HOST>`) directly from `main`. Never cut `vX.Y.Z` Git tags; `session-base:vN` is an immutable sequential OCI image tag only. See `brain.db` (`DEPLOY-gcp`) for host-specific project IDs, VM names, and `gcloud` quota flags.

1. Export a clean commit snapshot to a fresh timestamped build directory on `<CP_HOST>` via IAP SSH (never overlay onto a stale tree after file deletions). Git `export-subst` automatically expands `scripts/ARCHIVE_COMMIT` inside `git archive` so `make k8s-install-cp` stamps `installedCommit` without `.git`. Because `git archive` omits gitignored files, copy `config.env` and `apps/portal/third_party` (required by `apps/portal/web/scripts/partner-logos.mjs`, unless `LOTS_THIRD_PARTY` points elsewhere) into `"$HOME/${BUILD_DIR}"`:

```shell
BUILD_DIR="lots-build-$(date +%F-%H%M)"
SHA="$(git rev-parse --short=12 HEAD)"
git archive --format=tar.gz HEAD \
  | gcloud compute ssh "<CP_HOST>" --zone="<ZONE>" --project="<PROJECT_ID>" --billing-project="<PROJECT_ID>" \
    --tunnel-through-iap -- "mkdir -p \"\$HOME/${BUILD_DIR}\" && tar -xzf - -C \"\$HOME/${BUILD_DIR}\""

# Copy gitignored partner logos (or set LOTS_THIRD_PARTY on <CP_HOST>)
if [ -d apps/portal/third_party ]; then
  tar -czf - apps/portal/third_party \
    | gcloud compute ssh "<CP_HOST>" --zone="<ZONE>" --project="<PROJECT_ID>" --billing-project="<PROJECT_ID>" \
      --tunnel-through-iap -- "tar -xzf - -C \"\$HOME/${BUILD_DIR}\""
fi
```

2. On `<CP_HOST>` inside `"$HOME/${BUILD_DIR}"`, ensure `~/.kube/config` is copied (`0600`) from `/etc/rancher/k3s/k3s.yaml`, load `IMAGE_REGISTRY` from `config.env`, and stage partner logos (matching `scripts/platform.sh`):

```shell
install -d -m 0700 ~/.kube
sudo install -m 0600 -o "$(id -u)" -g "$(id -g)" /etc/rancher/k3s/k3s.yaml ~/.kube/config
set -a && source config.env && set +a
LOTS_THIRD_PARTY="${LOTS_THIRD_PARTY:-}" node apps/portal/web/scripts/partner-logos.mjs
```

3. Build the `linux/amd64` portal image tagged `:<shortsha>` (no `:latest`). `apps/portal/Dockerfile` accepts validated build args `LOTS_GIT_SHA`, `LOTS_BUNDLE_SEQ`, `LOTS_SUBSTRATE_VERSION`, and `LOTS_K8S_VERSION` to embed provenance into `lots_build_info` (`scripts/platform.sh build` passes `LOTS_GIT_SHA` and `LOTS_BUNDLE_SEQ` automatically). For all 15 images on a host with `gcloud`, run `scripts/platform.sh build --session-tag v9` (or `--skip-session` for platform-only builds). On a baremetal / `--no-service-account` VM fed via `git archive`, either build locally with `--no-push --short-sha "${SHA}"` and then push the built `:<shortsha>` tags via `docker push` (with a fresh transient OAuth2 token + `docker logout` trap and updating `images.env`), or run a full rebuild and push with `scripts/platform.sh build --skip-login --short-sha "${SHA}"` against a pre-authenticated ephemeral `DOCKER_CONFIG` (running `docker logout` and removing that temporary `DOCKER_CONFIG` afterward so `~/.docker/config.json` keeps `auths` as `{}`):

```shell
SHA="<SHORT_SHA>" # 12-char commit SHA from: git rev-parse --short=12 HEAD
# Baremetal full build without pushing (all 15 images, or add --skip-session):
scripts/platform.sh build --no-push --short-sha "${SHA}" --session-tag v9

# Single-image portal build:
docker build --platform linux/amd64 --provenance=false -f apps/portal/Dockerfile \
  --build-arg "LOTS_GIT_SHA=${SHA}" \
  -t "${IMAGE_REGISTRY}/portal:${SHA}" .
```

4. Authenticate to GHCR inside a subshell with a `docker logout` trap. Confirm `~/.docker/config.json` keeps `auths` equal to `{}` after push:

```shell
(
  trap 'docker logout ghcr.io >/dev/null 2>&1 || true' EXIT
  gh auth token | docker login -u "${GITHUB_USER:-kesokaj}" --password-stdin ghcr.io
  docker push "${IMAGE_REGISTRY}/portal:${SHA}"
)
jq '.auths' ~/.docker/config.json
```

5. Resolve the immutable `@sha256:` digest, back up `~/.lots/images.env`, and record the new `PORTAL_IMAGE`:

```shell
PORTAL_IMAGE="$(docker inspect --format='{{index .RepoDigests 0}}' "${IMAGE_REGISTRY}/portal:${SHA}")"
mkdir -p ~/.lots
if [ -f ~/.lots/images.env ]; then
  cp ~/.lots/images.env "$HOME/.lots/images.env.bak-$(date +%F-%H%M)"
  grep -v '^PORTAL_IMAGE=' ~/.lots/images.env > ~/.lots/images.env.tmp || true
  mv ~/.lots/images.env.tmp ~/.lots/images.env
fi
printf 'PORTAL_IMAGE=%s\n' "${PORTAL_IMAGE}" >> ~/.lots/images.env
```

6. Run the forward-only PostgreSQL migration job (`ADR-010`) before rolling out `Deployment/portal`:

> [!CAUTION]
> This job applies irreversible forward-only PostgreSQL `.up.sql` migrations to `portal-postgres`. Confirm a recent backup exists in `portal-pg-backups` before proceeding.

```shell
kubectl --context <CP_CONTEXT> -n lots-cp delete job/portal-migrate --ignore-not-found
PORTAL_IMAGE="$PORTAL_IMAGE" envsubst '${PORTAL_IMAGE}' < k8s/control-plane/postgres/migrate-job.yaml.tmpl \
  | kubectl --context <CP_CONTEXT> apply -f -
kubectl --context <CP_CONTEXT> -n lots-cp wait --for=condition=complete job/portal-migrate --timeout=300s
```

7. Update `Deployment/portal` to the digest-pinned image (or run `scripts/platform.sh install-portal` when `k8s/` manifests changed) and wait for readiness:

> [!CAUTION]
> Updating `Deployment/portal` replaces live serving control-plane replicas immediately. Verify `job/portal-migrate` succeeded before shifting traffic.

```shell
kubectl --context <CP_CONTEXT> -n lots-cp set image deployment/portal portal="$PORTAL_IMAGE"
kubectl --context <CP_CONTEXT> -n lots-cp rollout status deployment/portal --timeout=300s
```

#### Portal Rollback

Restore the prior `PORTAL_IMAGE` digest recorded in `~/.lots/images.env.bak-*` when a rollout regresses. Database migrations under `apps/portal/internal/db/migrations/` are strictly forward-only (`.up.sql`, no `.down.sql`), so check schema compatibility before rolling back across a migration.

> [!CAUTION]
> Rolling back `Deployment/portal` replaces serving control-plane replicas immediately and does not revert forward-only PostgreSQL schema migrations.

```shell
kubectl --context <CP_CONTEXT> -n lots-cp set image deployment/portal portal="<PREV_PORTAL_IMAGE_DIGEST>"
kubectl --context <CP_CONTEXT> -n lots-cp rollout status deployment/portal --timeout=300s
```

## Broker-Side Proprietary Addon Volumes (`ADR-036`)

External-org brokers pull only open-source `session-base` and platform repositories from Control Plane `/v2/*`. Each broker mounts proprietary Chrome and coding-agent `ImageVolume`s from its own private registry using broker-local credentials.

### External-Org Broker Isolation

When `brokers.owner` equals `"external"`, Control Plane `/v2/*` restricts pull-through to the six platform repositories (`lots-agent`, `broker-gateway`, `taskd`, `lots-runner-volume`, `lots-cri-cred-provider`, and `internal-proxy`) plus `session-base`.

- Requests for legacy `session` and `session-addons-*` return HTTP `403`.
- External brokers never inherit operator-owned `SESSION_IMAGE_REGISTRY` addon defaults.

### Broker-Local Org Registry Credentials

Create `Secret/lots-broker-addon-registry-auth` directly on the broker cluster in namespace `lots-agent` (or `ate-system`). Lots accepts `kubernetes.io/dockerconfigjson` (key `.dockerconfigjson`) or `Opaque` (key `auth.json`). When both namespaces define an entry for the same normalized hostname, `lots-agent` takes precedence over `ate-system`.

> [!IMPORTANT]
> `Secret/lots-broker-addon-registry-auth` stays strictly local to the broker cluster and is **never** sent to the Control Plane. `lots-agent` (and `scripts/platform.sh` on colocated installs) merges its registry hosts into `ate-system/Secret/lots-registry-auth` and `ate-system/ConfigMap/lots-cri-auth-config` alongside `${PORTAL_DOMAIN}`. Remote `lots-agent` refuses to override `PORTAL_DOMAIN`, `IMAGE_REGISTRY` (from the install spec), `lots-registry-pull` hosts, `lots-pull` entries, and `zot.lots-cp.svc*`/`zot.lots.svc*`. Colocated `scripts/platform.sh` additionally reserves `SESSION_IMAGE_REGISTRY` and initial `lots-registry-auth` entries. Addon entries survive 12h OCI pull-token rotations.

Keep `set +x` enabled and avoid echoing credentials into shell history. Write a `0600` Docker config file via stdin or a secret-management script (never pass registry credentials via `--docker-password` on CLI argv, which exposes them in process listings). Create the Secret from that file, then remove the staged plaintext file:

```shell
umask 077
# Stage $HOME/.lots/addon-registry-auth.json via stdin or a secret helper
# (for example: {"auths":{"registry.example.com":{"auth":"<base64(user:token)>"}}})
chmod 0600 "$HOME/.lots/addon-registry-auth.json"
kubectl --context <BROKER_CONTEXT> -n lots-agent create secret generic \
  lots-broker-addon-registry-auth \
  --type=kubernetes.io/dockerconfigjson \
  --from-file=.dockerconfigjson="$HOME/.lots/addon-registry-auth.json"
rm -f "$HOME/.lots/addon-registry-auth.json"
```

### Per-Broker Addon Volume Configuration

Pin every addon volume image by `@sha256:` digest. See [Redistributable Base and Addon `ImageVolume` Layering](GUIDE-golden-images.md#redistributable-base-and-addon-imagevolume-layering-adr-036) for building and mirroring `Dockerfile.addons`.

- **`BROKERS_FILE`:** Add `addonImageVolumes` entries to the broker record. Portal keeps external org registry references direct without rewriting them to `${PORTAL_DOMAIN}`.
- **Broker-local `taskd` override:** Create `ConfigMap/taskd-addons` in namespace `lots-taskd`. Set `SESSION_ADDON_CHROME_IMAGE`, `SESSION_ADDON_AGENTS_IMAGE`, or `SESSION_ADDON_IMAGE_VOLUMES`.

Both `SESSION_ADDON_IMAGE_VOLUMES` and `addonImageVolumes` use a strict JSON array (max 8 entries total, unknown fields rejected) of `name` (lowercase RFC 1123 label), `mountPath` (disjoint absolute path), and `reference` (`@sha256:<64hex>`). See [Enable Digest-Pinned Addon Volumes](GUIDE-golden-images.md#enable-digest-pinned-addon-volumes) for all 17 forbidden mount prefixes and exact field constraints:

```json
[{"name":"custom-tool","mountPath":"/opt/custom-tool","reference":"registry.example.com/addons/tool:v1@sha256:<64hex>"}]
```

### Troubleshooting Addon Volume Mounts

Inspect missing or failed addon volumes through the 3-stage `ProgressiveNotice` in **Admin -> Golden images** and the session overlay.

| Stage | Visibility | What It Shows |
|---|---|---|
| Stage 1 (Summary) | All affected views | Short status indicating a missing or failed addon volume |
| Stage 2 (Details) | Expandable inline | Missing or failed addon details and a `Secret/lots-broker-addon-registry-auth` check |
| Stage 3 (Investigate) | Admin-only | **Investigate** pre-filtered logs and Grafana links |

## Optional Placement Hooks (Direct TLS)

Because `ADR-014` and `ADR-020` route all broker communication through `portal` over TCP `443`, Portal supports direct-TLS or managed Cloud SQL deployments without changing broker clusters. `make k8s-install-cp` always installs Caddy ingress (`ADR-038`); configure these Portal environment variables when running Portal outside Caddy ingress:

| Flag or Env Variable | Default | Purpose |
|---|---|---|
| `PORTAL_DIRECT_TLS_CERT_FILE` + `PORTAL_DIRECT_TLS_KEY_FILE` | Unset (Caddy terminates TLS) | Serves direct TLS 1.3 `:443` on `portal` when running Portal outside Caddy ingress |
| `DB_MAX_CONNS` / `DB_MIN_CONNS` | `20` / `2` | Caps `pgx/v5` pool connections per Portal replica for high-replica HPA scaling |
| `PGPROXY_MAX_CONNS_ATE` | `128` (`16..1024`) | Caps concurrent `pgproxy` streams per broker `ate_<dbID>` on `central` brokers (paired with CP `portal-postgres` `max_connections=1000` and `ATEConnectionLimit=128`) |
| `DB_MAX_CONN_LIFETIME` / `DB_MAX_CONN_IDLE_TIME` | `30m` / `5m` | Recycles idle or long-lived PostgreSQL connections cleanly across scale-in events |
| `PORTAL_BROKER_SIGNING_KEY_FILE` | `/var/run/secrets/portal-broker-signing/signing.key` | Mounts the ECDSA P-256 private key used to sign Portal -> broker ES256 JWTs |
| `BROKER_ALLOWLIST_FILE` | Unset (DB-managed) | Seeds initial broker IDs and ES256 public JWKs into PostgreSQL `broker_allowlist` at startup |
| `BROKER_JWKS_FEED_TOKEN` | Secret-backed | Authenticates internal JWKS distribution feeds across control-plane gateways |

## In-Cluster Ingress and Authentication

Lots terminates HTTPS inside Kubernetes with Caddy and authenticates users through `oauth2-proxy` against Google or any HTTPS OIDC issuer (`OIDC_ISSUER_URL`, `ADR-036`). Portal verifies signed ID tokens cryptographically and enforces access and 5-domain group policies stored in PostgreSQL 18 (`ADR-010`).

1. Configure `PORTAL_DOMAIN`, `BROKER_DOMAIN`, `OAUTH_CLIENT_ID`, `OAUTH_CLIENT_SECRET`, optional `OIDC_ISSUER_URL` (defaults to `https://accounts.google.com`; preserved from live `portal-settings` when unset on `install-ingress` re-runs), and at least one bootstrap `Super Admin` email in `ADMIN_EMAILS` (`ADR-024`).
   Configure custom OIDC providers to enforce verified, issuer-controlled email claims (`email_verified=true`) because `ADMIN_EMAILS` and access entries authorize by email.
2. Add `https://<PORTAL_DOMAIN>/oauth2/callback` as an authorized redirect URI in your OIDC provider (Google Cloud Console, Keycloak, Okta, Authentik, Entra ID, or Dex).
3. Point DNS `A` records for `PORTAL_DOMAIN` and DNS-only `BROKER_DOMAIN` to your ingress or Regional External Passthrough NLB IP.
4. Run `make k8s-install-cp`. Under `ADR-038`, it always installs Caddy, `oauth2-proxy`, and the local LGTM observability stack (`--with-ingress` and `--with-observability` remain accepted as no-op aliases; pass `--with-gcp-observability` for additive GCP OTLP export). On private `--no-address` VMs behind a Regional External Passthrough NLB, pass `PLATFORM_FLAGS="--ingress-external-ip <NLB_IP>"`, then point the regional HTTP `/healthz` health check at `svc/caddy`'s allocated `spec.healthCheckNodePort`.
5. Manage users, domains, and 5-domain group policies in **Admin -> Access** and **Admin -> Groups**. Only `Super Admin`s can grant or revoke `Admin` and `Super Admin` roles.

Access policy updates apply immediately across Lots and Grafana (`/grafana/`, authorized through Caddy `forward_auth` to `/internal/authz/admin`) without pod restarts. Open Grafana at `https://<PORTAL_DOMAIN>/grafana/d/lots-platform`.

### Multi-Replica Control-Plane and Broker High Availability

`Deployment/portal` (`k8s/control-plane/portal/portal.yaml`, HPA `2..8`), `Deployment/oauth2-proxy` (`k8s/control-plane/ingress/oauth2-proxy.yaml`, `replicas: 2`), and broker `Deployment/broker-gateway` (`k8s/broker/broker-gateway/broker-gateway.yaml`, HPA `2..10`) run multiple stateless replicas with PostgreSQL-backed coordination.

*   **Replica scheduling:** Deployments use soft `podAntiAffinity` (`preferredDuringSchedulingIgnoredDuringExecution` on `kubernetes.io/hostname`), co-scheduling on 1-node clusters and spreading automatically across multi-node clusters such as 2-node `broker-1`.
*   **PodDisruptionBudgets:** `portal`, `oauth2-proxy`, and `broker-gateway` declare `PodDisruptionBudget` (`minAvailable: 1`) so voluntary drains keep traffic serving.
*   **Single-replica `StatefulSet/caddy`:** Caddy holds a `ReadWriteOnce` certificate volume (`k8s/control-plane/ingress/caddy.yaml`), so it stays at `replicas: 1` without a `PodDisruptionBudget`. Adding a PDB to a 1-replica workload sets `disruptionsAllowed: 0` and deadlocks voluntary node drains.
*   **Single-use app grants (`app_grant_jtis`):** Migration `000011` stores Mode 3 web app grant JTIs in PostgreSQL (`apps/portal/internal/pgstore/app_grants.go`). Atomic `INSERT ... ON CONFLICT DO NOTHING` blocks cross-replica token replay.
*   **Cross-replica `LISTEN/NOTIFY`:** Portal publishes SSH revocations (`lots_ssh_revocations`), kubeconfig revocations (`lots_kube_revocations`), broker updates (`lots_broker_events`), policy changes (`lots_policy_events`), and cache invalidations (`lots_cache_invalidate`, including `CacheScopeSettings` for `BUG-026`, `CacheScopeAccess` for cross-replica `privilegedStreamTracker` revocation per `ADR-024`, and `CacheScopePlatformUpdates` per `ADR-025`) across all replicas.
*   **Advisory lock coordination:** `apps/portal/internal/db/advisory.go` elects one replica for singleton loops (`LockRebalancer`, `LockWorkerReconciler`, `LockIdleSweep`, `LockAutoWarm`, `LockMetricsSampler`, `LockBenchRun`, `LockSessionGC`). `TrySessionLock` and per-broker `LockBrokerMigratePrefix` (`lots-portal:migrate:<brokerID>`) serialize migrations and deletions without holding transactions across RPCs.

### Mode 3 Wildcard TLS (Isolated App Subdomains)

Caddy serves Mode 3 sandbox web apps on `https://*.<APP_DOMAIN>` (default `app.<PORTAL_DOMAIN>`) without `oauth2-proxy`, keeping Portal cookies isolated from sandbox origins. When `CADDY_DNS_PROVIDER` is unset, Caddy serves `*.<APP_DOMAIN>` with `tls internal`.

**Option 1: On-demand HTTP-01 TLS with stock Caddy (any DNS provider, no DNS API token):**

1. Point a wildcard DNS A record for `*.<APP_DOMAIN>` to your ingress IP (ports 80 and 443 open).
2. Set `CADDY_DNS_PROVIDER=on_demand` (and optional `CADDY_ACME_EMAIL`) in `config.env` using stock `CADDY_IMAGE` (`caddy:2.11.9-alpine`).
3. Caddy's `on_demand_tls` calls `GET http://portal.lots-cp.svc.cluster.local:80/internal/tls/ask?domain=<host>`, which approves only active interactive sessions and rejects unknown hosts (`403`). Note Let's Encrypt's 50 certs/week limit per registered domain.

**Option 2: Public Let's Encrypt DNS-01 wildcard certificates (recommended for workshops and fleets):**

1. Override `CADDY_IMAGE` in `config.env` with a Caddy build containing `googleclouddns`.
2. Set `CADDY_DNS_PROVIDER=googleclouddns`, `CADDY_ACME_GCP_PROJECT` (defaults to `PROJECT_ID`), and optional `CADDY_ACME_EMAIL` in `config.env`.
3. Point a wildcard DNS A record for `*.<APP_DOMAIN>` to your ingress IP.
4. Grant the Cloud DNS service account `roles/dns.admin` (plus `roles/iam.workloadIdentityUser` on Workload Identity clusters).
5. Mount a service account key via `GOOGLE_APPLICATION_CREDENTIALS` or annotate `ServiceAccount/caddy` in `k8s/control-plane/ingress/caddy.yaml`.
6. If using VM ADC or Workload Identity, allow metadata egress in `k8s/control-plane/ingress/network-policy.yaml` for `169.254.169.254/32` (`80`, `8080`).

## Egress Policies, Dedicated Nodes, ATE Sizing, and Session GC

Configure orthogonal `Model Garden` | `Subscription` billing, three network modes, 5-domain group policies, microVM sizing, and automated `SessionGC` across broker nodes (`ADR-013`, `ADR-017`).

1. **Orthogonal `Model Garden` | `Subscription` and three network modes:**
   * `Model Garden` (`clusterVertex: true`) and `Subscription` (`clusterVertex: false`) toggle independently of network mode while keeping **Admin -> Model Gateway**. `Model Garden` calls cluster Vertex USD-billed models through `model-gateway` (`ndots: 2` in `k8s/control-plane/model-gateway/model-gateway.yaml`). `Subscription` routes personal subscriptions through `model-gateway` (including `agy remote-control` via `jetski-webchannel.googleapis.com`; `www.googleapis.com` stays blocked, causing only a non-fatal startup `userinfo` warning; `Pi` requires `Model Garden`).
   * `Restricted` (`restricted`): Lots platform services only (tunneled through broker `broker-gateway-sandbox` to `model-gateway`, `portal`, `git-gateway`, and `build-gateway`). Public internet and private internal networks are blocked.
   * `Internal` (`internal`): Lots platform services plus private internal network endpoints routed through Kubernetes-native `internal-proxy` (`:8087`). Public internet is blocked.
   * `Egress Only` (`egress-only`): Lots platform services and direct public internet (`*:443`) without `internal-proxy`. `atenet-egress` Envoy SNI/DNS filtering and `NetworkPolicy/atenet-egress-isolation` guard it. `scripts/lib/atenet_egress_envoy.py` hardens `scripts/platform.sh` installs. `apps/lots-agent/internal/installer/egress_envoy.go` and `apps/lots-agent/internal/installer/egress_envoy_dnscache.go` harden `install-job`, `upgrade-job`, and standing `lots-agent` periodic non-blocking drift reconciliation (`BUG-050`). Golden images point Ubuntu APT at `https://mirrors.edge.kernel.org/ubuntu/` with official GPG `Signed-By`.
2. **5-domain group policies:** Configure Apps, Egress (including per-scope `internalAllowAll` lock-down), Quotas/Keep-Awake, Feature Permissions, and Model Policies in **Admin -> Groups** (`Priority DESC, ID ASC`; `nil` inherits; User override wins).
3. **Kubernetes-native Internal Proxy (`Internal` mode):** Each broker's `broker-gateway` reports its `ClusterNetwork` (`Node` `InternalIP`/32s, `PodCIDRs`, `ServiceCIDRs`) in its heartbeat. Portal publishes merged exclusions on `GET /internal/internal-policy` (`<= 5s` ETag cache, `45s` stale-cache ceiling; add extra shared-VPC CIDRs to `INTERNAL_DENIED_CIDRS`). `INTERNAL_ALLOWED_CIDRS` defaults to RFC 1918 minus cluster CIDRs, metadata, and K8s/CNI control-plane ports (`6443`, `10250`, `10255`, `10256`, `10257`, `10259`, `2379`, `2380`, `4240`, `4244`); set `INTERNAL_ALLOWED_CIDRS=none` to fail closed.
4. **Dedicated worker nodes and ATE sizing:** Apply `k8s/broker/sessions/dedicated-node/` on multi-node broker clusters (such as `broker-1`) with tainted microVM pools (`lots.dev/sandbox=microvm:NoSchedule`). `DaemonSet/session-image-prepull` pre-loads `SESSION_IMAGE`. Manage microVM `Small`/`Medium`/`Large`/`XL` presets, node share (`50%` to `100%`), CPU overcommit (`1.0x` to `4.0x`), RAM overcommit (`1.00x` to `4.00x`, default `1.50x`), multi-broker saves (`targetBroker`), and operator-toggled Rebalancer thresholds (CPU `85%`/`70%`, RAM `80%`/`65%`) in **Admin -> Kubernetes**. On `shared` brokers (`ADR-041`), Portal filters `ate_sizing` capacity strictly to Lots-owned nodes and `broker-gateway` preserves `NodeOwnershipScope` affinity across `auto`, `label`, and `manual` modes.
5. **CA hot-reload and broker Substrate OTLP patch:** `k8s/broker/substrate/atelet-registry-patch.yaml.tmpl` mounts `ConfigMap/atelet-combined-ca` as a directory at `/etc/ssl/lots` (no `subPath`) for kubelet hot-reload on colocated single-cluster installs (trusting `ClusterTrustBundle/cp.podcert.lots.dev:identity:live`); remote adopted brokers have zero `atelet-combined-ca` and pull through Let's Encrypt `https://${PORTAL_DOMAIN}/v2/*` (`ADR-028`). `scripts/platform.sh` applies `k8s/broker/substrate/ate-otlp-reset-patch.yaml` to silence invalid upstream `ate-controller` and `ate-api-server` OTLP endpoints.
6. **Session GC and golden-image agent bumps:** Migrations `000020` and `000034` configure `portal_settings` GC defaults (`stale_session_ttl_days=30`, `max_session_run_hours=0`, `max_retention_days=365`; hard-delete-only per `ADR-034`, plus `seaweedfs_tuning`, `substrate_tuning`, and `broker_substrate_tuning` JSONB columns). Background `SessionGC` runs every 15 minutes under `LockSessionGC`, and admins trigger immediate sweeps via `POST /api/admin/sessions/gc` (**Run cleanup now**). Run `scripts/golden-image.sh bump-agents [pi|fyr ...]` to bump the 2 fast OSS top layers in `Dockerfile` (pass `--dockerfile sandboxes/coding-agents/Dockerfile.addons` for `claude` and `agy`).

> [!WARNING]
> On future GKE clusters, clusters running `Egress Only` must use a private control-plane endpoint or exclude node and NAT egress IPs from `master-authorized-networks`.

## Observability, Telemetry, and Control Room NOC

Configure Mimir queries, Portal OTLP metrics export, guest resource sampling, and admin Control Room NOC endpoints for live cluster operations.

### Mimir and Portal OTLP Metrics

The observability overlay configures `ConfigMap/portal-settings` through `k8s/control-plane/patches/portal-settings-observability.yaml`. Apply this patch when adding or upgrading observability on an existing cluster:

```shell
kubectl -n lots-cp patch configmap portal-settings \
  --type merge --patch-file k8s/control-plane/patches/portal-settings-observability.yaml
kubectl -n lots-cp rollout restart deployment/portal
```

*   **`MIMIR_URL`:** Set to `http://mimir.grafana.svc.cluster.local:9009` by the observability patch. Leaving `MIMIR_URL` unset disables Mimir queries cleanly.
*   **Graceful fallback:** Without `MIMIR_URL`, pod and worker metrics return `200` (`configured: false`), and Dashboard uses in-memory history.
*   **`OTEL_EXPORTER_OTLP_ENDPOINT`:** Set to `http://otel-collector.otel-system.svc.cluster.local:4318` (override with `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT`, or disable with `OTEL_METRICS_EXPORTER=none`).
*   **OTLP payload and instance identity (`BUG-042`):** Portal pushes batched OTLP/HTTP JSON to the OTLP HTTP metrics endpoint `/v1/metrics` with empty `unit: ""` for exact PromQL names. `Deployment/portal` sets `POD_NAME` (`metadata.name`) as OTLP `service.instance.id`, and CP `otel-collector` runs `transform/promote_instance` (with `resource_to_telemetry_conversion` and `target_info`) to promote `service.instance.id` into Prometheus `instance` so multi-replica counters stay distinct in Mimir.
*   **Exported gauges:** `lots_s3_bucket_bytes`, `lots_s3_bucket_objects`, `lots_s3_snapshots_bytes`, `lots_s3_snapshots_count`, `lots_session_cpu_pct`, `lots_session_memory_bytes`, `lots_session_disk_bytes`, `lots_cluster_sessions`, `lots_cluster_booked_pct`, `lots_build_info`, and `lots_broker_info`.
*   **Exported latency histograms (`ADR-027`):** `lots_session_start_duration_seconds`, `lots_session_lifecycle_duration_seconds`, `lots_pg_tunnel_rtt_seconds`, `lots_pg_tunnel_connect_duration_seconds`, `lots_pgproxy_upstream_rtt_seconds`, `lots_broker_rtt_seconds`, `lots_cp_proxy_duration_seconds`, `lots_client_session_ready_seconds`, and `lots_kube_gateway_tunnel_rtt_seconds` (superseding legacy `lots_e2e_latency_ms` `p50`/`p95` fallback gauges). `lots_cp_proxy_duration_seconds` labels broker facts probes as `route="facts"` and separates `/cp/pg/*` handshake latency (`route="pg_handshake"`) from admitted stream lifetime (`route="pg_stream"` and legacy `route="pg"`, excluded from latency panels). `broker-gateway` heartbeats carry `region` (`BROKER_REGION` override or node topology), `cpuModel` (`BROKER_CPU_MODEL` / `LOTS_CPU_MODEL` override, `/proc/cpuinfo`, or node label), and measured `rttMs`, which Portal records directly into `lots_broker_info` and `lots_broker_rtt_seconds`.
*   **Exported counters:** Cumulative monotonic `lots_cluster_events_total`, `lots_session_lifecycle_errors_total`, `lots_broker_routing_picks_total` (`broker_id`, `mode`, `tier`), and `lots_broker_health_transitions_total` (`broker_id`, `state`). `lots_session_start_duration_seconds` also carries bounded `fidelity` (`memory`/`rootfs`/`unknown`) labels. Unbounded labels such as `session_id` and `pod` are rejected fail-closed.

### Least-Privilege Telemetry NetworkPolicies

Under `lots-cp`, `grafana`, `otel-system`, and `otel-logs` default-deny (`ADR-042`), cross-namespace `namespaceSelector` NetworkPolicies scope `portal -> mimir.grafana:9009`, `portal -> otel-collector.otel-system:4318`, `otel-collector -> grafana`, and `grafana -> seaweedfs-s3.lots-cp:8333` traffic.

*   **Portal egress (`k8s/control-plane/network-policy.yaml`):** `NetworkPolicy/portal-control-plane` in `lots-cp` allows `portal` egress to `mimir` (`grafana`, TCP `9009`), `loki`/`tempo` (`grafana`), and `otel-collector` (`otel-system`, TCP `4318`).
*   **Mimir ingress (`k8s/control-plane/observability/network-policy.yaml`):** `NetworkPolicy/mimir-control-plane` in `grafana` allows TCP `9009` ingress only from `otel-collector` (`otel-system`), `portal` (`lots-cp`), and `grafana` pods (`grafana`).
*   **Collector ingress (`k8s/control-plane/observability/network-policy.yaml`):** `NetworkPolicy/observability-oss-control-plane` in `otel-system` allows `lots-cp` services and `otel-logs` OTLP HTTP ingress on TCP `4318`.
*   **All-service Loki log shipping (`otel-logs`):** Unified `otel-logs` `filelog` DaemonSets in `k8s/control-plane/observability/otel-collector.yaml` (`lots.dev/component: cp-otel`; automatically skipped on colocated broker installs) and `k8s/broker/otel-collector/otel-collector.yaml` ship stdout/stderr logs for all Lots services to Loki (`grafana`) with `transform/redact_pii` while keeping `lots-cp`, `grafana`, and `otel-system` at Pod Security `restricted`.

### MicroVM Guest Resource Telemetry

Linux microVM guests return an optional `resources` object on `GET /lots/status` (`sandboxes/coding-agents/internal/server/resources.go`). Sampling reads `/proc` and `statfs` with zero subprocesses.

| Field | Type | Description |
|---|---|---|
| `cpuPct` | number | Aggregate busy CPU percentage (`0` to `100`, 1 decimal) from `/proc/stat` deltas |
| `load1` | number | 1-minute load average from `/proc/loadavg` |
| `vcpus` | integer | Guest virtual CPU count |
| `memUsedBytes` | integer | Used guest memory in bytes (`MemTotal - MemAvailable`) |
| `memTotalBytes` | integer | Total guest memory in bytes from `/proc/meminfo` |
| `diskUsedBytes` | integer | Used `/workspace` bytes from `statfs` |
| `diskTotalBytes` | integer | Total `/workspace` bytes from `statfs` |
| `rootFsUsedBytes` | integer | Used root (`/`) filesystem bytes from `statfs` |
| `rootFsTotalBytes` | integer | Total root (`/`) filesystem bytes from `statfs` |
| `procs` | integer | Total guest process count from `/proc/loadavg` |
| `sampledAt` | string | UTC RFC 3339 sample timestamp |

Older `SESSION_IMAGE` builds omit `resources` from `/lots/status`. Portal decodes missing `resources` as `nil` without error logs. The UI displays booked limits until you rebuild `SESSION_IMAGE` and re-warm the golden template.

### Admin Telemetry and Control Room NOC Endpoints

All endpoints below require an authenticated administrator, enforce Origin CSRF checks on mutations, and return `Cache-Control: no-store` on metrics responses.

<details>
<summary>Admin telemetry and Control Room NOC endpoint reference (13 endpoints)</summary>

| Endpoint | Request / Query | Behavior |
|---|---|---|
| `GET /api/admin/kubernetes/pods/{cluster}/{ns}/{pod}/metrics` | `window=15m\|1h\|6h\|24h` (default `1h`) | Returns pod CPU, memory, ephemeral FS, and mounted PVC (`persistentvolumeclaim`) usage with request/limit overlays from Mimir |
| `GET /api/admin/workers/{broker}/{worker}/metrics` | `window=15m\|1h` (default `1h`) | Returns worker cAdvisor CPU, memory, and FS usage against booked capacity |
| `POST /api/admin/workers/{broker}/{worker}/drain` | `{"evacuate": true}` (default `true`) | Marks worker `DRAINING` and evacuates eligible running `taskd` sessions using `EvacuateForRebalance` (45 s/actor, 120 s total); pod deletion stays manual |
| `POST /api/admin/workers/{broker}/{worker}/evacuate` | `{"keepCordoned": false}` (default `false`) | Reversible offload: cordons worker, evacuates eligible `taskd` sessions using `EvacuateForRebalance`, and uncordons unless `keepCordoned: true` |
| `GET /api/admin/dashboard/environment` | `window=1h\|6h\|24h\|7d` (default `1h`) | Returns S3 snapshot totals, `data-seaweedfs-0` PVC headroom, compute, E2E/lifecycle latency (`suspend`, `checkpoint`, `rewind`, `fork` error rates), `brokerRouting`, and `sloLatency` (`byBrokerFidelity`, `hopWaterfall`, `brokerPgLocal`, `surfaceReadiness`) |
| `PUT /api/admin/sessions/{id}/keep-awake` | `{"enabled": true, "minutes": 60}` | Sets keep-awake on an interactive session (clamped `15` to `240` minutes, default `60`; `enabled: false` clears) |
| `GET /api/admin/dashboard/logs` | `session`, `user`, `component`, `level`, `q`, `window` | Queries Loki and Portal ring logs with `:` session IDs, access-log-scrubbed `user` filter, and dynamic Loki `components` |
| `POST /api/admin/sessions/gc` | Empty JSON body | Triggers one immediate `SessionGC` sweep (`LockSessionGC`; skips `Super Admin`-owned sessions for regular `Admin` callers) and returns hard-deleted and suspended counts |
| `GET`/`PUT /api/admin/storage/tuning` | SeaweedFS tuning JSON | Reads or updates SeaweedFS `v4.59` cache/volume flags (`ConfigMap/seaweedfs-tuning` + `pods/seaweedfs-0` restart, `Super Admin`-only, OOM-guarded) |
| `PUT /api/admin/settings/substrate-tuning` | Substrate tuning JSON | Persists global and per-broker Substrate `v1.1.0` tuning overrides delivered via signed `BrokerSubstrateTuningSpec` on `/cp/agent/poll` (`Super Admin`-only) |
| `GET`/`PUT /api/admin/brokers/routing` | Cluster routing JSON | Reads (`s.admin`) or atomically updates (`s.superAdmin`, `Cache-Control: no-store`) global `mode` (`weight`\|`latency`\|`preferred`), `weightAuto`, and per-broker `routingWeight`, `routingPriority`, and `region`. Honors `X-Lots-Client-Region`/`CF-IPCountry` only from `TRUSTED_GEO_PROXY_CIDRS` (default off; Caddy strips both `X-Lots-Client-Region` and `CF-IPCountry` on external ingress). |
| `GET /api/admin/sessions/{id}/terminal` | Optional `agent=shell` | Opens an audited `Super Admin`-only terminal or helper shell on an interactive session (`ADR-024`) |
| `GET /api/admin/sessions/{id}/display` | WebSocket upgrade | Opens an audited `Super Admin`-only Selkies desktop viewer (`Admin assist`) on an interactive session (`ADR-024`) |

</details>

*   **Audit logging:** Portal emits structured `slog` JSON audit logs (`audit: true`, `actor`, `role`, `action`, `target`, `outcome`, `ts`, zero secrets) for every `Super Admin` mutation and golden `promote`, plus operator logs for `terminal`, `display`, `keep-awake`, `drain`, and `evacuate`.
*   **Live migration (`D16`):** Portal detaches active terminals during both intra-cluster and cross-broker (`mode: "broker"`) live migrations with status `connecting` and WebSocket close `1013` (`"migrating"`), never `1000` (`"suspended"`).
*   **Auto-reconnect (`D16`):** Mid-migration reconnects receive `1013` `"migrating"`. The UI shows a non-dismissible banner and reconnects automatically on `RUNNING`.
*   **Asleep sessions:** Sessions that are already asleep remain asleep during migration and never wake automatically.

## Portal PostgreSQL Backups and Restore

Portal stores all relational control-plane, Model Gateway, and per-broker runtime state in one central `StatefulSet/portal-postgres` (PostgreSQL 18 in namespace `lots-cp`, `PGDATA=/var/lib/postgresql/18/docker` with fail-closed `pg-version-guard`, `ADR-010`, `ADR-019`–`ADR-021`, `ADR-024`, `ADR-025`, `ADR-027`–`ADR-034`, `ADR-037`, TLS 1.3 `hostssl` / `hostnossl reject`, schema version `37` with `broker_pg_credentials`, `broker_adopt_tokens` placement columns, `broker_jwt_jtis`, `kube_access_tokens`, `access_entries` `super_admin`, `broker_oci_pull_tokens`, `platform_update_state`, `platform_update_history`, `portal_settings` snapshot-cache `0 s`/`600 s` defaults (`ADR-037`), SeaweedFS/Substrate tuning JSONB columns, broker routing settings, `applied_worker_pool_sizing`, `memory_overcommit_ratio`, RAM rebalancer settings, hard-delete-only `session_meta` with `fork_source_actor`, and `brokers` placement, routing, `db_mode` & `node_ownership_*` columns (`ADR-041`)). `CronJob/portal-pg-backup` runs hourly `pg_dump --format=custom --no-owner --no-acl` dumps across `portal` first, then every `ate_<dbID>` logical database using the read-only `portal_backup` role (`:*:portal_backup:` `PGPASSFILE`, UID `65532`) over `PGSSLMODE=verify-full` against `ClusterTrustBundle/cp.podcert.lots.dev:identity:live`. Failed database dumps write their database name into `/backup/.failed` without blocking healthy peers. Portal uploads the staged directory via `-mode=upload-backup -backup-dir=/backup` to HTTPS-only SeaweedFS bucket `portal-pg-backups` (`portal` uploaded first, `24` hourly and `14` daily dumps plus `.sha256` sidecars retained per DB prefix) and exits non-zero if any dump or upload failed. Include `Secret/broker-ca-key`, `Secret/lots-cp-pki-ca`, and your offline `UPDATE_BUNDLE_SIGNING_KEY_FILE` in off-cluster control-plane DR backups. This keeps adopted brokers and CP internal PKI trusted after a control-plane rebuild.

To trigger a backup manually:

```shell
kubectl -n lots-cp create job --from=cronjob/portal-pg-backup portal-pg-backup-manual
kubectl -n lots-cp wait --for=condition=complete job/portal-pg-backup-manual --timeout=300s
```

To restore a verified hourly backup dump into `portal-postgres`:

1. Quiesce control-plane writers and suspend hourly backups:

```shell
kubectl -n lots-cp scale deploy/portal deploy/model-gateway deploy/lots-updater --replicas=0
kubectl -n lots-cp patch cronjob/portal-pg-backup -p '{"spec":{"suspend":true}}'
```

2. Download the desired `.dump` and `.sha256` from SeaweedFS bucket `portal-pg-backups` (`umask 077`, `0600` file mode) and verify `sha256sum -c`.
3. Stream the verified dump into `portal-postgres`:

> [!CAUTION]
> The restore command drops and recreates tables inside the `portal` database. Confirm the `.sha256` checksum and scale `deploy/portal`, `deploy/model-gateway`, and `deploy/lots-updater` to `0` first.

```shell
kubectl -n lots-cp exec -i portal-postgres-0 -- \
  pg_restore --username=portal_migrate --dbname=portal --clean --if-exists --no-owner --no-acl --exit-on-error < portal.dump
```

4. Re-apply `ADR-016` `mg_*` table isolation and verify privileges before restarting workloads. Hourly backups pass `--no-owner --no-acl` to omit owner and ACL metadata so `scripts/backup-drill.sh` can restore as an unprivileged scratch role; recreating `mg_*` tables under `portal_migrate` triggers `000001` default privileges that re-grant DML to `portal_app`, and `Job/portal-migrate` does not re-run `000019` when `schema_migrations` is already at head:

```shell
kubectl -n lots-cp exec -i portal-postgres-0 -- psql -U postgres -d portal -v ON_ERROR_STOP=1 <<'SQL'
REVOKE ALL ON TABLE
  public.mg_credentials, public.mg_config, public.mg_sessions,
  public.mg_session_usage, public.mg_unregistered, public.mg_inflight
  FROM PUBLIC, portal_app;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE
  public.mg_credentials, public.mg_config, public.mg_sessions,
  public.mg_session_usage, public.mg_unregistered, public.mg_inflight
  FROM portal_backup;
GRANT SELECT ON TABLE
  public.mg_credentials, public.mg_config, public.mg_sessions,
  public.mg_session_usage, public.mg_unregistered, public.mg_inflight
  TO portal_backup;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  public.mg_credentials, public.mg_config, public.mg_sessions,
  public.mg_session_usage, public.mg_unregistered, public.mg_inflight
  TO model_gateway_app;
SELECT tablename,
  (has_table_privilege('portal_app', 'public.' || tablename, 'SELECT')
   OR has_table_privilege('portal_app', 'public.' || tablename, 'INSERT')
   OR has_table_privilege('portal_app', 'public.' || tablename, 'UPDATE')
   OR has_table_privilege('portal_app', 'public.' || tablename, 'DELETE')
   OR has_table_privilege('portal_app', 'public.' || tablename, 'TRUNCATE')) AS portal_app_any,
  (has_table_privilege('portal_backup', 'public.' || tablename, 'INSERT')
   OR has_table_privilege('portal_backup', 'public.' || tablename, 'UPDATE')
   OR has_table_privilege('portal_backup', 'public.' || tablename, 'DELETE')
   OR has_table_privilege('portal_backup', 'public.' || tablename, 'TRUNCATE')) AS portal_backup_write,
  (has_table_privilege('model_gateway_app', 'public.' || tablename, 'SELECT')
   AND has_table_privilege('model_gateway_app', 'public.' || tablename, 'INSERT')
   AND has_table_privilege('model_gateway_app', 'public.' || tablename, 'UPDATE')
   AND has_table_privilege('model_gateway_app', 'public.' || tablename, 'DELETE')) AS model_gateway_dml
  FROM pg_tables WHERE schemaname = 'public' AND tablename LIKE 'mg\_%' ESCAPE '\'
  ORDER BY tablename;
SQL
```

5. Confirm all six `mg_*` rows report `portal_app_any = f`, `portal_backup_write = f`, and `model_gateway_dml = t`, run `Job/portal-migrate`, unsuspend `cronjob/portal-pg-backup` (`kubectl -n lots-cp patch cronjob/portal-pg-backup -p '{"spec":{"suspend":false}}'`), scale `deploy/portal`, `deploy/model-gateway`, and `deploy/lots-updater` back up, and delete the local dump file.

### Major PostgreSQL Upgrades (`17 -> 18`) and Tempo `3.x` Rollback

Major PostgreSQL upgrades change `PGDATA` (`/var/lib/postgresql/18/docker`) and are guarded fail-closed by `pg-version-guard` and `pgwal` `PG_VERSION` checks:

1. **Quiesce & audit `portal-postgres`:** Scale `deploy/portal`, `deploy/model-gateway`, and `deploy/lots-updater` to `0`, suspend `cronjob/portal-pg-backup`, confirm zero `pgproxy`/app sessions in `pg_stat_activity`, and assert `SELECT datname FROM pg_database WHERE datname LIKE 'ate\_%' ESCAPE '\' OR datname LIKE 'ax\_%' ESCAPE '\'` is empty (or dump/restore each database plus its matching `ate_*` roles from `--globals-only`).
2. **Dual custom dumps (preserve owners & ACLs):** Run under `umask 077` (`chmod 0600`) in encrypted or off-host staging outside the cluster PVC. As `postgres` **without** `--no-owner --no-acl`, take a source-major (`PG 17`) custom dump for rollback, a target-major (`PG 18`) custom dump for upgrade, and `pg_dumpall --globals-only`. Verify `sha256sum -c` and `[ -s ... ]` on all three files off-PVC. Treat `--globals-only` as secret material (it holds `SCRAM-SHA-256` password verifiers for every role); keep those artifacts until post-upgrade verification passes (and any rollback window closes), then securely delete all local dumps and `--globals-only`.

> [!CAUTION]
> Deleting `sts/portal-postgres` and `pvc/data-portal-postgres-0` irreversibly destroys the PostgreSQL 17 data directory. Verify `sha256sum -c` and non-empty file sizes on all three off-PVC dump artifacts and confirm zero unexpected `ate_*`/`ax_*` databases before deleting the PVC.

3. **Wipe PVC, apply manifests directly, restore as `postgres`, and re-enable backups:** Delete `sts/portal-postgres` and `pvc/data-portal-postgres-0`, apply rendered `k8s/control-plane/postgres` manifests directly with `kubectl apply` (**never** run `scripts/platform.sh`'s postgres installer before `pg_restore`, as it executes `portal-migrate` early), wait for `01-init-roles.sh`, and verify all required roles (`portal_migrate`, `portal_app`, `portal_backup`, `model_gateway_app`, `portal_db_admin`, plus any targeted `ate_*` roles extracted selectively from `--globals-only` without overwriting `01-init-roles.sh`-managed passwords) exist in `pg_roles` before restoring with `pg_restore --username=postgres --dbname=portal --clean --if-exists --exit-on-error`. Verify `SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tableowner <> 'portal_migrate'` equals `0` and run the `mg_*` privilege query from step 4 above across all six `mg_*` tables (`portal_app_any = f`, `portal_backup_write = f`, `model_gateway_dml = t`), then run `Job/portal-migrate`, unsuspend `cronjob/portal-pg-backup` (`kubectl -n lots-cp patch cronjob/portal-pg-backup -p '{"spec":{"suspend":false}}'`), and scale `deploy/portal`, `deploy/model-gateway`, and `deploy/lots-updater` back up.

> [!CAUTION]
> Purging `pg-wal-<brokerID>` and deleting `pvc/pgdata-broker-postgres-0` wipes the broker's local `ate_<dbID>` WAL history and data volume. Scale down or delete `sts/broker-postgres` first (avoiding `pvc-protection` hangs and live `wal-sidecar` write races) and double-check the exact `<brokerID>` bucket name before deleting objects.

4. **Broker `local-wal-sync` PG major upgrade/rollback:** Canary one broker before CP and confirm `0` active or suspended sessions. Scale down or delete `sts/broker-postgres`, purge `latest.json`, `base/*`, and `wal/*` in `pg-wal-<brokerID>` via CP SeaweedFS credentials (keeping `Secret/broker-postgres-auth` intact per `BUG-046`), and delete `pvc/pgdata-broker-postgres-0`. Validate `BROKER_ID` (`1..32` chars, lowercase RFC 1123, excluding `pg_*`, reserved names, and `*-owner`/`*-rw`), derive `BROKER_DB_ID` (`-` to `_`), and apply `envsubst '${BROKER_ID} ${BROKER_DB_ID} ${POSTGRES_IMAGE} ${LOTS_AGENT_IMAGE}' < k8s/broker/postgres/broker-postgres.yaml | kubectl --context <broker-ctx> apply -f -`. After wiping `ate_<dbID>`, verify `<broker-ctx>` targets only the quiesced broker, then restart Substrate and worker workloads (`kubectl --context <broker-ctx> -n ate-system rollout restart deploy/ate-api-server deploy/ate-controller ds/atelet`, `kubectl --context <broker-ctx> -n lots-sessions rollout restart deploy -l lots.dev/sandbox=microvm`, `kubectl --context <broker-ctx> -n lots-broker-gateway rollout restart deploy/broker-gateway`) and clear stale `etcd` workspace CRDs (`kubectl --context <broker-ctx> delete workspaces.tasks.lots.dev --all -A`, which deletes all workspace CRDs on that broker; `BUG-075`). Repeat the quiesce and `pg-wal-<brokerID>` purge before any PG 17 rollback, and advance bundle `seq` monotonically (or pause `lots-updater`) per `PRD.md` `R12`.

> [!CAUTION]
> Rolling back Tempo from `3.x` (`vParquet5`) to `2.x` permanently deletes disposable trace telemetry in `pvc/data-tempo-0` (namespace `grafana`) and SeaweedFS bucket `obs-tempo`. Scale `sts/tempo` to `0` before wiping storage so Tempo does not race-write `vParquet5` blocks during cleanup.

5. **Tempo `3.x` (`vParquet5`) rollback:** Scale `sts/tempo` (`-n grafana`) to `0`, delete `pvc/data-tempo-0`, wipe disposable trace objects in `obs-tempo`, restore the `2.x` `tempo-config`/`sts/tempo` manifests, and scale `sts/tempo` back to `1`.

### Automated Backup and Restore Drills

Run `scripts/backup-drill.sh` to verify PostgreSQL restores without touching the live `portal` database and to export encrypted SeaweedFS Vault backups.

1. On a fresh install before the first hourly `CronJob/portal-pg-backup` tick, create one initial backup Job so `portal-pg-backups` holds a verified dump:

```shell
kubectl -n lots-cp create job --from=cronjob/portal-pg-backup portal-pg-backup-initial
kubectl -n lots-cp wait --for=condition=complete job/portal-pg-backup-initial --timeout=300s
```

2. Run the non-destructive PostgreSQL restore drill against the latest dump for `portal` or any broker `ate_*` prefix in `portal-pg-backups`:

```shell
scripts/backup-drill.sh pg-restore-drill [--db-prefix <portal|ate_<id>>] [--context <ctx>] [--namespace lots-cp] [--db portal_restore_drill]
```

This command fetches the latest `.dump` and `.sha256` for the selected `--db-prefix` (default `portal`) from SeaweedFS, verifies the SHA-256 digest, and restores into a scratch database inside `portal-postgres-0` as an ephemeral unprivileged `NOSUPERUSER` role. For `portal`, it verifies `schema_migrations` (`version >= 11`, `dirty = false`) and 5 core tables (`access_entries`, `portal_settings`, `session_meta`, `ended_sessions`, `app_grant_jtis`); for `ate_<id>`, it verifies at least one user table via `pg_tables` (scoped to schema `ateapi`). An `EXIT` trap drops the scratch database and role automatically, and protected names (`portal`, `postgres`, `template0`, `template1`, `portal_migrate`, `portal_app`, `portal_backup`, `portal_db_admin`, `model_gateway_app`, `public`, `pg_*`, `ate_*`) are rejected before contacting the cluster.

3. Export encrypted `user-vault` objects and a SeaweedFS bucket inventory manifest (optionally uploading to Cloud Storage):

```shell
scripts/backup-drill.sh seaweedfs-backup --out <dir> [--gcs gs://<bucket>/<prefix>] [--context <ctx>] [--namespace lots-cp]
```

This command writes `lots-seaweedfs-backup-<YYYYMMDD-HHMMSS>.tar.gz` and a matching `.sha256` sidecar without decrypting KEK material or printing S3 credentials.

4. Verify the integrity of an exported SeaweedFS backup archive offline:

```shell
scripts/backup-drill.sh seaweedfs-verify <archive>
```

This command verifies the archive `.sha256` sidecar, checks tar member safety, parses `manifest.json`, and confirms exact byte size and SHA-256 digest for every exported `user-vault` object.

## Worker Lifecycle and Cordon/Drain Webhook

Portal integrates natively with standard Kubernetes node maintenance (`kubectl cordon`, `kubectl drain`) and VM preemption or maintenance events without upstream Substrate modifications.

*   **K8s Cordon/Drain Reconciler & `PodReadinessGate`:** One Portal replica holds PostgreSQL advisory lock `lots-portal:worker-reconciler` and watches `Node.Spec.Unschedulable`. Cordoning a node patches `lots.dev/worker-schedulable=False` (`NodeCordoned`) on `lots-sessions` microVM worker pods and marks the Substrate worker `UNAVAILABLE`; uncordoning reverses both cleanly while preserving explicit Admin UI cordons (`AdminCordoned`).
*   **HTTPS `:9443` `MutatingWebhookConfiguration` (`ADR-028`, `ADR-042`):** On broker clusters, `k8s/broker/broker-gateway/worker-webhook.yaml` (`failurePolicy: Ignore`, scoped strictly to `lots-sessions` pods with `lots.dev/sandbox=microvm`) terminates TLS 1.3 on `broker-gateway:9443` using Substrate's auto-rotated 24h `servicedns.podcert.ate.dev/identity` `credential-bundle.pem`, while `lots-agent` watches live `servicedns` `ClusterTrustBundle`s to keep `caBundle` synchronized. On pod creation, the webhook injects the `lots.dev/worker-schedulable` readiness gate, a Kubernetes native sidecar (`spec.initContainers[]` with `restartPolicy: Always`, `WORKER_PRESTOP_SIDECAR_IMAGE` set to `${LOTS_AGENT_IMAGE}` running `drain-sentinel --mode=prestop` so brokers never pull `PORTAL_IMAGE`, `ADR-025`), and `ateworker` `lifecycle.preStop.httpGet` (`http://127.0.0.1:18089/prestop`) to run Phase A parallel `SuspendTask` evacuation before kubelet sends `SIGTERM` to `ateworker`.
*   **Worker PDB & `node-drain-sentinel` DaemonSet:** `k8s/broker/sessions/microvm/pdb.yaml` keeps at least `N-1` worker pods available (`maxUnavailable: 1`) during voluntary evictions. `k8s/broker/node-drain-sentinel/` runs `/lots-agent drain-sentinel --mode=daemon` (`${LOTS_AGENT_IMAGE}`, `pkg/brokerauth/drainsentinel`, `terminationGracePeriodSeconds: 90`, `ADR-025`) on broker nodes, watching GCP instance `preempted` / `maintenance-event` metadata and `SIGTERM` and calling broker-local `broker-gateway-sandbox:8088` `POST /internal/workers/drain-node`, where `broker-gateway` verifies the caller pod IP before forwarding a signed `drain_node` JWT claim to `portal` over `:443`.

## Local Verification Gates

Lots runs all verification locally via `Makefile` and `.githooks/pre-push` (zero `.github/workflows/` CI and zero `vX.Y.Z` Git tags). `session-base:vN` (and legacy `session:vN`) is an immutable OCI image tag only. Use `gmake` on macOS.

1. Install the local Git pre-push hook once per clone:

```shell
make hooks-install
```

2. Run the offline verification suites before pushing:

```shell
make test
make test-chokepoint
make test-e2e
make test-e2e-dev
make test-linux
make test-pg
```

*   `make test`: Runs Darwin-safe Go, Python, and Web checks.
*   `make test-chokepoint`: Runs `ADR-014`/`ADR-020`/`ADR-021`/`ADR-025` TLS 1.3 mTLS, outbound `revtunnel`, HA peer mesh, `kube-gateway`, OCI pull-through, and ES256 chokepoint E2E tests.
*   `make test-e2e`: Runs Portal Web Playwright browser specs against the in-memory API.
*   `make test-e2e-dev`: Builds `apps/portal/web/dist` and runs Playwright E2E specs against real Go `portal -dev`.
*   `make test-linux`: Runs full Linux `sandboxes/coding-agents` `cmd/` and PTY `-race` tests (native on Linux, `golang:1.27-bookworm` via Docker on macOS).
*   `make test-pg`: Runs Portal PostgreSQL 18 integration tests against `TEST_DATABASE_URL` or an ephemeral `postgres:18-alpine` Docker container.

## Teardown and Cleanup

Remove deployed Lots workloads from the active Kubernetes cluster after testing finishes.

> [!CAUTION]
> This command uninstalls all Lots control plane and broker workloads from the active Kubernetes cluster.

```shell
make stack-uninstall
```
