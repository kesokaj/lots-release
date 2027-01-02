#!/usr/bin/env bash
# Modular Kubernetes-agnostic install/uninstall CLI for Lots:
#   1 control-plane cluster (SeaweedFS S3, portal-postgres, model-gateway, ssh-gateway, kube-gateway, git-gateway, build-gateway, internal-proxy, cred-provider, lots-updater, portal UI, always-on LGTM, Zot, and always-on Caddy+oauth2-proxy)
#   N sandbox-broker clusters (adopted via Portal UI lots-agent or installed via Substrate/tasks/broker-gateway)
#
# Works identically on any Kubernetes cluster (K3s, kubeadm, GKE, EKS, AKS, bare metal).
#
# Usage:
#   scripts/platform.sh build [--skip-session] [--session-tag <vN>] [--force-session-tag] [--no-push] [--skip-login] [--short-sha <hex>] [--publish-channel <stable|canary>] [--requires-installer|--no-requires-installer] [--seq <N>] [--notes <text>]
#   scripts/platform.sh publish-session-base [--tag <vN>] [--image <REF_OR_TAR>] [--force-session-tag] [--no-push] [--skip-login] [--dry-run]
#   scripts/platform.sh install-seaweedfs | uninstall-seaweedfs
#   scripts/platform.sh install-portal [--allow-no-gcp-credentials] | uninstall-portal
#   scripts/platform.sh install-observability [--with-gcp-observability] | uninstall-observability
#   scripts/platform.sh install-ingress [--ingress-external-ip <IP>] | uninstall-ingress
#   scripts/platform.sh install-cp [--with-observability] [--with-gcp-observability] [--with-ingress] [--ingress-external-ip <IP>] [--with-cp-kube-access=disabled|view|admin] [--allow-no-gcp-credentials] [--no-addons] [--skip-session-seed]
#   scripts/platform.sh install-control-plane [flags]    (alias for install-cp)
#   scripts/platform.sh install-session-image [--tag vN] [--force-session-tag] [--with-addons|--no-addons|--addons-only] [--build-base] [--image REF_OR_TAR] [--repo NAME] [--context CTX] [--no-build] [--skip-if-exists] [--best-effort-addons] [--dry-run]
#   scripts/platform.sh build-golden-image --repo golden/<name> [--dockerfile PATH] [--context DIR] [--tag vN] [--platform PLAT] [--kube-context CTX] [--no-push] [--force-session-tag] [--dry-run]
#   scripts/platform.sh uninstall-control-plane
#   scripts/platform.sh install-substrate <broker-id> | uninstall-substrate <broker-id>
#   scripts/platform.sh install-taskd [<broker-id>|--standalone] | uninstall-taskd [<broker-id>|--standalone]
#   scripts/platform.sh install-broker-gateway <broker-id> [--bootstrap] [--no-register] | uninstall-broker-gateway <broker-id>
#   scripts/platform.sh install-broker <broker-id> [--no-register] | uninstall-broker <broker-id>
#   scripts/platform.sh install-local [flags] | uninstall-all
#   scripts/platform.sh prepare-broker <broker-id> [--out bundle.json]
#   scripts/platform.sh adopt-bundle <bundle.json>
#   scripts/platform.sh status
#
# Per-run image and runtime overrides (default to built digests in
# $LOTS_STATE_DIR/images.env or locked platform versions in versions.env):
# PORTAL_IMAGE, MODEL_GATEWAY_IMAGE, SSH_GATEWAY_IMAGE, KUBE_GATEWAY_IMAGE, GIT_GATEWAY_IMAGE,
# BUILD_GATEWAY_IMAGE, INTERNAL_PROXY_IMAGE, CRED_PROVIDER_IMAGE, SESSION_IMAGE,
# BROKER_GATEWAY_IMAGE, LOTS_CRI_CRED_PROVIDER_IMAGE, LOTS_AGENT_IMAGE,
# LOTS_UPDATER_IMAGE, TASKD_IMAGE, LOTS_RUNNER_VOLUME_IMAGE, ATEWORKER_MICROVM_IMAGE,
# SEAWEEDFS_IMAGE, POSTGRES_IMAGE, ZOT_IMAGE, BUILDKIT_IMAGE, LOKI_IMAGE,
# MIMIR_IMAGE, TEMPO_IMAGE, GRAFANA_IMAGE, OTEL_COLLECTOR_IMAGE, CADDY_IMAGE,
# OAUTH2_PROXY_IMAGE, KATA_VERSION, KATA_LINUX_AMD64_SHA256, KATA_LINUX_ARM64_SHA256,
# KATA_SUBSTRATE_LINUX_AMD64_SHA256, KATA_SUBSTRATE_LINUX_ARM64_SHA256,
# CLOUD_HYPERVISOR_VERSION, CLOUD_HYPERVISOR_LINUX_AMD64_SHA256, CLOUD_HYPERVISOR_LINUX_ARM64_SHA256,
# OTLP_UPSTREAM_ENDPOINT, IMAGE_PLATFORM, LOTS_BUILD_SHORT_SHA, PORTAL_UPSTREAM_IP,
# MICROVM_ASSET_ARCHES, SKIP_MICROVM_STAGE, WORKER_REPLICAS.
#
# Internal proxy egress controls (configured via config.env / stack.env):
# INTERNAL_ALLOWED_CIDRS, INTERNAL_DENIED_CIDRS, CLUSTER_POD_CIDR, CLUSTER_SERVICE_CIDR.
set -euo pipefail

# shellcheck source=lib.sh disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Non-secret per-instance settings resolved via CLI > config.env > stack.env > versions.env.
STATE_DIR="$(config_value LOTS_STATE_DIR)"
STATE_DIR="${STATE_DIR:-${HOME}/.lots}"
CP_CONTEXT="$(config_value CP_CONTEXT)"
CP_CONTEXT="${CP_CONTEXT:-$(kubectl config current-context 2>/dev/null || true)}"
BROKER_CONTEXT="$(config_value BROKER_CONTEXT)"
PROJECT_ID="$(config_value PROJECT_ID)"
PROJECT_ID="${PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
readonly DEFAULT_IMAGE_REGISTRY="ghcr.io/kesokaj/lots-release"
readonly DEFAULT_SESSION_IMAGE_REGISTRY="zot.lots-cp.svc.cluster.local:5000/golden"

IMAGE_REGISTRY="$(config_value IMAGE_REGISTRY)"
SESSION_IMAGE_REGISTRY="$(config_value SESSION_IMAGE_REGISTRY)"
LOTS_OCI_SOURCE_URL="$(config_value LOTS_OCI_SOURCE_URL)"
SESSION_IMAGE_TAG="$(config_value SESSION_IMAGE_TAG)"
SESSION_IMAGE_TAG="${SESSION_IMAGE_TAG:-v10}"
SESSION_BASE_UPSTREAM_IMAGE="$(config_value SESSION_BASE_UPSTREAM_IMAGE)"
INSTALL_SESSION_ADDONS="$(config_value INSTALL_SESSION_ADDONS)"
INSTALL_SESSION_ADDONS="${INSTALL_SESSION_ADDONS:-1}"
OCI_ALLOWED_REALM_HOSTS="$(config_value OCI_ALLOWED_REALM_HOSTS)"
OCI_ALLOWED_BLOB_REDIRECT_HOSTS="$(config_value OCI_ALLOWED_BLOB_REDIRECT_HOSTS)"
IMAGE_PLATFORM="${IMAGE_PLATFORM:-}"
GCP_CREDENTIALS_FILE="$(config_value GCP_CREDENTIALS_FILE)"
ALLOW_NO_GCP_CREDENTIALS="$(config_value ALLOW_NO_GCP_CREDENTIALS)"
ALLOW_NO_GCP_CREDENTIALS="${ALLOW_NO_GCP_CREDENTIALS:-0}"
OTEL_GCP_SA_EMAIL="$(config_value OTEL_GCP_SA_EMAIL)"
OTLP_UPSTREAM_ENDPOINT="$(config_value OTLP_UPSTREAM_ENDPOINT)"
PORTAL_UPSTREAM_URL="$(config_value PORTAL_UPSTREAM_URL)"
BROKER_ENDPOINT_URL="$(config_value BROKER_ENDPOINT_URL)"
TASK_IMAGE_REPOS="$(config_value TASK_IMAGE_REPOS)"
PORTAL_DOMAIN="$(config_value PORTAL_DOMAIN)"
BROKER_DOMAIN="$(config_value BROKER_DOMAIN)"
APP_DOMAIN="$(config_value APP_DOMAIN)"
CADDY_DNS_PROVIDER="$(config_value CADDY_DNS_PROVIDER)"
CADDY_ACME_EMAIL="$(config_value CADDY_ACME_EMAIL)"
CADDY_ACME_GCP_PROJECT="$(config_value CADDY_ACME_GCP_PROJECT)"
OAUTH_CLIENT_ID="$(config_value OAUTH_CLIENT_ID)"
OIDC_ISSUER_URL="$(config_value OIDC_ISSUER_URL)"
OAUTH_ALLOWED_EMAILS="$(config_value OAUTH_ALLOWED_EMAILS)"
OAUTH_ALLOWED_DOMAINS="$(config_value OAUTH_ALLOWED_DOMAINS)"
ADMIN_EMAILS="$(config_value ADMIN_EMAILS)"
UPDATE_BUNDLE_JWKS_FILE="$(config_value UPDATE_BUNDLE_JWKS_FILE)"

# Non-secret operational defaults come from stack.env (loaded via scripts/lib.sh).
SESSION_BUDGET_USD="${SESSION_BUDGET_USD:-0}"
MAX_SESSIONS="${MAX_SESSIONS:-1000}"
IDLE_SUSPEND_SECONDS="${IDLE_SUSPEND_SECONDS:-900}"
AWAKE_PER_PERSON="${AWAKE_PER_PERSON:-10}"
SESSIONS_PER_PERSON="${SESSIONS_PER_PERSON:-100}"
WORKER_REPLICAS="${WORKER_REPLICAS:-}"
SNAPSHOT_FIDELITY="${SNAPSHOT_FIDELITY:-MEMORY}"
OBS_RETENTION="${OBS_RETENTION:-168h}"
CLUSTER_POD_CIDR="${CLUSTER_POD_CIDR:-10.244.0.0/16}"
CLUSTER_SERVICE_CIDR="${CLUSTER_SERVICE_CIDR:-10.96.0.0/12}"
INTERNAL_ALLOWED_CIDRS="${INTERNAL_ALLOWED_CIDRS:-10.0.0.0/8,172.16.0.0/12,192.168.0.0/16}"
INTERNAL_DENIED_CIDRS="${INTERNAL_DENIED_CIDRS:-}"
KUBE_ACCESS_MAX_TTL_SECONDS="${KUBE_ACCESS_MAX_TTL_SECONDS:-604800}"
KUBE_ACCESS_CP_MODE="${KUBE_ACCESS_CP_MODE:-admin}"
UPDATE_CHANNEL="${UPDATE_CHANNEL:-stable}"

# Platform stack versions and container digests come from versions.env (loaded
# via scripts/lib.sh; override via config.env or CLI env vars if mirrored).
SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-${SUBSTRATE_VERSION_DEFAULT}}"
SUBSTRATE_COMMIT="${SUBSTRATE_COMMIT:-${SUBSTRATE_COMMIT_DEFAULT}}"
SEAWEEDFS_IMAGE="${SEAWEEDFS_IMAGE:?set in versions.env}"
POSTGRES_IMAGE="${POSTGRES_IMAGE:?set in versions.env}"
ZOT_IMAGE="${ZOT_IMAGE:?set in versions.env}"
BUILDKIT_IMAGE="${BUILDKIT_IMAGE:?set in versions.env}"
LOKI_IMAGE="${LOKI_IMAGE:?set in versions.env}"
MIMIR_IMAGE="${MIMIR_IMAGE:?set in versions.env}"
TEMPO_IMAGE="${TEMPO_IMAGE:?set in versions.env}"
GRAFANA_IMAGE="${GRAFANA_IMAGE:?set in versions.env}"
OTEL_COLLECTOR_IMAGE="${OTEL_COLLECTOR_IMAGE:?set in versions.env}"
CADDY_IMAGE="${CADDY_IMAGE:?set in versions.env}"
OAUTH2_PROXY_IMAGE="${OAUTH2_PROXY_IMAGE:?set in versions.env}"
ATEWORKER_MICROVM_IMAGE="${ATEWORKER_MICROVM_IMAGE:?set in versions.env}"

readonly py_dotenv="${ROOT}/scripts/lib/dotenv.py"
readonly py_seaweedfs="${ROOT}/scripts/lib/seaweedfs.py"
readonly py_brokers="${ROOT}/scripts/lib/brokers.py"
readonly py_k8s="${ROOT}/scripts/lib/k8s_helpers.py"
readonly py_oci_push="${ROOT}/scripts/lib/oci_push.py"
readonly cp_patches="${ROOT}/k8s/control-plane/patches"
readonly broker_substrate_dir="${ROOT}/k8s/broker/substrate"

usage() {
  cat <<'EOF'
Lots Kubernetes-agnostic platform installer (K3s, kubeadm, GKE, EKS, AKS, bare metal)

Commands:
  build [flags]                         Build and push the 14 platform images (:<shortsha>) to IMAGE_REGISTRY (ADR-025/ADR-030/ADR-039; external SESSION_IMAGE_REGISTRY optional)
      --skip-session                    Reuse existing digest-pinned SESSION_IMAGE when targeting an external SESSION_IMAGE_REGISTRY
      --session-tag <vN>                Override immutable sequential OCI tag for session-base (must match ^v[1-9][0-9]*$)
      --force-session-tag               Attempt to push session-base:vN even if remote tag has a different digest
      --no-push                         Build images locally without remote login, manifest inspect, push, or rewriting images.env (implies --skip-login)
      --skip-login                      Skip transient OCI registry login and preserve caller DOCKER_CONFIG (for pre-authenticated short-lived tokens; cannot combine with --publish-channel)
      --short-sha <hex>                 Explicit 7-40 lowercase hex build tag (or LOTS_BUILD_SHORT_SHA) when .git is absent (cannot combine with --publish-channel)
      --publish-channel <stable|canary> Sign and push <IMAGE_REGISTRY>/bundle:<channel> via apps/lots-updater/cmd/lots-bundle (requires UPDATE_BUNDLE_SIGNING_KEY_FILE)
      --requires-installer              Mark published bundle as requiring manual install-cp (overrides git diff auto-detection)
      --no-requires-installer           Mark published bundle as not requiring manual install-cp (overrides git diff auto-detection)
      --seq <N>                         Explicit monotonic release bundle sequence (default: 0 = auto-increment from remote, 1 on 404)
      --notes <text>                    Optional release notes (<= 512 bytes) for published bundle
  publish-session-base [flags]          Publish redistributable OSS session-base:vN to IMAGE_REGISTRY (ADR-040)
      --tag <vN>                        Sequential session tag (default: SESSION_IMAGE_TAG or v10)
      --image <REF_OR_TAR>              Existing linux/amd64 OCI/docker-save tar or Docker image ref to publish
      --force-session-tag               Overwrite an existing remote session-base:<tag> even if remote digest differs
      --no-push                         Build/tag locally without remote login, push, or rewriting images.env
      --skip-login                      Skip isolated transient OCI registry login and preserve caller DOCKER_CONFIG
      --dry-run                         Print planned publish ref without pushing or mutating images.env
  install-session-image [flags]         Seed golden session-base from public GHCR (zero Docker) and build/push local addons into CP Zot (ADR-040)
      --tag <vN>                        Sequential session tag (default: SESSION_IMAGE_TAG or v10)
      --force-session-tag               Overwrite an existing Zot <repo>:<tag> even if remote digest differs
      --with-addons                     Build and push golden/session-addons-{chrome,agents}:<tag> (default on for golden/session-base)
      --no-addons                       Skip building/pushing local proprietary addons (base OSS session image only)
      --addons-only                     Build and push only golden/session-addons-{chrome,agents}:<tag>
      --build-base                      Build session-base locally from sandboxes/coding-agents/Dockerfile instead of mirroring upstream GHCR
      --image <REF_OR_TAR>              Pre-built OCI/docker-save tar path or image ref to push as base
      --repo <NAME>                     Target Zot repository path (default: golden/session-base)
      --context <CTX>                   Control-plane kubectl context (default: CP_CONTEXT)
      --no-build                        Skip docker buildx build and push --image or existing local image
      --skip-if-exists                  Skip targets already present in CP Zot (idempotent first-install seeding)
      --best-effort-addons              Warn with make install-session-addons hint instead of failing when Docker is unavailable
      --dry-run                         Print planned commands without mutating Zot, images.env, or cluster
  build-golden-image [flags]            Build a custom golden Dockerfile and push it into CP Zot golden/<name>:<tag> (ADR-040)
      --repo <golden/name>              Target CP Zot repository path (required, must start with golden/)
      --dockerfile <PATH>               Path to custom Dockerfile (default: ./Dockerfile)
      --context <DIR>                   Docker build context directory (default: directory containing --dockerfile)
      --tag <vN>                        Sequential golden tag (default: v1)
      --platform <PLAT>                 Target platform (default: linux/amd64)
      --kube-context <CTX>              Control-plane kubectl context (default: CP_CONTEXT)
      --no-push                         Build locally without pushing to CP Zot
      --force-session-tag               Overwrite an existing Zot <repo>:<tag> even if remote digest differs
      --dry-run                         Print planned build and push commands without mutating Zot
  install-seaweedfs                     Install SeaweedFS S3 object store on the control-plane cluster
  uninstall-seaweedfs                   Remove SeaweedFS S3 resources from the control-plane cluster
  install-portal [flags]                Install portal, lots-updater, model-gateway, ssh-gateway, kube-gateway, git-gateway, build-gateway, internal-proxy, cred-provider, lots-builders, secrets, and control-plane NetworkPolicy
      --allow-no-gcp-credentials        Allow missing GCP_CREDENTIALS_FILE when PROJECT_ID is set (GCE VM metadata / Workload Identity / offline 503 mode)
  uninstall-portal                      Remove portal, lots-updater, model-gateway, ssh-gateway, kube-gateway, git-gateway, build-gateway, internal-proxy, and cred-provider resources from the control-plane cluster
  install-observability [flags]         Install S3-backed Loki + Mimir + Tempo + Grafana + OTel Collector
      --with-gcp-observability          Enable additive gcp.yaml OTLP copy to telemetry.googleapis.com:443
  uninstall-observability               Remove observability stack from the control-plane cluster
  install-ingress [flags]               Install Caddy auto-HTTPS + BROKER_DOMAIN mTLS + oauth2-proxy Google OAuth ingress
      --ingress-external-ip <IP>        Bind svc/caddy (and pin caddy-0 via lots.dev/ingress=true) to an explicit node IP
  uninstall-ingress                     Remove Caddy and oauth2-proxy ingress resources
  install-cp [flags]                    Install full control plane into CP_CONTEXT (always includes Caddy ingress + local LGTM; alias: install-control-plane)
      --with-observability              Backwards-compatible no-op (S3-backed LGTM + OTel Collector is always installed per ADR-038)
      --with-gcp-observability          Include additive GCP OTLP copy to telemetry.googleapis.com:443
      --with-ingress                    Backwards-compatible no-op (Caddy auto-HTTPS + BROKER_DOMAIN mTLS + oauth2-proxy is always installed per ADR-038)
      --ingress-external-ip <IP>        Bind svc/caddy and svc/ssh-gateway to an explicit externalIP and pin caddy-0 to lots.dev/ingress=true
      --with-cp-kube-access=disabled|view|admin
                                        Direct Control Plane kube-gateway access mode (default: admin, super_admin-only per ADR-038)
      --allow-no-gcp-credentials        Allow missing GCP_CREDENTIALS_FILE when PROJECT_ID is set (GCE VM metadata / Workload Identity / offline 503 mode)
      --no-addons                       Skip building/pushing local proprietary addons during first-install CP Zot seeding (or INSTALL_SESSION_ADDONS=0)
      --skip-session-seed               Skip automatic first-install CP Zot golden session-base and addon seeding
  install-control-plane [flags]         Alias for install-cp
  uninstall-control-plane               Remove the control-plane namespace
  install-substrate <broker-id>         Install Agent Substrate (ate-setup), S3 snapshots, and microVM WorkerPool
  uninstall-substrate <broker-id>       Remove Substrate and session namespaces from a broker cluster
  install-taskd [<broker-id>|--standalone]
                                        Install Lots taskd (apps/taskd) on a broker cluster (k8s/broker/taskd) or standalone cluster (k8s/standalone/taskd)
  uninstall-taskd [<broker-id>|--standalone]
                                        Remove taskd namespace from a broker or standalone cluster
  install-broker-gateway <broker-id>    Install broker-gateway TLS endpoint and register with control plane
      --bootstrap                       Deploy PG-tunnel-only bootstrap mode without Substrate podCertificate mounts
      --no-register                     Skip control-plane broker_allowlist enrollment and broker DB provisioning
  uninstall-broker-gateway <broker-id>  Remove lots-broker-gateway namespace from a broker cluster
  install-broker <broker-id>            Install full broker stack (2-step broker-gateway bootstrap, Substrate, taskd) and register
  prepare-broker <broker-id> [--out F] [--enrolled]
                                        Bootstrap broker-gateway and export a portable JSON adopt bundle; pass --enrolled after CP adopt-bundle/enroll-broker
  adopt-bundle <bundle.json>            Persist a prepared broker bundle into the control plane and reload portal
  uninstall-broker <broker-id>          Unregister and completely remove a sandbox broker cluster
  install-local [flags]                 Single-cluster combined install (control plane + co-located broker in ONE cluster)
  uninstall-all                         Remove all registered sandbox brokers, the control plane, and local state
  status                                Show control-plane URL, secrets location, and registered brokers

Environment variables:
  PROJECT_ID / GOOGLE_CLOUD_PROJECT     Optional GCP project for Google OIDC, Vertex AI, and --with-gcp-observability (ADR-036 / ADR-039; never derives GAR)
  IMAGE_REGISTRY                        OCI registry prefix for the 14 platform images + signed bundles (default: ghcr.io/kesokaj/lots-release)
  SESSION_IMAGE_REGISTRY                OCI registry prefix for session-base:vN and golden images (default: zot.lots-cp.svc.cluster.local:5000/golden)
  GHCR_TOKEN                            Optional GHCR write:packages token for `build` pushes to ghcr.io (secret; belongs in config.env; falls back to GITHUB_TOKEN or `gh auth token`)
  LOTS_OCI_SOURCE_URL                   Optional org.opencontainers.image.source label URL (defaults to https://github.com/kesokaj/lots-release only for ghcr.io/kesokaj/lots-release)
  SESSION_IMAGE_TAG                     Immutable sequential OCI tag for session-base:vN (default: v10 from versions.env; not a Git tag)
  CP_CONTEXT                            kubectl context for the control-plane cluster (default: current context)
  BROKER_CONTEXT                        kubectl context for the target sandbox-broker cluster
  GCP_CREDENTIALS_FILE                  SA JSON key file (e.g. ~/.lots/model-gateway-key.json) mounted into model-gateway (required when PROJECT_ID is set unless ALLOW_NO_GCP_CREDENTIALS=1)
  ALLOW_NO_GCP_CREDENTIALS              Set to 1 to allow missing GCP_CREDENTIALS_FILE when PROJECT_ID is set (GCE VM metadata / Workload Identity / offline 503 mode)
  LOTS_STATE_DIR                        Local state directory (default: ~/.lots)
  OBS_RETENTION                         Retention window for Loki, Mimir, and Tempo in integer hours (default: 168h)
  OTEL_GCP_SA_EMAIL                     Optional Workload Identity GSA email for otel-collector (--with-gcp-observability)
  WORKER_REPLICAS                       Optional override for legacy install-substrate warm microVM worker pods (auto-detects eligible nodes, fallback: 1)
  INTERNAL_ALLOWED_CIDRS                Optional comma-separated private CIDRs reachable from internal-proxy in Internal mode (default: 10.0.0.0/8,172.16.0.0/12,192.168.0.0/16)
  INTERNAL_DENIED_CIDRS                 Optional comma-separated extra CIDRs excluded from internal-proxy egress (cluster Pod/Service/Node CIDRs are excluded automatically)
  CLUSTER_POD_CIDR                      Kubernetes Pod CIDR fallback excluded from internal-proxy egress (default: 10.244.0.0/16)
  CLUSTER_SERVICE_CIDR                  Kubernetes Service CIDR fallback excluded from internal-proxy egress (default: 10.96.0.0/12)
  KUBE_ACCESS_MAX_TTL_SECONDS           Maximum TTL in seconds for issued kubeconfig tokens (default: 604800)
  KUBE_ACCESS_CP_MODE                   Direct Control Plane kube-gateway access mode: disabled, view, or admin (default: admin, super_admin-only per ADR-038)
  UPDATE_BUNDLE_SIGNING_KEY_FILE        Operator-held ES256 private key PEM for build --publish-channel (secret; belongs in config.env)
  UPDATE_BUNDLE_JWKS_FILE               Pinned public JWKS JSON installed as ConfigMap/lots-update-bundle-jwks on the Control Plane
  UPDATE_CHANNEL                        Default release bundle channel: stable or canary (default: stable)
  PORTAL_DOMAIN, BROKER_DOMAIN, APP_DOMAIN, CADDY_DNS_PROVIDER, CADDY_ACME_EMAIL, CADDY_ACME_GCP_PROJECT
  CLOUDFLARE_API_TOKEN, OAUTH_CLIENT_ID, OAUTH_CLIENT_SECRET, OIDC_ISSUER_URL, OAUTH_ALLOWED_EMAILS, OAUTH_ALLOWED_DOMAINS, ADMIN_EMAILS
                                        Ingress, BROKER_DOMAIN mTLS, wildcard DNS-01 ACME & OIDC settings for --with-ingress (secrets belong in config.env)
EOF
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"
}

validate_ip_address() {
  local label="$1" raw="${2:-}"
  [[ -n "$raw" ]] || die "missing ${label}: expected a valid IPv4 or IPv6 address"
  python3 -c '
import ipaddress, sys
print(str(ipaddress.ip_address(sys.argv[1])))
' "$raw" 2>/dev/null || die "invalid ${label} '${raw}': must be a valid IPv4 or IPv6 address"
}

resolve_local_node_ip() {
  local ctx="${1:-$CP_CONTEXT}" ip=""
  [[ -n "$ctx" ]] || return 0
  ip="$(kubectl --context "$ctx" get nodes -l node-role.kubernetes.io/control-plane \
    -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)"
  ip="${ip%% *}"
  if [[ -z "$ip" ]]; then
    ip="$(kubectl --context "$ctx" get nodes \
      -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)"
    ip="${ip%% *}"
  fi
  if [[ -n "$ip" ]]; then
    printf '%s\n' "$ip"
  fi
}

validate_broker_id() {
  local LC_ALL=C
  local bid="${1:-}" cmd_hint="${2:-install-broker}"
  [[ "$bid" != *$'\n'* && "$bid" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] ||
    die "usage: scripts/platform.sh ${cmd_hint} <broker-id> (lowercase RFC 1123 label, 1..32 chars)"
  sanitize_broker_db_id "$bid" >/dev/null
}

# sanitize_broker_db_id mirrors apps/portal/internal/pgadmin.SanitizeBrokerDBID.
sanitize_broker_db_id() {
  local LC_ALL=C
  local raw="${1:-}" normalized=""
  normalized="${raw#"${raw%%[![:space:]]*}"}"
  normalized="${normalized%"${normalized##*[![:space:]]}"}"
  normalized="$(printf '%s' "$normalized" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  normalized="${normalized//-/_}"
  [[ -n "$normalized" ]] || die "invalid broker ID: empty"
  [[ "$normalized" != *$'\n'* && "$normalized" =~ ^[a-z0-9_]{1,32}$ ]] ||
    die "invalid broker ID '${raw}': must match ^[a-z0-9_]{1,32}$ after sanitization"
  [[ "$normalized" != pg_* ]] ||
    die "invalid broker ID '${raw}': uses reserved pg_ prefix"
  [[ "$normalized" != *_owner && "$normalized" != *_rw ]] ||
    die "invalid broker ID '${raw}': uses reserved _owner/_rw suffix"
  case "$normalized" in
    control_plane|portal|postgres|template0|template1|public|portal_app|portal_migrate|portal_backup|portal_db_admin|model_gateway_app)
      die "invalid broker ID '${raw}': reserved database/role name"
      ;;
  esac
  printf '%s\n' "$normalized"
}

resolve_broker_context() {
  local bid="$1"
  local bdir="$STATE_DIR/brokers/$bid"
  local ctx="${BROKER_CONTEXT:-}"
  if [[ -z "$ctx" && -f "$bdir/context" ]]; then
    ctx="$(<"$bdir/context")"
  fi
  printf '%s\n' "$ctx"
}

rand_hex() {
  openssl rand -hex "${1:-32}"
}

ensure_state_dir() {
  mkdir -p "$STATE_DIR/secrets" "$STATE_DIR/brokers"
  chmod 700 "$STATE_DIR" "$STATE_DIR/secrets" "$STATE_DIR/brokers"
}

ensure_secret_file() {
  local path="$1" bytes="${2:-32}"
  if [[ ! -s "$path" ]]; then
    (
      umask 077
      printf '%s' "$(rand_hex "$bytes")" >"$path"
    )
    chmod 600 "$path"
  fi
}

ensure_base64_secret_file() {
  local path="$1" bytes="${2:-32}"
  if [[ ! -s "$path" ]]; then
    (
      umask 077
      openssl rand -base64 "$bytes" | tr -d '\r\n' >"$path"
    )
  fi
  chmod 600 "$path"
}

ensure_oauth_cookie_secret() {
  local path="$1"
  if [[ ! -s "$path" ]]; then
    (
      umask 077
      openssl rand -base64 32 | tr '+/' '-_' | tr -d '\n' >"$path"
    )
    chmod 600 "$path"
  fi
}

_normalize_control_plane_origin() {
  local LC_ALL=C
  local raw="$1" require_https="${2:-0}" lower="" rest="" host="" port=""
  local host_re='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$'
  (( ${#raw} <= 2048 )) ||
    die "invalid control-plane URL (exceeds 2048-byte limit)"
  [[ "$raw" =~ ^[[:graph:]]+$ ]] ||
    die "invalid control-plane URL (whitespace or control characters not allowed)"
  lower="${raw,,}"
  if [[ "$lower" == http://* ]]; then
    die "invalid control-plane URL (http:// is not allowed, use https://)"
  fi
  if [[ "$lower" == *://* ]]; then
    [[ "$lower" == https://* ]] ||
      die "invalid control-plane URL (must use https://)"
    rest="${lower#https://}"
  elif (( require_https )); then
    die "invalid LOTS_CONTROL_PLANE_URL (must start with https://)"
  else
    rest="$lower"
  fi
  if [[ "$rest" == */ ]]; then
    rest="${rest%/}"
  fi
  if [[ "$rest" == */* || "$rest" == *\?* || "$rest" == *#* || "$rest" == *@* ]]; then
    die "invalid control-plane URL (must be an https:// origin without userinfo, path, query, or fragment)"
  fi
  if [[ "$rest" == *:* ]]; then
    host="${rest%%:*}"
    port="${rest#*:}"
    if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
      die "invalid port in control-plane URL"
    fi
    if [[ "$port" == "443" ]]; then
      port=""
    fi
  else
    host="$rest"
  fi
  if [[ -z "$host" || ${#host} -gt 253 || "$host" == .* || "$host" == *. || "$host" == *..* || ! "$host" =~ $host_re ]]; then
    die "invalid host in control-plane URL"
  fi
  if [[ -n "$port" ]]; then
    printf 'https://%s:%s\n' "$host" "$port"
  else
    printf 'https://%s\n' "$host"
  fi
}

resolve_control_plane_url() {
  if (( $# > 0 )) && [[ -n "${1:-}" ]]; then
    _normalize_control_plane_origin "$1" 0
    return 0
  fi
  if [[ -n "${LOTS_CONTROL_PLANE_URL:-}" ]]; then
    _normalize_control_plane_origin "$LOTS_CONTROL_PLANE_URL" 1
    return 0
  fi
  if [[ -n "${PORTAL_DOMAIN:-}" ]]; then
    _normalize_control_plane_origin "$PORTAL_DOMAIN" 0
    return 0
  fi
}

export_control_plane_url() {
  local cp_url=""
  if (( $# > 0 )) && [[ -n "${1:-}" ]]; then
    cp_url="$(resolve_control_plane_url "$1")"
  else
    cp_url="$(resolve_control_plane_url)"
  fi
  if [[ -n "$cp_url" ]]; then
    LOTS_CONTROL_PLANE_URL="$cp_url"
    export LOTS_CONTROL_PLANE_URL
  fi
}

_kustomize_stdin_with_overlay() {
  local overlay="$1"
  (
    umask 077
    local tmp_dir=""
    tmp_dir="$(mktemp -d)" || exit 1
    chmod 700 "$tmp_dir" || { rm -rf "$tmp_dir" 2>/dev/null || true; exit 1; }
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true' EXIT
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true; exit 130' INT
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true; exit 143' TERM
    cat >"$tmp_dir/all.yaml"
    if [[ ! -s "$tmp_dir/all.yaml" ]]; then
      exit 0
    fi
    printf 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources:\n- all.yaml\n%s\n' \
      "$overlay" >"$tmp_dir/kustomization.yaml"
    kubectl kustomize "$tmp_dir"
  )
}

annotate_k8s_stdin() {
  local LC_ALL=C
  local cp_url="" overlay=""
  cp_url="$(resolve_control_plane_url)"
  if [[ -n "$cp_url" ]]; then
    cp_url="$(_normalize_control_plane_origin "$cp_url" 1)"
  fi
  overlay=$'commonAnnotations:\n  lots.dev/managed-by: lots'
  if [[ -n "$cp_url" ]]; then
    overlay+=$'\n  lots.dev/control-plane: "'"${cp_url}"'"'
  fi
  _kustomize_stdin_with_overlay "$overlay"
}

apply_k8s_annotated() {
  local ctx="$1"
  annotate_k8s_stdin | kubectl --context "$ctx" apply -f -
}

inject_deployment_control_plane_env_stdin() {
  local LC_ALL=C
  local deploy_name="$1" container_name="$2" ns="$3" cp_url="" overlay=""
  local dns_label_re='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
  [[ "$deploy_name" =~ $dns_label_re ]] ||
    die "invalid deployment name for control-plane env injection: ${deploy_name}"
  [[ "$container_name" =~ $dns_label_re ]] ||
    die "invalid container name for control-plane env injection: ${container_name}"
  [[ "$ns" =~ $dns_label_re ]] ||
    die "invalid namespace for control-plane env injection: ${ns}"
  cp_url="$(resolve_control_plane_url)"
  if [[ -z "$cp_url" ]]; then
    cat
    return 0
  fi
  cp_url="$(_normalize_control_plane_origin "$cp_url" 1)"
  overlay="$(cat <<EOF
patches:
- patch: |-
    apiVersion: apps/v1
    kind: Deployment
    metadata:
      name: ${deploy_name}
      namespace: ${ns}
    spec:
      template:
        spec:
          containers:
          - name: ${container_name}
            env:
            - name: LOTS_CONTROL_PLANE_URL
              value: "${cp_url}"
EOF
)"
  _kustomize_stdin_with_overlay "$overlay"
}

has_colocated_cp_otel() {
  local ctx="$1" rc=0
  (
    local LC_ALL=C
    export LC_ALL
    umask 077
    local err_file="" comp="" err_msg="" trimmed_err="" safe_err=""
    err_file="$(mktemp)" || {
      printf '%s\n' "unable to create temp file while checking colocated cp-otel on ${ctx}" >&2
      exit 2
    }
    trap 'rm -f "$err_file" 2>/dev/null || true' EXIT
    trap 'rm -f "$err_file" 2>/dev/null || true; exit 130' INT
    trap 'rm -f "$err_file" 2>/dev/null || true; exit 143' TERM

    local spec="" ns="" kind="" name="" want_res_nf="" want_ns_nf=""
    for spec in \
      'otel-system|deployment|otel-collector|Error from server (NotFound): deployments.apps "otel-collector" not found|Error from server (NotFound): namespaces "otel-system" not found' \
      'otel-logs|daemonset|otel-collector-logs|Error from server (NotFound): daemonsets.apps "otel-collector-logs" not found|Error from server (NotFound): namespaces "otel-logs" not found'
    do
      IFS='|' read -r ns kind name want_res_nf want_ns_nf <<<"$spec"
      if comp="$(kubectl --context "$ctx" -n "$ns" get "$kind" "$name" \
        -o jsonpath='{.metadata.labels.lots\.dev/component}' 2>"$err_file")"; then
        if [[ "$comp" == "cp-otel" ]]; then
          exit 0
        fi
        continue
      fi
      err_msg="$(<"$err_file")"
      trimmed_err="$err_msg"
      while [[ "$trimmed_err" == *$'\n' || "$trimmed_err" == *$'\r' ]]; do
        trimmed_err="${trimmed_err%?}"
      done
      if [[ "$trimmed_err" == "$want_res_nf" || "$trimmed_err" == "$want_ns_nf" ]]; then
        continue
      fi
      safe_err="$(printf '%s' "${err_msg:-kubectl exited non-zero}" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
      printf '%s\n' "failed to inspect ${ns}/${kind}/${name} on ${ctx}: ${safe_err:-kubectl exited non-zero}" >&2
      exit 2
    done
    exit 1
  ) || rc=$?
  if (( rc == 0 )); then
    return 0
  elif (( rc == 1 )); then
    return 1
  fi
  die "failed to check colocated cp-otel workloads on ${ctx}"
}

delete_lots_owned_namespace() {
  local ctx="$1" ns="$2"
  shift 2
  local rc=0
  (
    local LC_ALL=C
    export LC_ALL
    umask 077
    local err_file="" ns_json="" err_msg="" trimmed_err="" safe_err="" py_rc=0
    err_file="$(mktemp)" || {
      warn "unable to create temp file while checking ownership of namespace ${ns} on ${ctx}; skipping deletion"
      exit 1
    }
    trap 'rm -f "$err_file" 2>/dev/null || true' EXIT
    trap 'rm -f "$err_file" 2>/dev/null || true; exit 130' INT
    trap 'rm -f "$err_file" 2>/dev/null || true; exit 143' TERM

    if ns_json="$(kubectl --context "$ctx" get namespace "$ns" -o json 2>"$err_file")"; then
      if python3 -c '
import json, sys
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(2)
if not isinstance(doc, dict):
    sys.exit(2)
meta = doc.get("metadata")
if not isinstance(meta, dict):
    sys.exit(2)
ann = meta.get("annotations")
lbl = meta.get("labels")
owned = (
    (isinstance(ann, dict) and ann.get("lots.dev/managed-by") == "lots")
    or (isinstance(lbl, dict) and lbl.get("app.kubernetes.io/part-of") == "lots")
)
sys.exit(0 if owned else 1)
' <<<"$ns_json"; then
        exit 0
      else
        py_rc=$?
        if (( py_rc == 1 )); then
          warn "skipping deletion of namespace ${ns} on ${ctx}: missing lots.dev/managed-by=lots annotation or app.kubernetes.io/part-of=lots label"
          exit 1
        fi
        printf '%s\n' "failed to parse namespace ${ns} metadata JSON on ${ctx}" >&2
        exit 2
      fi
    fi
    err_msg="$(<"$err_file")"
    trimmed_err="$err_msg"
    while [[ "$trimmed_err" == *$'\n' || "$trimmed_err" == *$'\r' ]]; do
      trimmed_err="${trimmed_err%?}"
    done
    if [[ "$trimmed_err" == "Error from server (NotFound): namespaces \"${ns}\" not found" ]]; then
      exit 1
    fi
    safe_err="$(printf '%s' "${err_msg:-kubectl exited non-zero}" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
    printf '%s\n' "failed to inspect namespace ${ns} on ${ctx}: ${safe_err:-kubectl exited non-zero}" >&2
    exit 2
  ) || rc=$?
  if (( rc == 0 )); then
    kubectl --context "$ctx" delete namespace "$ns" --ignore-not-found "$@"
    return 0
  elif (( rc == 1 )); then
    return 0
  fi
  die "failed to verify ownership of namespace ${ns} on ${ctx}"
}

apply_secret_from_files() {
  local ctx="$1" ns="$2" name="$3"
  shift 3
  if declare -F export_control_plane_url >/dev/null; then
    export_control_plane_url
  fi
  python3 "$py_k8s" secret-from-files "$ns" "$name" "$@" |
    kubectl --context "$ctx" apply -f -
}

ensure_k8s_hex_secret() {
  local ctx="$1" ns="$2" name="$3" key="$4" path="$5" bytes="${6:-32}"
  if kubectl --context "$ctx" -n "$ns" get secret "$name" >/dev/null 2>&1; then
    return 0
  fi
  ensure_secret_file "$path" "$bytes"
  apply_secret_from_files "$ctx" "$ns" "$name" "${key}=${path}"
}

ensure_ssh_gateway_host_key_secret() {
  local ctx="$1"
  if kubectl --context "$ctx" -n lots-cp get secret ssh-gateway-host-key >/dev/null 2>&1; then
    return 0
  fi
  local key_path="$STATE_DIR/secrets/ssh_host_ed25519_key"
  if [[ ! -s "$key_path" ]]; then
    command -v ssh-keygen >/dev/null 2>&1 || die "missing required tool: ssh-keygen"
    local tmp_dir=""
    tmp_dir="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$tmp_dir'" RETURN
    (
      umask 077
      ssh-keygen -q -t ed25519 -N "" -C "lots-ssh-gateway" -f "${tmp_dir}/ssh_host_ed25519_key"
    )
    chmod 600 "${tmp_dir}/ssh_host_ed25519_key"
    mv "${tmp_dir}/ssh_host_ed25519_key" "$key_path"
    if [[ -f "${tmp_dir}/ssh_host_ed25519_key.pub" ]]; then
      mv "${tmp_dir}/ssh_host_ed25519_key.pub" "${key_path}.pub"
    fi
  fi
  kubectl --context "$ctx" -n lots-cp create secret generic ssh-gateway-host-key \
    --from-file="ssh_host_ed25519_key=${key_path}" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
}

resolve_broker_servicedns_webhook_ca_b64() {
  local ctx="$1" ctb_json="" ca_b64=""
  ctb_json="$(kubectl --context "$ctx" get clustertrustbundles -l podcert.ate.dev/canarying=live -o json)" ||
    die "failed to list live servicedns ClusterTrustBundles on ${ctx}"
  ca_b64="$(python3 - <<'PY' 3<<<"$ctb_json"
import base64, json, os, sys
with os.fdopen(3, "r", encoding="utf-8") as fh:
    doc = json.load(fh)
items = doc.get("items") if isinstance(doc, dict) else None
if items is None and isinstance(doc, dict) and doc.get("kind") == "ClusterTrustBundle":
    items = [doc]
if not isinstance(items, list):
    sys.exit("invalid ClusterTrustBundle list JSON")
signer = "servicedns.podcert.ate.dev/identity"
matching = sorted(
    [
        (str((item.get("metadata") or {}).get("name") or ""), (item.get("spec") or {}).get("trustBundle"))
        for item in items
        if isinstance(item, dict)
        and ((item.get("metadata") or {}).get("labels") or {}).get("podcert.ate.dev/canarying") == "live"
        and (item.get("spec") or {}).get("signerName") == signer
    ],
    key=lambda p: p[0],
)
dash = "-" * 5
begin, end = f"{dash}BEGIN CERTIFICATE{dash}", f"{dash}END CERTIFICATE{dash}"
merged, seen = [], set()
for name, raw in matching:
    if not isinstance(raw, str) or not raw.strip():
        sys.exit(f"ClusterTrustBundle {name!r} has empty trustBundle")
    norm = raw.replace("\r\n", "\n")
    if any(ch != "\n" and (ord(ch) < 0x20 or ord(ch) > 0x7E) for ch in norm):
        sys.exit(f"ClusterTrustBundle {name!r} contains disallowed control characters")
    in_blk, buf, count = False, [], 0
    for line in (ln.strip(" \t") for ln in norm.split("\n")):
        if not line:
            continue
        if not in_blk:
            if line != begin:
                sys.exit(f"ClusterTrustBundle {name!r} contains non-CERTIFICATE PEM data")
            in_blk, buf = True, []
        elif line == end:
            if not buf:
                sys.exit(f"ClusterTrustBundle {name!r} contains empty CERTIFICATE block")
            key = "".join(buf)
            if key not in seen:
                seen.add(key)
                merged.append(f"{begin}\n" + "\n".join(buf) + f"\n{end}\n")
            in_blk, buf, count = False, [], count + 1
        elif line.startswith(dash):
            sys.exit(f"ClusterTrustBundle {name!r} has unexpected PEM boundary")
        else:
            buf.append(line)
    if in_blk or count == 0:
        sys.exit(f"ClusterTrustBundle {name!r} missing complete CERTIFICATE PEM block")
if not merged:
    sys.exit(f"no live ClusterTrustBundles found for signer {signer}")
sys.stdout.write(base64.b64encode("".join(merged).encode("ascii")).decode("ascii"))
PY
  )" || die "failed to resolve live servicedns webhook CA bundle from ClusterTrustBundles on ${ctx}"
  [[ -n "$ca_b64" ]] || die "resolved empty servicedns webhook CA bundle on ${ctx}"
  BROKER_WEBHOOK_CA_B64="$ca_b64"
  export BROKER_WEBHOOK_CA_B64
}

apply_broker_gateway_config() {
  # Positional $2 (legacy colocated flag) is accepted for caller compatibility.
  local broker_ctx="$1" portal_upstream="$3" broker_ep_cfg="$4" has_portal_ca="${5:-0}"
  local -a args=(
    --from-literal="PORTAL_UPSTREAM_URL=${portal_upstream}"
    --from-literal="BROKER_ENDPOINT_URL=${broker_ep_cfg}"
    --from-literal="CLUSTER_POD_CIDRS=${CLUSTER_POD_CIDR}"
    --from-literal="CLUSTER_SERVICE_CIDRS=${CLUSTER_SERVICE_CIDR}"
    --from-literal="WORKER_WEBHOOK_TLS_BUNDLE_FILE=/run/servicedns.podcert.ate.dev/credential-bundle.pem"
  )
  if (( has_portal_ca )); then
    args+=(--from-literal="PORTAL_CA_FILE=/etc/broker-gateway/portal-ca/ca.crt")
  fi
  kubectl --context "$broker_ctx" -n lots-broker-gateway create configmap broker-gateway-config \
    "${args[@]}" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$broker_ctx"; else kubectl --context "$broker_ctx" apply -f -; fi
}

sync_node_drain_token_secret() {
  local ctx="$1"
  ensure_k8s_hex_secret "$ctx" lots-cp lots-node-drain-token token "$STATE_DIR/secrets/node_drain_token" 32
  if kubectl --context "$ctx" get namespace lots-sessions >/dev/null 2>&1; then
    apply_secret_from_files "$ctx" lots-sessions lots-node-drain-token \
      "token=$STATE_DIR/secrets/node_drain_token"
  fi
  if kubectl --context "$ctx" get namespace lots-broker-gateway >/dev/null 2>&1; then
    local drain_file="$STATE_DIR/secrets/node_drain_token"
    apply_secret_from_files "$ctx" lots-broker-gateway lots-node-drain-token \
      "tok""en=${drain_file}"
  fi
}

deploy_colocated_node_drain_sentinel() {
  local ctx="$1"
  if ! kubectl --context "$ctx" get namespace lots-sessions >/dev/null 2>&1; then
    return 0
  fi
  sync_node_drain_token_secret "$ctx"
  if [[ -z "${LOTS_AGENT_IMAGE:-}" ]]; then
    load_images_env
  fi
  if [[ -n "${LOTS_AGENT_IMAGE:-}" ]]; then
    log "deploying node-drain-sentinel DaemonSet and lots-sessions RBAC (image=${LOTS_AGENT_IMAGE}) on ${ctx}"
    export LOTS_AGENT_IMAGE
    render "k8s/broker/node-drain-sentinel" LOTS_AGENT_IMAGE |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  fi
}

deploy_session_image_prepull() {
  local ctx="$1"
  if ! kubectl --context "$ctx" get namespace lots-sessions >/dev/null 2>&1; then
    return 0
  fi
  (
    local caller_session="${SESSION_IMAGE:-}"
    local caller_chrome="${SESSION_ADDON_CHROME_IMAGE:-}"
    local caller_agents="${SESSION_ADDON_AGENTS_IMAGE:-}"
    local caller_vols="${SESSION_ADDON_IMAGE_VOLUMES:-}"
    if [[ -z "$caller_session" || -z "$caller_chrome" || -z "$caller_agents" ]]; then
      if declare -F load_images_env >/dev/null; then
        load_images_env
      fi
    fi
    local eff_session="${caller_session:-${SESSION_IMAGE:-}}"
    local eff_chrome="${caller_chrome:-${SESSION_ADDON_CHROME_IMAGE:-}}"
    local eff_agents="${caller_agents:-${SESSION_ADDON_AGENTS_IMAGE:-}}"
    local eff_vols="${caller_vols:-${SESSION_ADDON_IMAGE_VOLUMES:-}}"
    if declare -F config_value >/dev/null; then
      [[ -n "$eff_chrome" ]] || eff_chrome="$(config_value SESSION_ADDON_CHROME_IMAGE)"
      [[ -n "$eff_agents" ]] || eff_agents="$(config_value SESSION_ADDON_AGENTS_IMAGE)"
      [[ -n "$eff_vols" ]] || eff_vols="$(config_value SESSION_ADDON_IMAGE_VOLUMES)"
    fi
    if [[ -z "$eff_session" ]]; then
      eff_session="$(kubectl --context "$ctx" -n lots-cp get configmap portal-settings -o jsonpath='{.data.SESSION_IMAGE}' 2>/dev/null || true)"
    fi
    if [[ -z "$eff_chrome" ]]; then
      eff_chrome="$(kubectl --context "$ctx" -n lots-cp get configmap portal-settings -o jsonpath='{.data.SESSION_ADDON_CHROME_IMAGE}' 2>/dev/null || true)"
    fi
    if [[ -z "$eff_agents" ]]; then
      eff_agents="$(kubectl --context "$ctx" -n lots-cp get configmap portal-settings -o jsonpath='{.data.SESSION_ADDON_AGENTS_IMAGE}' 2>/dev/null || true)"
    fi
    if [[ -z "$eff_vols" ]]; then
      eff_vols="$(kubectl --context "$ctx" -n lots-cp get configmap portal-settings -o jsonpath='{.data.SESSION_ADDON_IMAGE_VOLUMES}' 2>/dev/null || true)"
    fi
    if [[ -z "$eff_session" ]]; then
      exit 0
    fi

    export SESSION_IMAGE="$eff_session"
    local base_yaml="" patch_json="" merged_yaml="" addon_count=0
    base_yaml="$(render "k8s/broker/sessions/prepull" SESSION_IMAGE)" || exit 1
    if [[ -n "$eff_chrome" || -n "$eff_agents" || -n "$eff_vols" ]]; then
      need_cmd python3
      patch_json="$(python3 - "$eff_chrome" "$eff_agents" "$eff_vols" <<'PY'
import json, re, sys

name_re = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")
reserved = {"workspace", "egress-trust-bundle", "lots-runner"}

def clean_ref(label, raw):
    ref = raw.strip()
    if not ref:
        return ""
    if any(ord(ch) <= 0x20 or ord(ch) >= 0x7f for ch in ref):
        raise SystemExit(f"deploy_session_image_prepull: invalid {label} reference")
    return ref

entries = {}
for name, label, raw in (
    ("lots-addon-chrome", "SESSION_ADDON_CHROME_IMAGE", sys.argv[1]),
    ("lots-addon-agents", "SESSION_ADDON_AGENTS_IMAGE", sys.argv[2]),
):
    ref = clean_ref(label, raw)
    if ref:
        entries[name] = ref

raw_vols = sys.argv[3].strip()
if raw_vols:
    try:
        parsed = json.loads(raw_vols)
    except json.JSONDecodeError as exc:
        raise SystemExit(f"deploy_session_image_prepull: invalid SESSION_ADDON_IMAGE_VOLUMES JSON: {exc}")
    if not isinstance(parsed, list):
        raise SystemExit("deploy_session_image_prepull: SESSION_ADDON_IMAGE_VOLUMES must be a JSON array")
    for idx, item in enumerate(parsed):
        if not isinstance(item, dict):
            raise SystemExit(f"deploy_session_image_prepull: SESSION_ADDON_IMAGE_VOLUMES[{idx}] must be an object")
        name = str(item.get("name", "")).strip()
        if not name_re.match(name) or name in reserved:
            raise SystemExit(f"deploy_session_image_prepull: invalid addon volume name {name!r}")
        ref = clean_ref(f"SESSION_ADDON_IMAGE_VOLUMES[{idx}].reference", str(item.get("reference", "")))
        if not ref:
            raise SystemExit(f"deploy_session_image_prepull: missing reference for addon volume {name!r}")
        if name in entries:
            raise SystemExit(f"deploy_session_image_prepull: duplicate addon volume name {name!r}")
        entries[name] = ref

if not entries:
    sys.exit(0)

mounts = []
volumes = []
for name in sorted(entries):
    mounts.append({
        "name": name,
        "mountPath": f"/opt/prepull/{name}",
        "readOnly": True,
    })
    volumes.append({
        "name": name,
        "image": {
            "reference": entries[name],
            "pullPolicy": "IfNotPresent",
        },
    })

patch = [
    {"op": "add", "path": "/spec/template/spec/initContainers/0/volumeMounts", "value": mounts},
    {"op": "add", "path": "/spec/template/spec/volumes", "value": volumes},
]
print(json.dumps(patch))
PY
)" || exit 1
    fi

    if [[ -n "$patch_json" ]]; then
      addon_count="$(python3 -c 'import json, sys; print(len(json.loads(sys.argv[1])[1]["value"]))' "$patch_json")" || exit 1
      log "deploying session image prepull DaemonSet (image=${SESSION_IMAGE}, addons=${addon_count}) on ${ctx}"
      local tmp_dir=""
      tmp_dir="$(mktemp -d)" || exit 1
      trap '[[ -n "${tmp_dir:-}" ]] && rm -rf -- "$tmp_dir"' EXIT INT TERM
      printf '%s\n' "$base_yaml" >"$tmp_dir/base.yaml"
      printf '%s\n' "$patch_json" >"$tmp_dir/patch.json"
      cat >"$tmp_dir/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
- base.yaml
patches:
- target:
    group: apps
    version: v1
    kind: DaemonSet
    name: session-image-prepull
    namespace: lots-sessions
  path: patch.json
EOF
      merged_yaml="$(kubectl kustomize "$tmp_dir")" || exit 1
      printf '%s\n' "$merged_yaml" |
        if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
    else
      log "deploying session image prepull DaemonSet (image=${SESSION_IMAGE}) on ${ctx}"
      printf '%s\n' "$base_yaml" |
        if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
    fi
  )
}

patch_from_template() {
  local ctx="$1" ns="$2" resource="$3" patch_type="$4" tmpl="$5"
  shift 5
  local tmp rc=0
  tmp="$(mktemp)"
  python3 "$py_k8s" render-template "$tmpl" "$@" >"$tmp"
  kubectl --context "$ctx" -n "$ns" patch "$resource" --type "$patch_type" --patch-file "$tmp" || rc=$?
  rm -f "$tmp"
  return "$rc"
}

load_images_env() {
  local -a allow_keys=(
    PORTAL_IMAGE MODEL_GATEWAY_IMAGE SSH_GATEWAY_IMAGE KUBE_GATEWAY_IMAGE
    GIT_GATEWAY_IMAGE BUILD_GATEWAY_IMAGE INTERNAL_PROXY_IMAGE CRED_PROVIDER_IMAGE
    LOTS_CRI_CRED_PROVIDER_IMAGE BROKER_GATEWAY_IMAGE LOTS_AGENT_IMAGE
    LOTS_UPDATER_IMAGE TASKD_IMAGE LOTS_RUNNER_VOLUME_IMAGE
    SESSION_BASE_UPSTREAM_IMAGE SESSION_IMAGE SESSION_ADDON_CHROME_IMAGE
    SESSION_ADDON_AGENTS_IMAGE SESSION_ADDON_IMAGE_VOLUMES
  )
  local f key val state_val override
  for f in "$ROOT/images.env" "$STATE_DIR/images.env"; do
    if [[ -L "$f" ]]; then
      die "refusing symlink images.env: ${f}"
    fi
  done
  for key in "${allow_keys[@]}"; do
    override=""
    if [[ -n "${!key:-}" ]]; then
      override="${!key}"
    elif declare -F config_value >/dev/null; then
      override="$(config_value "$key")"
    fi
    if [[ -n "$override" ]]; then
      printf -v "$key" '%s' "$override"
      continue
    fi
    val=""
    if [[ ! -L "$ROOT/images.env" && -f "$ROOT/images.env" ]]; then
      val="$(_env_file_value "$ROOT/images.env" "$key")"
    fi
    if [[ ! -L "$STATE_DIR/images.env" && -f "$STATE_DIR/images.env" ]]; then
      state_val="$(_env_file_value "$STATE_DIR/images.env" "$key")"
      if [[ -n "$state_val" ]]; then
        val="$state_val"
      fi
    fi
    if [[ -n "$val" ]]; then
      printf -v "$key" '%s' "$val"
    fi
  done
}

detect_platform() {
  if [[ -n "$IMAGE_PLATFORM" ]]; then
    printf '%s\n' "$IMAGE_PLATFORM"
    return 0
  fi
  printf '%s\n' "linux/amd64"
}

validate_session_image_tag() {
  local LC_ALL=C
  local tag="${1:-}"
  [[ "$tag" != *$'\n'* && "$tag" =~ ^v[1-9][0-9]*$ ]] ||
    die "invalid SESSION_IMAGE_TAG '${tag}': must match ^v[1-9][0-9]*$ (for example v1, v2; immutable sequential OCI tag, not a Git tag)"
}

is_in_cluster_zot_registry() {
  local reg="${1:-}"
  reg="${reg%/}"
  [[ "$reg" == "zot.lots-cp.svc.cluster.local:5000" || "$reg" == "zot.lots-cp.svc.cluster.local:5000/"* ]]
}

resolve_session_image_registry() {
  local sreg="${SESSION_IMAGE_REGISTRY:-}"
  sreg="${sreg%/}"
  if [[ -n "$sreg" ]]; then
    printf '%s\n' "$sreg"
    return 0
  fi
  printf '%s\n' "$DEFAULT_SESSION_IMAGE_REGISTRY"
}

resolve_existing_session_image() {
  local LC_ALL=C
  local existing="${SESSION_IMAGE:-}"
  if [[ -z "$existing" && -L "$STATE_DIR/images.env" ]]; then
    die "refusing symlink images.env: $STATE_DIR/images.env"
  fi
  if [[ -z "$existing" && ! -L "$STATE_DIR/images.env" && -f "$STATE_DIR/images.env" ]]; then
    existing="$(_env_file_value "$STATE_DIR/images.env" SESSION_IMAGE)" || return 1
  fi
  if [[ -z "$existing" && -L "$ROOT/images.env" ]]; then
    die "refusing symlink images.env: $ROOT/images.env"
  fi
  if [[ -z "$existing" && ! -L "$ROOT/images.env" && -f "$ROOT/images.env" ]]; then
    existing="$(_env_file_value "$ROOT/images.env" SESSION_IMAGE)" || return 1
  fi
  [[ -n "$existing" ]] ||
    die "--skip-session requires a pinned SESSION_IMAGE in the environment, $STATE_DIR/images.env, or $ROOT/images.env"
  [[ "$existing" != -* && "$existing" != *$'\n'* && "$existing" =~ ^[^[:space:]@]+@sha256:[0-9a-f]{64}$ ]] ||
    die "--skip-session requires SESSION_IMAGE pinned with @sha256:<64-hex> (got: ${existing})"
  printf '%s\n' "$existing"
}

resolve_build_short_sha() {
  local LC_ALL=C
  local override="${1:-${LOTS_BUILD_SHORT_SHA:-}}"
  local short_sha=""
  if [[ -n "$override" ]]; then
    short_sha="$override"
  else
    short_sha="$(git -C "$ROOT" rev-parse --short=12 HEAD)" || return 1
  fi
  if [[ "$short_sha" == *$'\n'* || ! "$short_sha" =~ ^[0-9a-f]{7,40}$ ]]; then
    local safe_sha=""
    safe_sha="$(printf '%s' "$short_sha" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176' | cut -c1-64)"
    die "invalid build short SHA '${safe_sha}' (expected 7-40 lowercase hex characters)"
  fi
  printf '%s\n' "$short_sha"
}

resolve_local_repo_digest() {
  local LC_ALL=C
  local ref="$1" repo="$2" digests line
  digests="$(docker inspect --format='{{range .RepoDigests}}{{println .}}{{end}}' "$ref")" || return 1
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "$line" == "${repo}@sha256:"* && "$line" =~ ^[^[:space:]@]+@sha256:[0-9a-f]{64}$ ]]; then
      printf '%s\n' "$line"
      return 0
    fi
  done <<<"$digests"
  die "failed to resolve digest for ${ref} (no RepoDigests entry matching ${repo}@sha256:<64-hex>)"
}

_setup_isolated_docker_config() {
  local src_dir="${DOCKER_CONFIG:-${HOME}/.docker}"
  if [[ -d "$src_dir" ]]; then
    src_dir="$(cd "$src_dir" && pwd -P)"
  fi
  _build_isolated_docker_config=1
  _build_had_docker_config=0
  _build_prev_docker_config=""
  if [[ -n "${DOCKER_CONFIG+x}" ]]; then
    _build_had_docker_config=1
    _build_prev_docker_config="${DOCKER_CONFIG}"
  fi
  _build_docker_config_tmp="$(umask 077 && mktemp -d)" ||
    die "failed to create isolated temporary DOCKER_CONFIG directory"
  chmod 700 "${_build_docker_config_tmp}"
  local entry
  for entry in cli-plugins contexts buildx; do
    if [[ -e "${src_dir}/${entry}" ]]; then
      ln -s "${src_dir}/${entry}" "${_build_docker_config_tmp}/${entry}"
    fi
  done
  python3 - "${src_dir}/config.json" "${_build_docker_config_tmp}/config.json" <<'PY' || die "failed to write isolated DOCKER_CONFIG config.json"
import json, os, sys

src_cfg, dst_cfg = sys.argv[1], sys.argv[2]
out = {"auths": {}}
if os.path.isfile(src_cfg):
    try:
        with open(src_cfg, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            cur = data.get("currentContext")
            if isinstance(cur, str) and cur:
                out["currentContext"] = cur
    except Exception as exc:
        print(f"warning: could not parse {src_cfg} ({exc}); ignoring currentContext", file=sys.stderr)
fd = os.open(dst_cfg, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.fchmod(fd, 0o600)
    fh = os.fdopen(fd, "w", encoding="utf-8")
except Exception:
    os.close(fd)
    raise
with fh:
    json.dump(out, fh)
    fh.write("\n")
PY
  export DOCKER_CONFIG="${_build_docker_config_tmp}"
}

_cleanup_cmd_build() {
  local host
  if [[ -n "${_build_forbidden_jwks_tmp:-}" ]]; then
    rm -f "${_build_forbidden_jwks_tmp}"
    _build_forbidden_jwks_tmp=""
  fi
  if [[ -n "${_build_publish_images_tmp:-}" ]]; then
    rm -f "${_build_publish_images_tmp}"
    _build_publish_images_tmp=""
  fi
  if [[ -n "${_build_relabel_dir:-}" ]]; then
    rm -rf "${_build_relabel_dir}"
    _build_relabel_dir=""
  fi
  for host in ${_build_oci_hosts[@]+"${_build_oci_hosts[@]}"}; do
    docker logout "$host" >/dev/null 2>&1 || true
  done
  _build_oci_hosts=()
  if [[ -n "${_build_docker_config_tmp:-}" ]]; then
    rm -rf "${_build_docker_config_tmp}"
    _build_docker_config_tmp=""
  fi
  if (( ${_build_isolated_docker_config:-0} )); then
    if (( ${_build_had_docker_config:-0} )); then
      export DOCKER_CONFIG="${_build_prev_docker_config:-}"
    else
      unset DOCKER_CONFIG
    fi
    _build_isolated_docker_config=0
  fi
  _build_had_docker_config=0
  _build_prev_docker_config=""
  _build_registry=""
  _build_tag=""
  _build_no_push=0
}

_resolve_ghcr_token() {
  local tok=""
  tok="$(config_value GHCR_TOKEN)"
  if [[ -n "$tok" ]]; then
    printf '%s' "$tok"
    return 0
  fi
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    printf '%s' "${GITHUB_TOKEN}"
    return 0
  fi
  if command -v gh >/dev/null 2>&1; then
    tok="$(gh auth token 2>/dev/null || true)"
    if [[ -n "$tok" ]]; then
      printf '%s' "$tok"
      return 0
    fi
  fi
  return 1
}

_merge_docker_auth_file() {
  local src_file="$1" dst_cfg="$2"
  python3 - "$src_file" "$dst_cfg" <<'PY'
import json, os, stat, sys

src_file, dst_cfg = sys.argv[1], sys.argv[2]
nofollow = getattr(os, "O_NOFOLLOW", 0)
try:
    fd_in = os.open(src_file, os.O_RDONLY | nofollow)
except OSError as exc:
    print(f"error: unable to open IMAGE_PULL_SECRET_FILE {src_file}: {exc}", file=sys.stderr)
    sys.exit(1)
try:
    st = os.fstat(fd_in)
    if not stat.S_ISREG(st.st_mode):
        print(f"error: IMAGE_PULL_SECRET_FILE is not a regular file: {src_file}", file=sys.stderr)
        sys.exit(1)
    with os.fdopen(fd_in, "rb") as fh:
        raw_bytes = fh.read(1024 * 1024 + 1)
    fd_in = -1
finally:
    if fd_in >= 0:
        os.close(fd_in)
if len(raw_bytes) > 1024 * 1024:
    print(f"error: IMAGE_PULL_SECRET_FILE exceeds 1 MiB: {src_file}", file=sys.stderr)
    sys.exit(1)
try:
    raw = raw_bytes.decode("utf-8").strip()
except UnicodeDecodeError as exc:
    print(f"error: IMAGE_PULL_SECRET_FILE is not valid UTF-8: {exc}", file=sys.stderr)
    sys.exit(1)
if not raw:
    print(f"error: IMAGE_PULL_SECRET_FILE is empty: {src_file}", file=sys.stderr)
    sys.exit(1)
try:
    ext = json.loads(raw)
except json.JSONDecodeError as exc:
    if raw.lstrip().startswith(("{", "[")):
        print(f"error: malformed JSON in IMAGE_PULL_SECRET_FILE {src_file}: {exc}", file=sys.stderr)
        sys.exit(1)
    sys.exit(2)
if not isinstance(ext, dict) or not isinstance(ext.get("auths"), dict):
    print(f"error: invalid dockerconfigjson in IMAGE_PULL_SECRET_FILE {src_file}: expected object with 'auths' map", file=sys.stderr)
    sys.exit(1)
with open(dst_cfg, "r", encoding="utf-8") as fh:
    cur = json.load(fh)
if not isinstance(cur, dict):
    cur = {"auths": {}}
cur.setdefault("auths", {}).update(ext["auths"])
fd = os.open(dst_cfg, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | nofollow, 0o600)
try:
    os.fchmod(fd, 0o600)
    out = os.fdopen(fd, "w", encoding="utf-8")
except Exception:
    os.close(fd)
    raise
with out:
    json.dump(cur, out)
    out.write("\n")
PY
}

_docker_login_stdin() {
  local user="$1" host="$2"
  [[ -n "$user" && "$user" != -* && "$user" != *$'\n'* ]] ||
    die "invalid OCI registry username"
  local -a login_args=(
    -u "$user"
    --password-stdin
    "$host"
  )
  docker login "${login_args[@]}" >/dev/null
}

oci_login_registries() {
  local LC_ALL=C
  local reg host host_lower seen dup
  local -a hosts=() regs=()
  for reg in "$@"; do
    [[ -n "$reg" ]] || continue
    is_in_cluster_zot_registry "$reg" && continue
    host="${reg%%/*}"
    [[ "$host" != -* && "$host" != *$'\n'* && "$host" =~ ^[a-zA-Z0-9.-]+(:[0-9]+)?$ ]] ||
      die "invalid OCI registry host '${host}'"
    host_lower="${host,,}"
    dup=0
    for seen in ${hosts[@]+"${hosts[@]}"}; do
      if [[ "${seen,,}" == "$host_lower" ]]; then
        dup=1
        break
      fi
    done
    if (( ! dup )); then
      hosts+=("$host")
      regs+=("$reg")
    fi
  done
  (( ${#hosts[@]} > 0 )) || return 0

  local pull_user="" pull_val="" pull_file="" share_ses_host=""
  pull_user="$(config_value IMAGE_PULL_USERNAME)"
  pull_val="$(config_value IMAGE_PULL_PASSWORD)"
  pull_file="$(config_value IMAGE_PULL_SECRET_FILE)"
  share_ses_host="$(config_value IMAGE_PULL_SHARE_SESSION_HOST)"
  case "$share_ses_host" in
    ""|0|1) ;;
    *) die "IMAGE_PULL_SHARE_SESSION_HOST must be 0 or 1" ;;
  esac

  local img_reg="${_build_registry:-${IMAGE_REGISTRY:-}}"
  if [[ -z "$img_reg" ]] && declare -F resolve_effective_image_registry >/dev/null; then
    img_reg="$(resolve_effective_image_registry)"
  fi
  img_reg="${img_reg%/}"
  local img_host="${img_reg%%/*}"
  local img_cmp="${img_host,,}"
  img_cmp="${img_cmp%:443}"

  local idx host_i reg_i host_cmp allow_pull_creds ghcr_cred="" ghcr_user="" owner_part="" merge_rc=0
  for idx in "${!hosts[@]}"; do
    host_i="${hosts[$idx]}"
    reg_i="${regs[$idx]}"
    host_cmp="${host_i,,}"
    host_cmp="${host_cmp%:443}"
    allow_pull_creds=0
    if [[ -n "$img_cmp" && "$host_cmp" == "$img_cmp" ]] || [[ "$share_ses_host" == "1" ]]; then
      allow_pull_creds=1
    fi
    if [[ "$host_cmp" == "ghcr.io" ]]; then
      ghcr_cred="$(_resolve_ghcr_token)" ||
        die "GHCR push authentication requires GHCR_TOKEN (in config.env or env), GITHUB_TOKEN, or an authenticated 'gh auth token' session"
      ghcr_user=""
      if [[ "$img_cmp" == "ghcr.io" && -n "$pull_user" && "$pull_user" != _json_key* ]]; then
        ghcr_user="$pull_user"
      elif [[ "$reg_i" == */* ]]; then
        owner_part="${reg_i#*/}"
        owner_part="${owner_part%%/*}"
        ghcr_user="${owner_part:-x-access-token}"
      else
        ghcr_user="x-access-token"
      fi
      log "authenticating docker to GHCR ${host_i} (transient stdin login)"
      if ! printf '%s' "$ghcr_cred" | _docker_login_stdin "$ghcr_user" "$host_i"; then
        die "failed to authenticate docker to GHCR ${host_i}"
      fi
      _build_oci_hosts+=("$host_i")
    elif (( allow_pull_creds )) && [[ -n "$pull_user" && -n "$pull_val" ]]; then
      log "authenticating docker to OCI registry ${host_i} (transient stdin login)"
      if ! printf '%s' "$pull_val" | _docker_login_stdin "$pull_user" "$host_i"; then
        die "failed to authenticate docker to OCI registry ${host_i}"
      fi
      _build_oci_hosts+=("$host_i")
    elif [[ -n "$pull_file" ]]; then
      [[ -n "${DOCKER_CONFIG:-}" ]] ||
        die "isolated DOCKER_CONFIG is required to load IMAGE_PULL_SECRET_FILE for ${host_i}"
      merge_rc=0
      _merge_docker_auth_file "$pull_file" "${DOCKER_CONFIG}/config.json" || merge_rc=$?
      if (( merge_rc == 0 )); then
        log "loaded isolated OCI registry auth for ${host_i} from IMAGE_PULL_SECRET_FILE"
        _build_oci_hosts+=("$host_i")
      elif (( merge_rc == 2 )); then
        if (( allow_pull_creds )); then
          [[ -n "$pull_user" ]] ||
            die "IMAGE_PULL_SECRET_FILE '${pull_file}' is not valid dockerconfigjson and IMAGE_PULL_USERNAME is empty"
          log "authenticating docker to OCI registry ${host_i} from IMAGE_PULL_SECRET_FILE"
          if ! _docker_login_stdin "$pull_user" "$host_i" <"$pull_file"; then
            die "failed to authenticate docker to OCI registry ${host_i}"
          fi
          _build_oci_hosts+=("$host_i")
        fi
      else
        die "failed to load IMAGE_PULL_SECRET_FILE '${pull_file}' for ${host_i}"
      fi
    fi
  done
}

resolve_oci_source_url() {
  local LC_ALL=C
  local url="${LOTS_OCI_SOURCE_URL:-}"
  if [[ -z "$url" ]] && declare -F config_value >/dev/null; then
    url="$(config_value LOTS_OCI_SOURCE_URL)"
  fi
  local reg="${_build_registry:-${IMAGE_REGISTRY:-}}"
  reg="${reg%/}"
  local reg_lower="${reg,,}"
  local reg_host="${reg_lower%%/*}"
  local reg_rest=""
  if [[ "$reg_lower" == */* ]]; then
    reg_rest="/${reg_lower#*/}"
  fi
  reg_host="${reg_host%:443}"
  local reg_norm="${reg_host}${reg_rest}"
  local canonical_release="https://github.com/kesokaj/lots-release"
  if [[ "$reg_norm" == "ghcr.io/kesokaj/lots-release" || "$reg_norm" == "ghcr.io/kesokaj/lots-release/"* ]]; then
    if [[ -z "$url" ]]; then
      printf '%s\n' "$canonical_release"
      return 0
    fi
    if [[ "$url" != "$canonical_release" ]]; then
      die "refusing LOTS_OCI_SOURCE_URL '${url}' for ${reg}: must be exact '${canonical_release}'"
    fi
    printf '%s\n' "$url"
    return 0
  fi
  if [[ -z "$url" ]]; then
    return 0
  fi
  if [[ "$url" == *$'\n'* || ! "$url" =~ ^https://[^[:space:][:cntrl:]]+$ ]]; then
    die "invalid LOTS_OCI_SOURCE_URL '${url}': must be an https:// URL without whitespace or control characters"
  fi
  if [[ "$url" == *"@"* || "$url" == *"?"* || "$url" == *"#"* || "$url" == *"\\"* || "$url" == *"/../"* || "$url" == *"/.." ]]; then
    die "invalid LOTS_OCI_SOURCE_URL '${url}': userinfo, query, fragment, backslash, and '..' path segments are forbidden"
  fi
  local lower="${url,,}"
  if [[ "$lower" == *"%2f"* || "$lower" == *"%2e"* || "$lower" == *"%5c"* || "$lower" == *"%25"* ]]; then
    die "invalid LOTS_OCI_SOURCE_URL '${url}': percent-encoded path delimiters are forbidden"
  fi
  local rest="${url#https://}"
  local host="${rest%%/*}"
  if [[ -z "$host" || "$host" == .* || "$host" == *".."* ]]; then
    die "invalid LOTS_OCI_SOURCE_URL '${url}': invalid host"
  fi
  if [[ "$lower" == *"kesokaj/lots"* && "$url" != "$canonical_release" ]]; then
    die "refusing LOTS_OCI_SOURCE_URL '${url}': private kesokaj/lots source URL is forbidden (use '${canonical_release}')"
  fi
  printf '%s\n' "$url"
}

build_and_push() {
  local name="$1" dir="$2" plat="$3" extra_args=("${@:4}")
  local reg="${_build_registry:-${IMAGE_REGISTRY}}"
  reg="${reg%/}"
  local img_tag="${_build_tag:-latest}"
  local repo="${reg}/${name}"
  local ref="${repo}:${img_tag}"
  local oci_source_url="" help_out=""
  oci_source_url="$(resolve_oci_source_url)"
  if [[ -n "$oci_source_url" ]]; then
    extra_args+=(--label "org.opencontainers.image.source=${oci_source_url}")
  fi
  if help_out="$(docker build --help 2>&1)" && [[ "$help_out" == *"--provenance"* ]]; then
    extra_args+=(--provenance=false)
  fi
  log "building ${ref} (${plat}) from ${dir}"
  docker build --platform "$plat" ${extra_args[@]+"${extra_args[@]}"} -t "$ref" "$dir" >&2 || return 1
  if (( ${_build_no_push:-0} )); then
    printf '%s\n' "$ref"
    return 0
  fi
  docker push "$ref" >&2 || return 1
  resolve_local_repo_digest "$ref" "$repo"
}

build_session_image_local() {
  local ref="$1" dir="$2" help_out=""
  if help_out="$(docker buildx build --help 2>&1)" && [[ "$help_out" == *"--provenance"* ]]; then
    docker buildx build --platform linux/amd64 --provenance=false --load -t "$ref" "$dir" >&2
    return $?
  fi
  if help_out="$(docker build --help 2>&1)" && [[ "$help_out" == *"--provenance"* ]]; then
    docker build --platform linux/amd64 --provenance=false -t "$ref" "$dir" >&2
    return $?
  fi
  docker build --platform linux/amd64 -t "$ref" "$dir" >&2
}

inspect_remote_manifest_digest() {
  local LC_ALL=C
  local ref="$1" out="" rc=0 digest="" lower=""
  if docker buildx imagetools inspect --help >/dev/null 2>&1; then
    out="$(docker buildx imagetools inspect "$ref" 2>&1)" || rc=$?
    if (( rc == 0 )); then
      digest="$(printf '%s\n' "$out" | awk '/^Digest:[[:space:]]+sha256:/ { print $2; exit }')"
      digest="${digest%$'\r'}"
      [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
        die "failed to parse remote manifest digest for ${ref} from docker buildx imagetools inspect"
      printf '%s\n' "$digest"
      return 0
    fi
  else
    out="$(docker manifest inspect -v "$ref" 2>&1)" || rc=$?
    if (( rc == 0 )); then
      need_cmd python3
      digest="$(printf '%s' "$out" | python3 -c 'import json, sys; d = json.load(sys.stdin); print("LIST" if isinstance(d, list) else ((d.get("Descriptor") or {}).get("digest", "") if isinstance(d, dict) else ""))' 2>/dev/null || true)"
      if [[ "$digest" == "LIST" ]]; then
        die "failed to inspect multi-arch manifest list ${ref} via docker manifest inspect fallback: install docker buildx (imagetools inspect) or build with --provenance=false"
      fi
      [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
        die "failed to parse remote manifest digest for ${ref} from docker manifest inspect"
      printf '%s\n' "$digest"
      return 0
    fi
  fi
  lower="${out,,}"
  case "$lower" in
    *"unauthorized"*|*"forbidden"*|*"denied"*|*"authentication required"*|*"error getting credentials"*|*"executable file not found"*|*"command not found"*|*"no such file or directory"*)
      die "failed to inspect remote manifest ${ref} (refusing to push blindly): ${out}"
      ;;
  esac
  if [[ "$lower" == *"no such manifest"* || "$lower" == *"manifest unknown"* || "$lower" == *"not found"* || "$lower" == *"name unknown"* || "$lower" =~ (^|[^0-9])404([^0-9]|$) ]]; then
    return 0
  fi
  die "failed to inspect remote manifest ${ref} (refusing to push blindly): ${out}"
}

local_image_has_digest() {
  local LC_ALL=C
  local ref="$1" repo="$2" want_digest="$3" digests line
  digests="$(docker inspect --format='{{range .RepoDigests}}{{println .}}{{end}}' "$ref" 2>/dev/null || true)"
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "$line" == "${repo}@${want_digest}" || ( "$line" == "${repo}:"*"@${want_digest}" && "${line#"${repo}:"}" != */* ) ]]; then
      return 0
    fi
  done <<<"$digests"
  return 1
}

build_and_push_session() {
  local session_reg="$1" session_tag="$2" dir="$3" force_tag="$4"
  local repo="${session_reg%/}/session-base"
  local ref="${repo}:${session_tag}"
  log "building ${ref} (linux/amd64) from ${dir}"
  build_session_image_local "$ref" "$dir" || return 1
  if (( ${_build_no_push:-0} )); then
    printf '%s\n' "$ref"
    return 0
  fi

  local remote_digest=""
  remote_digest="$(inspect_remote_manifest_digest "$ref")" || return 1
  if [[ -n "$remote_digest" ]]; then
    if local_image_has_digest "$ref" "$repo" "$remote_digest"; then
      log "remote ${ref} already matches local digest ${remote_digest}; skipping push"
      printf '%s@%s\n' "$ref" "$remote_digest"
      return 0
    fi
    if (( ! force_tag )); then
      die "refusing to overwrite existing ${ref} (remote ${remote_digest}): bump SESSION_IMAGE_TAG (or pass --session-tag vN)"
    fi
    warn "overwriting existing ${ref} (remote ${remote_digest}) because --force-session-tag was set"
  fi

  docker push "$ref" >&2 || return 1
  local pushed_ref
  pushed_ref="$(resolve_local_repo_digest "$ref" "$repo")" || return 1
  printf '%s@%s\n' "$ref" "${pushed_ref##*@}"
}

stage_portal_logos() {
  local third_party
  third_party="$(config_value LOTS_THIRD_PARTY)"
  if command -v node >/dev/null 2>&1; then
    LOTS_THIRD_PARTY="${third_party}" node "$ROOT/apps/portal/web/scripts/partner-logos.mjs"
  else
    log "node not on PATH; staging portal partner logos via node container"
    local -a extra_args=()
    if [[ -n "$third_party" && -d "$third_party" ]]; then
      extra_args+=(-v "${third_party}:/third_party:ro" -e "LOTS_THIRD_PARTY=/third_party")
    fi
    docker run --rm "${extra_args[@]}" -v "$ROOT:/work" -w /work/apps/portal/web \
      node:22-bookworm-slim@sha256:c3de60bf2f9dd0ac6370e6117950ff62d6e339527e7472301c9c78a017978392 \
      node scripts/partner-logos.mjs
  fi
}

resolve_portal_schema_version() {
  local f base num max=0
  shopt -s nullglob
  for f in "$ROOT/apps/portal/internal/db/migrations/"[0-9]*_*.up.sql; do
    base="${f##*/}"
    num="${base%%_*}"
    if [[ "$num" =~ ^[0-9]+$ ]]; then
      num=$((10#$num))
      if (( num > max )); then
        max=$num
      fi
    fi
  done
  shopt -u nullglob
  (( max >= 1 )) || die "failed to detect Portal DB schema version from $ROOT/apps/portal/internal/db/migrations"
  printf '%d\n' "$max"
}

detect_requires_installer() {
  local base_ref="${1:-}" range="" changed="" err_file="" err_msg="" safe_err=""
  if [[ -n "$base_ref" ]]; then
    if ! git -C "$ROOT" cat-file -e "${base_ref}^{commit}" >/dev/null 2>&1; then
      warn "previous published commit ${base_ref} is not reachable in local git history; setting requiresInstaller=true (pass --no-requires-installer to override)"
      return 0
    fi
    range="${base_ref}..HEAD"
  else
    range="HEAD~1..HEAD"
  fi
  if ! err_file="$(umask 077 && mktemp)"; then
    warn "unable to create temp file for git diff ${range}; setting requiresInstaller=true (pass --no-requires-installer to override)"
    return 0
  fi
  if ! changed="$(git -C "$ROOT" diff --name-only "$range" -- k8s/ scripts/platform.sh scripts/lib.sh stack.env 2>"$err_file")"; then
    err_msg="$(<"$err_file")"
    rm -f "$err_file"
    safe_err="$(printf '%s' "${err_msg:-git diff exited non-zero}" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
    safe_err="${safe_err:0:400}"
    warn "git diff ${range} failed (${safe_err:-git diff exited non-zero}); setting requiresInstaller=true (pass --no-requires-installer to override)"
    return 0
  fi
  rm -f "$err_file"
  [[ -n "$changed" ]]
}

# resolve_bundle_requires_installer returns 0 when requiresInstaller should be
# true and 1 when false. Fails closed (returns 0) unless --no-requires-installer
# is passed, a verified prior bundle commit diffs clean, or a confirmed remote
# 404 (first publish) diffs HEAD~1..HEAD clean.
resolve_bundle_requires_installer() {
  local channel="$1" session_reg="$2" req_mode="$3"
  case "$req_mode" in
    true) return 0 ;;
    false) return 1 ;;
  esac
  local jwks_file="${UPDATE_BUNDLE_JWKS_FILE:-}"
  if [[ -z "$jwks_file" ]] && declare -F config_value >/dev/null; then
    jwks_file="$(config_value UPDATE_BUNDLE_JWKS_FILE)"
  fi
  if [[ -z "$jwks_file" && -f "$ROOT/update-bundle-jwks.json" && ! -L "$ROOT/update-bundle-jwks.json" && -r "$ROOT/update-bundle-jwks.json" ]]; then
    jwks_file="$ROOT/update-bundle-jwks.json"
  fi
  if [[ -z "$jwks_file" ]]; then
    warn "UPDATE_BUNDLE_JWKS_FILE is unset; cannot verify previous ${IMAGE_REGISTRY}/bundle:${channel}, setting requiresInstaller=true (set UPDATE_BUNDLE_JWKS_FILE or pass --no-requires-installer to override)"
    return 0
  fi
  if [[ ! -f "$jwks_file" || ! -r "$jwks_file" ]]; then
    warn "UPDATE_BUNDLE_JWKS_FILE is missing or unreadable (${jwks_file}); cannot verify previous ${IMAGE_REGISTRY}/bundle:${channel}, setting requiresInstaller=true (pass --no-requires-installer to override)"
    return 0
  fi
  local -a verify_args=(verify --registry "$IMAGE_REGISTRY" --channel "$channel" --jwks-file "$jwks_file")
  if [[ -n "$session_reg" ]] && ! is_in_cluster_zot_registry "$session_reg"; then
    verify_args+=(--session-registry "$session_reg")
  fi
  [[ -n "${_build_forbidden_jwks_tmp:-}" ]] && verify_args+=(--forbidden-jwks "$_build_forbidden_jwks_tmp")
  local err_file="" prev_json="" verify_err="" safe_err="" prev_commit=""
  if ! err_file="$(umask 077 && mktemp)"; then
    warn "unable to create temp file for lots-bundle verify; setting requiresInstaller=true (pass --no-requires-installer to override)"
    return 0
  fi
  if ! prev_json="$(GOTOOLCHAIN=auto GOWORK=off GOFLAGS='' go -C "$ROOT/apps/lots-updater" run ./cmd/lots-bundle "${verify_args[@]}" 2>"$err_file")"; then
    verify_err="$(<"$err_file")"
    rm -f "$err_file"
    local _err_ln="" _nf_hits=0 _other_err=0
    while IFS= read -r _err_ln; do
      _err_ln="${_err_ln%$'\r'}"
      case "$_err_ln" in
        ""|"go: "*|"exit status 1") ;;
        "lots-bundle: bundle: not found: "*) _nf_hits=$((_nf_hits + 1)) ;;
        *) _other_err=1; break ;;
      esac
    done <<<"$verify_err"
    if (( _nf_hits == 1 && _other_err == 0 )); then
      log "no previous bundle at ${IMAGE_REGISTRY}/bundle:${channel} (first publish); checking HEAD~1..HEAD"
      detect_requires_installer ""
      return $?
    fi
    safe_err="$(printf '%s' "${verify_err:-lots-bundle verify exited non-zero}" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
    safe_err="${safe_err:0:400}"
    warn "lots-bundle verify failed for ${IMAGE_REGISTRY}/bundle:${channel} (${safe_err:-lots-bundle verify exited non-zero}); setting requiresInstaller=true (pass --no-requires-installer to override)"
    return 0
  fi
  rm -f "$err_file"
  if [[ -n "$prev_json" ]]; then
    prev_commit="$(python3 -c 'import json, re, sys
try:
    d = json.loads(sys.stdin.read())
    c = d.get("commit", "") if isinstance(d, dict) else ""
    if isinstance(c, str) and re.fullmatch(r"[0-9a-f]{7,40}", c):
        print(c)
except Exception:
    pass' <<<"$prev_json" 2>/dev/null || true)"
  fi
  if [[ -z "$prev_commit" ]]; then
    warn "lots-bundle verify for ${IMAGE_REGISTRY}/bundle:${channel} returned no valid commit SHA; setting requiresInstaller=true (pass --no-requires-installer to override)"
    return 0
  fi
  detect_requires_installer "$prev_commit"
}

build_portal_broker_forbidden_jwks() {
  local out_file="$1"
  local pub_pem="$STATE_DIR/secrets/portal_broker_signing.pub.pem"
  [[ -f "$pub_pem" && -s "$pub_pem" ]] || return 1
  local jwk_json=""
  jwk_json="$(python3 "$py_brokers" pubkey-jwk "$pub_pem")" ||
    die "failed to derive portal-broker-signing public JWK from ${pub_pem}"
  (
    umask 077
    printf '{"keys":[%s]}\n' "$jwk_json" >"$out_file"
  )
  chmod 0600 "$out_file"
  return 0
}

publish_release_bundle() {
  local channel="$1" signing_key_file="$2" short_sha="$3" session_reg="$4"
  local req_mode="$5" bundle_seq="$6" bundle_notes="$7"
  local schema_ver="" req_installer=0
  local broker_pub_pem="$STATE_DIR/secrets/portal_broker_signing.pub.pem"
  schema_ver="$(resolve_portal_schema_version)"

  if [[ -f "$broker_pub_pem" && -s "$broker_pub_pem" ]]; then
    _build_forbidden_jwks_tmp="$(umask 077 && mktemp "$STATE_DIR/.forbidden-jwks.XXXXXX")" ||
      die "failed to create temporary forbidden-JWKS file in ${STATE_DIR}"
    chmod 0600 "$_build_forbidden_jwks_tmp"
    if ! build_portal_broker_forbidden_jwks "$_build_forbidden_jwks_tmp"; then
      rm -f "$_build_forbidden_jwks_tmp"
      _build_forbidden_jwks_tmp=""
      die "failed to build portal-broker-signing forbidden JWKS from ${broker_pub_pem}"
    fi
  else
    warn "portal-broker-signing public key is missing or empty (${broker_pub_pem}); skipping --forbidden-jwks key-separation check against portal-broker-signing (verify the update-bundle signing key is distinct)"
  fi

  if resolve_bundle_requires_installer "$channel" "$session_reg" "$req_mode"; then
    req_installer=1
  fi

  local publish_images_env="$STATE_DIR/images.env"
  [[ ! -L "$STATE_DIR/images.env" ]] || die "refusing symlink images.env: $STATE_DIR/images.env"
  _build_publish_images_tmp=""
  if [[ -z "$session_reg" ]] && grep -q '^SESSION_IMAGE=zot\.lots\.svc\.cluster\.local:5000/' "$STATE_DIR/images.env" 2>/dev/null; then
    _build_publish_images_tmp="$(umask 077 && mktemp "$STATE_DIR/.bundle-images.env.XXXXXX")" ||
      die "failed to create filtered images.env for lots-bundle publish"
    chmod 0600 "$_build_publish_images_tmp"
    local grep_rc=0
    grep -v '^SESSION_IMAGE=' "$STATE_DIR/images.env" >"$_build_publish_images_tmp" || grep_rc=$?
    (( grep_rc == 0 || grep_rc == 1 )) ||
      die "failed filtering SESSION_IMAGE from $STATE_DIR/images.env (exit ${grep_rc})"
    publish_images_env="$_build_publish_images_tmp"
  fi

  local -a publish_args=(
    publish
    --channel "$channel"
    --images-env "$publish_images_env"
    --key-file "$signing_key_file"
    --registry "$IMAGE_REGISTRY"
    --commit "$short_sha"
    --schema-version "$schema_ver"
  )
  if [[ -n "$session_reg" ]] && ! is_in_cluster_zot_registry "$session_reg"; then
    publish_args+=(--session-registry "$session_reg")
  fi
  if (( req_installer )); then
    publish_args+=(--requires-installer)
  fi
  if [[ -n "$bundle_seq" && "$bundle_seq" != "0" ]]; then
    publish_args+=(--seq "$bundle_seq")
  fi
  if [[ -n "$bundle_notes" ]]; then
    publish_args+=(--notes "$bundle_notes")
  fi
  if [[ -n "${_build_forbidden_jwks_tmp:-}" ]]; then
    publish_args+=(--forbidden-jwks "$_build_forbidden_jwks_tmp")
  fi

  log "publishing signed release bundle to ${IMAGE_REGISTRY}/bundle:${channel} (commit=${short_sha}, schemaVersion=${schema_ver}, requiresInstaller=${req_installer})"
  local pub_rc=0
  GOTOOLCHAIN=auto GOWORK=off GOFLAGS='' go -C "$ROOT/apps/lots-updater" run ./cmd/lots-bundle "${publish_args[@]}" || pub_rc=$?
  if [[ -n "${_build_publish_images_tmp:-}" ]]; then
    rm -f "$_build_publish_images_tmp"
    _build_publish_images_tmp=""
  fi
  return "$pub_rc"
}

cmd_build() {
  local skip_session=0 force_session_tag=0 session_tag_given=0
  local no_push=0 skip_login=0 short_sha_override=""
  local session_tag="${SESSION_IMAGE_TAG:-v10}"
  local publish_channel="" requires_installer_mode="auto" bundle_seq="0" bundle_notes=""
  while (( $# > 0 )); do
    case "$1" in
      --skip-session) skip_session=1; shift ;;
      --force-session-tag) force_session_tag=1; shift ;;
      --no-push) no_push=1; shift ;;
      --skip-login) skip_login=1; shift ;;
      --short-sha)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build: --short-sha requires a value"
        short_sha_override="$2"; shift 2 ;;
      --short-sha=*)
        short_sha_override="${1#--short-sha=}"
        [[ -n "$short_sha_override" ]] || die "build: --short-sha requires a value"
        shift ;;
      --session-tag)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build: --session-tag requires a value"
        session_tag="$2"; session_tag_given=1; shift 2 ;;
      --session-tag=*)
        session_tag="${1#--session-tag=}"
        [[ -n "$session_tag" ]] || die "build: --session-tag requires a value"
        session_tag_given=1; shift ;;
      --publish-channel)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build: --publish-channel requires a value (stable|canary)"
        publish_channel="$2"; shift 2 ;;
      --publish-channel=*)
        publish_channel="${1#--publish-channel=}"
        [[ -n "$publish_channel" ]] || die "build: --publish-channel requires a value (stable|canary)"
        shift ;;
      --requires-installer) requires_installer_mode="true"; shift ;;
      --no-requires-installer) requires_installer_mode="false"; shift ;;
      --seq)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build: --seq requires an integer value"
        bundle_seq="$2"; shift 2 ;;
      --seq=*)
        bundle_seq="${1#--seq=}"
        [[ -n "$bundle_seq" ]] || die "build: --seq requires an integer value"
        shift ;;
      --notes)
        (( $# >= 2 )) || die "build: --notes requires a value"
        bundle_notes="$2"; shift 2 ;;
      --notes=*)
        bundle_notes="${1#--notes=}"; shift ;;
      -h|--help) usage; return 0 ;;
      *) die "build: unknown argument: $1" ;;
    esac
  done
  if (( no_push )) && [[ -n "$publish_channel" ]]; then
    die "build: --no-push cannot be combined with --publish-channel (release bundles require pushed @sha256: digests)"
  fi
  if (( no_push )); then
    skip_login=1
  fi
  if (( skip_login )) && [[ -n "$publish_channel" ]]; then
    die "build: --skip-login cannot be combined with --publish-channel (release publishing requires isolated transient OCI registry login)"
  fi
  if [[ -n "$publish_channel" ]] && [[ -n "$short_sha_override" || -n "${LOTS_BUILD_SHORT_SHA:-}" ]]; then
    die "build: --publish-channel cannot be combined with --short-sha or LOTS_BUILD_SHORT_SHA (release bundles must attest git HEAD so commit and requiresInstaller diff match)"
  fi
  if (( ! skip_session || session_tag_given )); then
    validate_session_image_tag "$session_tag"
  fi
  local signing_key_file=""
  if [[ -n "$publish_channel" ]]; then
    case "$publish_channel" in
      stable|canary) ;;
      *) die "build: invalid --publish-channel '${publish_channel}' (must be stable or canary)" ;;
    esac
    [[ "$bundle_seq" =~ ^[0-9]+$ ]] || die "build: invalid --seq '${bundle_seq}' (must be a non-negative integer)"
    signing_key_file="$(config_value UPDATE_BUNDLE_SIGNING_KEY_FILE)"
    [[ -n "$signing_key_file" && -f "$signing_key_file" && -r "$signing_key_file" ]] ||
      die "build --publish-channel requires a readable UPDATE_BUNDLE_SIGNING_KEY_FILE in config.env or environment"
  fi

  local short_sha_input="${short_sha_override:-${LOTS_BUILD_SHORT_SHA:-}}"
  need_cmd docker
  if [[ -z "$short_sha_input" ]] || [[ -n "$publish_channel" && "$requires_installer_mode" == "auto" ]]; then
    need_cmd git
  fi
  need_cmd go
  IMAGE_REGISTRY="$(resolve_effective_image_registry)"
  IMAGE_REGISTRY="${IMAGE_REGISTRY%/}"

  local session_reg="" session_img="" session_base_upstream_img="" session_chrome_img="" session_agents_img="" session_addon_vols="" short_sha zot_session_reg=0
  session_reg="$(resolve_session_image_registry)"
  if is_in_cluster_zot_registry "$session_reg"; then
    zot_session_reg=1
  fi
  if [[ -L "$STATE_DIR/images.env" ]]; then
    die "refusing symlink images.env: $STATE_DIR/images.env"
  fi
  if [[ -n "${SESSION_BASE_UPSTREAM_IMAGE:-}" ]]; then
    session_base_upstream_img="${SESSION_BASE_UPSTREAM_IMAGE}"
  elif [[ ! -L "$STATE_DIR/images.env" && -f "$STATE_DIR/images.env" ]]; then
    session_base_upstream_img="$(_env_file_value "$STATE_DIR/images.env" SESSION_BASE_UPSTREAM_IMAGE)"
  fi
  if [[ -z "$session_base_upstream_img" && ! -L "$ROOT/images.env" && -f "$ROOT/images.env" ]]; then
    session_base_upstream_img="$(_env_file_value "$ROOT/images.env" SESSION_BASE_UPSTREAM_IMAGE)"
  fi
  if (( ! no_push )) && [[ -n "$session_base_upstream_img" ]]; then
    [[ "$session_base_upstream_img" != -* && "$session_base_upstream_img" != *$'\n'* && "$session_base_upstream_img" =~ ^[^[:space:]@]+@sha256:[0-9a-f]{64}$ ]] ||
      die "SESSION_BASE_UPSTREAM_IMAGE must be pinned with @sha256:<64-hex> (got: ${session_base_upstream_img})"
  fi
  if (( zot_session_reg )); then
    log "session images live in CP Zot (${session_reg}) and are installed via 'make install-session-image' after 'make k8s-install-cp'; skipping session-base push during build"
    if [[ -n "${SESSION_IMAGE:-}" ]]; then
      session_img="${SESSION_IMAGE}"
    elif [[ ! -L "$STATE_DIR/images.env" && -f "$STATE_DIR/images.env" ]]; then
      session_img="$(_env_file_value "$STATE_DIR/images.env" SESSION_IMAGE)"
    fi
    if [[ ! -L "$STATE_DIR/images.env" && -f "$STATE_DIR/images.env" ]]; then
      session_chrome_img="$(_env_file_value "$STATE_DIR/images.env" SESSION_ADDON_CHROME_IMAGE)"
      session_agents_img="$(_env_file_value "$STATE_DIR/images.env" SESSION_ADDON_AGENTS_IMAGE)"
      session_addon_vols="$(_env_file_value "$STATE_DIR/images.env" SESSION_ADDON_IMAGE_VOLUMES)"
    fi
    if (( ! no_push )) && [[ -n "$session_img" ]]; then
      [[ "$session_img" != -* && "$session_img" != *$'\n'* && "$session_img" =~ ^[^[:space:]@]+@sha256:[0-9a-f]{64}$ ]] ||
        die "SESSION_IMAGE must be pinned with @sha256:<64-hex> (got: ${session_img})"
    fi
  elif (( skip_session )); then
    if (( ! no_push )); then
      session_img="$(resolve_existing_session_image)"
      log "skipping session build; reusing SESSION_IMAGE=${session_img}"
    else
      log "skipping session build (--no-push --skip-session)"
    fi
  fi
  short_sha="$(resolve_build_short_sha "$short_sha_input")"
  resolve_cp_project_id
  ensure_state_dir

  _build_oci_hosts=()
  _build_forbidden_jwks_tmp=""
  _build_docker_config_tmp=""
  _build_isolated_docker_config=0
  _build_had_docker_config=0
  _build_prev_docker_config=""
  _build_registry="$IMAGE_REGISTRY"
  _build_tag="$short_sha"
  _build_no_push="$no_push"
  trap '_cleanup_cmd_build' EXIT
  trap '_cleanup_cmd_build; trap - EXIT RETURN' RETURN
  resolve_oci_source_url >/dev/null
  if (( ! skip_login )); then
    _setup_isolated_docker_config
    if (( skip_session || zot_session_reg )); then
      oci_login_registries "$IMAGE_REGISTRY"
    else
      oci_login_registries "$IMAGE_REGISTRY" "$session_reg"
    fi
  elif (( ! no_push )); then
    warn "build --skip-login: skipping isolated transient OCI registry login; ensure DOCKER_CONFIG holds only a short-lived token and run docker logout / remove temporary DOCKER_CONFIG after pushing"
  fi

  local plat
  plat="$(detect_platform)"
  if [[ "$plat" == "linux/arm64" ]]; then
    warn "Host is arm64: building portal, model-gateway, ssh-gateway, kube-gateway, git-gateway, build-gateway, internal-proxy, cred-provider, lots-cri-cred-provider, broker-gateway, lots-updater, tasks, and lots-runner-volume for linux/arm64; sandboxes/coding-agents still pins linux/amd64 agent binaries (use an x86_64 Linux host or GCE VM to execute Claude/agy/Pi inside microVM sandboxes)"
  fi

  stage_portal_logos

  local portal_img gw_img ssh_gw_img kube_gw_img git_gw_img build_gw_img internal_proxy_img cred_img cri_cred_img broker_img agent_img="" updater_img tasks_img runner_vol_img
  local portal_build_args=(-f "$ROOT/apps/portal/Dockerfile" --build-arg "LOTS_GIT_SHA=${short_sha}")
  if [[ "$bundle_seq" =~ ^[1-9][0-9]*$ ]]; then
    portal_build_args+=(--build-arg "LOTS_BUNDLE_SEQ=${bundle_seq}")
  fi
  if [[ -n "${KUBERNETES_VERSION:-}" ]]; then
    portal_build_args+=(--build-arg "LOTS_K8S_VERSION=${KUBERNETES_VERSION}")
  fi
  if [[ -n "${SUBSTRATE_VERSION:-}" ]]; then
    portal_build_args+=(--build-arg "LOTS_SUBSTRATE_VERSION=${SUBSTRATE_VERSION}")
  fi
  portal_img="$(build_and_push portal "$ROOT" "$plat" "${portal_build_args[@]}")"
  gw_img="$(build_and_push model-gateway "$ROOT" "$plat" -f "$ROOT/apps/model-gateway/Dockerfile")"
  ssh_gw_img="$(build_and_push ssh-gateway "$ROOT" "$plat" -f "$ROOT/apps/ssh-gateway/Dockerfile")"
  kube_gw_img="$(build_and_push kube-gateway "$ROOT" "$plat" -f "$ROOT/apps/kube-gateway/Dockerfile")"
  git_gw_img="$(build_and_push git-gateway "$ROOT" "$plat" -f "$ROOT/apps/git-gateway/Dockerfile")"
  build_gw_img="$(build_and_push build-gateway "$ROOT" "$plat" -f "$ROOT/apps/build-gateway/Dockerfile")"
  internal_proxy_img="$(build_and_push internal-proxy "$ROOT" "$plat" -f "$ROOT/apps/internal-proxy/Dockerfile")"
  cred_img="$(build_and_push cred-provider "$ROOT/apps/cred-provider" "$plat")"
  cri_cred_img="$(build_and_push lots-cri-cred-provider "$ROOT" "$plat" -f "$ROOT/tools/lots-cri-cred-provider/Dockerfile")"
  broker_img="$(build_and_push broker-gateway "$ROOT" "$plat" -f "$ROOT/apps/broker-gateway/Dockerfile")"
  if [[ -d "$ROOT/apps/lots-agent" ]]; then
    agent_img="$(build_and_push lots-agent "$ROOT" "$plat" -f "$ROOT/apps/lots-agent/Dockerfile")"
  fi
  updater_img="$(build_and_push lots-updater "$ROOT" "$plat" -f "$ROOT/apps/lots-updater/Dockerfile")"
  tasks_img="$(build_and_push taskd "$ROOT" "$plat" -f "$ROOT/apps/taskd/Dockerfile")"
  runner_vol_img="$(build_and_push lots-runner-volume "$ROOT" "$plat" -f "$ROOT/tools/lots-runner-volume/Dockerfile")"
  if (( ! skip_session && ! zot_session_reg )); then
    session_img="$(build_and_push_session "$session_reg" "$session_tag" "$ROOT/sandboxes/coding-agents" "$force_session_tag")"
  fi

  if (( no_push )); then
    log "--no-push set: skipped pushing and preserved $STATE_DIR/images.env; locally tagged images with :${short_sha}"
  else
    if [[ -L "$STATE_DIR/images.env" ]]; then
      die "refusing symlink images.env: $STATE_DIR/images.env"
    fi
    if [[ -n "$session_img" ]]; then
      [[ "$session_img" != -* && "$session_img" != *$'\n'* && "$session_img" =~ ^[^[:space:]@]+@sha256:[0-9a-f]{64}$ ]] ||
        die "SESSION_IMAGE must be pinned with @sha256:<64-hex> (got: ${session_img})"
    fi
    local imgs_tmp=""
    imgs_tmp="$(umask 077 && mktemp "$STATE_DIR/.images.env.XXXXXX")" ||
      die "failed to create temporary images.env in $STATE_DIR"
    chmod 0600 "$imgs_tmp"
    {
      printf 'PORTAL_IMAGE=%s\nMODEL_GATEWAY_IMAGE=%s\nSSH_GATEWAY_IMAGE=%s\nKUBE_GATEWAY_IMAGE=%s\nGIT_GATEWAY_IMAGE=%s\nBUILD_GATEWAY_IMAGE=%s\nINTERNAL_PROXY_IMAGE=%s\nCRED_PROVIDER_IMAGE=%s\nLOTS_CRI_CRED_PROVIDER_IMAGE=%s\nBROKER_GATEWAY_IMAGE=%s\nLOTS_UPDATER_IMAGE=%s\nTASKD_IMAGE=%s\nLOTS_RUNNER_VOLUME_IMAGE=%s\n' \
        "$portal_img" "$gw_img" "$ssh_gw_img" "$kube_gw_img" "$git_gw_img" "$build_gw_img" "$internal_proxy_img" "$cred_img" "$cri_cred_img" "$broker_img" "$updater_img" "$tasks_img" "$runner_vol_img"
      if [[ -n "$session_base_upstream_img" ]]; then
        printf 'SESSION_BASE_UPSTREAM_IMAGE=%s\n' "$session_base_upstream_img"
      fi
      if [[ -n "$session_img" ]]; then
        printf 'SESSION_IMAGE=%s\n' "$session_img"
      fi
      if [[ -n "$session_chrome_img" ]]; then
        printf 'SESSION_ADDON_CHROME_IMAGE=%s\n' "$session_chrome_img"
      fi
      if [[ -n "$session_agents_img" ]]; then
        printf 'SESSION_ADDON_AGENTS_IMAGE=%s\n' "$session_agents_img"
      fi
      if [[ -n "$session_addon_vols" ]]; then
        printf 'SESSION_ADDON_IMAGE_VOLUMES=%s\n' "$session_addon_vols"
      fi
      if [[ -n "$agent_img" ]]; then
        printf 'LOTS_AGENT_IMAGE=%s\n' "$agent_img"
      fi
    } >"$imgs_tmp"
    mv -f "$imgs_tmp" "$STATE_DIR/images.env"
    log "wrote pinned image digests to $STATE_DIR/images.env"
  fi

  if [[ -n "$publish_channel" ]]; then
    local pub_session_reg="$session_reg"
    if [[ -z "$pub_session_reg" ]]; then
      pub_session_reg="$(resolve_session_image_registry)"
    fi
    if is_in_cluster_zot_registry "$pub_session_reg"; then
      pub_session_reg=""
    fi
    publish_release_bundle "$publish_channel" "$signing_key_file" "$short_sha" "$pub_session_reg" "$requires_installer_mode" "$bundle_seq" "$bundle_notes"
  fi
}

resolve_svc_endpoint() {
  local ctx="$1" ns="$2" svc="$3" svc_port="$4"
  local ext_ip="" lb_ep="" svc_type=""
  ext_ip="$(kubectl --context "$ctx" -n "$ns" get svc "$svc" -o jsonpath='{.spec.externalIPs[0]}' 2>/dev/null || true)"
  if [[ -n "$ext_ip" ]]; then
    printf '%s:%s\n' "$ext_ip" "$svc_port"
    return 0
  fi
  lb_ep="$(kubectl --context "$ctx" -n "$ns" get svc "$svc" -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  if [[ -n "$lb_ep" ]]; then
    printf '%s:%s\n' "$lb_ep" "$svc_port"
    return 0
  fi
  svc_type="$(kubectl --context "$ctx" -n "$ns" get svc "$svc" -o jsonpath='{.spec.type}' 2>/dev/null || true)"
  if [[ "$svc_type" == "NodePort" ]]; then
    local node_ip="" node_port=""
    node_ip="$(resolve_local_node_ip "$ctx")"
    [[ -n "$node_ip" ]] || return 1
    node_port="$(kubectl --context "$ctx" -n "$ns" get svc "$svc" -o jsonpath="{.spec.ports[?(@.port==${svc_port})].nodePort}" 2>/dev/null || true)"
    node_port="${node_port%% *}"
    if [[ -z "$node_port" ]]; then
      node_port="$(kubectl --context "$ctx" -n "$ns" get svc "$svc" -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null || true)"
    fi
    [[ -n "$node_port" ]] || return 1
    printf '%s:%s\n' "$node_ip" "$node_port"
    return 0
  fi
  if [[ "$svc_type" != "LoadBalancer" ]]; then
    return 1
  fi

  local _
  for _ in $(seq 1 60); do
    lb_ep="$(kubectl --context "$ctx" -n "$ns" get svc "$svc" -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    if [[ -n "$lb_ep" ]]; then
      printf '%s:%s\n' "$lb_ep" "$svc_port"
      return 0
    fi
    sleep 3
  done
  return 1
}

sync_seaweedfs_config() {
  if declare -F export_control_plane_url >/dev/null; then
    export_control_plane_url
  fi
  python3 "$py_seaweedfs" iam-secret "$STATE_DIR/brokers" "$STATE_DIR/secrets" |
    kubectl --context "$CP_CONTEXT" apply -f -
}

wait_seaweedfs_ready() {
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status statefulset/seaweedfs --timeout=180s
  kubectl --context "$CP_CONTEXT" -n lots-cp wait --for=condition=Ready pod/seaweedfs-0 --timeout=180s
}

create_seaweedfs_bucket() {
  local bucket="$1"
  kubectl --context "$CP_CONTEXT" -n lots-cp exec seaweedfs-0 -- \
    sh -c "printf 's3.bucket.create -name %s\n' '${bucket}' | weed shell -master=127.0.0.1:9333" >/dev/null 2>&1 || true
}

resolve_cp_project_id() {
  # PROJECT_ID is optional outside GCP-only features (ADR-036); never synthesize
  # a fake "local-project" into Portal, sandboxes, or model-gateway.
  :
}

validate_observability_settings() {
  local with_gcp_obs="$1"
  [[ "$OBS_RETENTION" =~ ^[0-9]+h$ ]] ||
    die "OBS_RETENTION must be an integer hour duration like 72h or 168h: ${OBS_RETENTION}"
  if (( with_gcp_obs )) && [[ -n "$OTEL_GCP_SA_EMAIL" ]]; then
    [[ "$OTEL_GCP_SA_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] ||
      die "OTEL_GCP_SA_EMAIL must be a valid GCP service account email: ${OTEL_GCP_SA_EMAIL}"
  fi
}

ensure_ecdsa_p256_keypair() {
  local priv="$1" pub="$2" regen_pub=0
  mkdir -p "$(dirname "$priv")" "$(dirname "$pub")"
  if [[ ! -s "$priv" ]]; then
    (
      umask 077
      local err_file=""
      err_file="$(mktemp)"
      trap 'rm -f "$err_file"' EXIT
      if ! openssl ecparam -name prime256v1 -genkey -noout -out "$priv" 2>"$err_file"; then
        cat "$err_file" >&2
        exit 1
      fi
    ) || die "failed to generate ECDSA P-256 private key at ${priv}"
    regen_pub=1
  fi
  chmod 600 "$priv"
  if (( regen_pub )) || [[ ! -s "$pub" ]]; then
    (
      umask 077
      local err_file=""
      err_file="$(mktemp)"
      trap 'rm -f "$err_file"' EXIT
      if ! openssl pkey -in "$priv" -pubout -out "$pub" 2>"$err_file"; then
        cat "$err_file" >&2
        exit 1
      fi
    ) || die "failed to derive ECDSA P-256 public key at ${pub}"
  fi
}

enroll_broker_allowlist() {
  local bid="$1" jwk_json="$2"
  validate_broker_id "$bid" "enroll-broker"
  [[ -n "$jwk_json" ]] || die "enroll_broker_allowlist requires a non-empty public JWK JSON"
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (control-plane kubectl context) to enroll broker ${bid}"
  local brokers_helper="${py_brokers:-$ROOT/scripts/lib/brokers.py}"
  local canonical_jwk=""
  canonical_jwk="$(printf '%s' "$jwk_json" | python3 "$brokers_helper" validate-jwk)" ||
    die "invalid ECDSA P-256 public JWK for broker ${bid}"
  [[ "$canonical_jwk" != *'$'* && "$canonical_jwk" != *"'"* && "$canonical_jwk" != *$'\n'* ]] ||
    die "canonical public JWK for broker ${bid} contains disallowed characters"
  if kubectl --context "$CP_CONTEXT" -n lots-cp get statefulset portal-postgres >/dev/null 2>&1; then
    kubectl --context "$CP_CONTEXT" -n lots-cp exec -i statefulset/portal-postgres -- \
      psql -U portal_app -d portal -v ON_ERROR_STOP=1 -v bid="$bid" <<SQL >/dev/null
INSERT INTO broker_allowlist (broker_id, public_jwk_json, label, enabled)
VALUES (:'bid', \$jwk\$${canonical_jwk}\$jwk\$::jsonb, :'bid', true)
ON CONFLICT (broker_id) DO UPDATE
  SET public_jwk_json = EXCLUDED.public_jwk_json,
      enabled = true,
      updated_at = NOW();
SELECT pg_notify('lots_broker_events', json_build_object('event', 'allowlist_upsert', 'brokerId', :'bid')::text);
SQL
  else
    warn "portal-postgres not yet running in ${CP_CONTEXT}; skipping immediate broker_allowlist SQL enroll for ${bid}"
  fi
}

ensure_broker_signing_identity() {
  local bid="$1"
  local bdir="$STATE_DIR/brokers/$bid"
  mkdir -p "$bdir"
  chmod 700 "$bdir"
  ensure_ecdsa_p256_keypair "$bdir/signing.key" "$bdir/signing.pub.pem"
  python3 "$py_brokers" pubkey-jwk "$bdir/signing.pub.pem" >"$bdir/public.jwk.json"
  chmod 600 "$bdir/public.jwk.json"
}

provision_broker_db() {
  local bid="$1"
  sanitize_broker_db_id "$bid" >/dev/null
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (control-plane kubectl context) to provision broker DB for ${bid}"
  kubectl --context "$CP_CONTEXT" -n lots-cp get deploy/portal >/dev/null 2>&1 ||
    die "deploy/portal is not installed in ${CP_CONTEXT} (namespace lots-cp); install the control plane before provisioning broker ${bid} databases"
  log "provisioning central PostgreSQL databases for broker ${bid} (${CP_CONTEXT})"
  kubectl --context "$CP_CONTEXT" -n lots-cp exec deploy/portal -- \
    /portal -mode=provision-broker-db -broker-id="$bid"
}

drop_broker_db() {
  local bid="$1"
  sanitize_broker_db_id "$bid" >/dev/null
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (control-plane kubectl context) to drop broker DB for ${bid}"
  if ! kubectl --context "$CP_CONTEXT" -n lots-cp get deploy/portal >/dev/null 2>&1; then
    warn "deploy/portal not found in ${CP_CONTEXT}; skipping drop-broker-db for ${bid}"
    return 0
  fi
  log "dropping central PostgreSQL databases for broker ${bid} (${CP_CONTEXT})"
  kubectl --context "$CP_CONTEXT" -n lots-cp exec deploy/portal -- \
    /portal -mode=drop-broker-db -broker-id="$bid"
}

stage_cp_microvm_assets() {
  if [[ "${SKIP_MICROVM_STAGE:-0}" == "1" ]]; then
    return 0
  fi
  kubectl --context "$CP_CONTEXT" -n lots-cp get statefulset seaweedfs >/dev/null 2>&1 || return 0
  create_seaweedfs_bucket "microvm-assets"
  local assets_newly_created=0
  if [[ ! -s "$STATE_DIR/secrets/s3_assets_access_key" || ! -s "$STATE_DIR/secrets/s3_assets_secret_key" ]]; then
    assets_newly_created=1
  fi
  ensure_secret_file "$STATE_DIR/secrets/s3_assets_access_key" 12
  ensure_secret_file "$STATE_DIR/secrets/s3_assets_secret_key" 24
  if (( assets_newly_created )); then
    sync_seaweedfs_config
    kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart statefulset/seaweedfs
  fi
  wait_seaweedfs_ready
  local sub_src tmpl arch_csv
  sub_src="$(ensure_substrate_checkout)"
  tmpl="${sub_src}/manifests/ate-install/sandboxconfig-microvm.yaml.tmpl"
  arch_csv="${MICROVM_ASSET_ARCHES:-amd64}"
  local a
  IFS=',' read -r -a _arches <<<"$arch_csv"
  for a in "${_arches[@]}"; do
    ensure_microvm_assets_local "$sub_src" "$a"
  done
  log "staging verified microVM assets (${arch_csv}) to SeaweedFS s3://microvm-assets/ on ${CP_CONTEXT}"
  python3 "$py_seaweedfs" stage-microvm "$CP_CONTEXT" "https://seaweedfs-s3.lots-cp.svc.cluster.local:8333" \
    "$STATE_DIR/secrets/s3_assets_access_key" \
    "$STATE_DIR/secrets/s3_assets_secret_key" \
    "$sub_src" "$tmpl" "$arch_csv" >/dev/null
}

cmd_enroll_broker() {
  need_cmd kubectl
  local bid="${1:-}" jwk_arg="${2:-}"
  validate_broker_id "$bid" "enroll-broker"
  [[ -n "$jwk_arg" ]] || die "usage: scripts/platform.sh enroll-broker <broker-id> <public-jwk-json-or-file>"
  local jwk_json="$jwk_arg"
  if [[ -f "$jwk_arg" ]]; then
    jwk_json="$(<"$jwk_arg")"
  fi
  local brokers_helper="${py_brokers:-$ROOT/scripts/lib/brokers.py}"
  jwk_json="$(printf '%s' "$jwk_json" | python3 "$brokers_helper" validate-jwk)" ||
    die "invalid ECDSA P-256 public JWK for broker ${bid}"
  ensure_state_dir
  if kubectl --context "$CP_CONTEXT" -n lots-cp get statefulset seaweedfs >/dev/null 2>&1; then
    create_seaweedfs_bucket "snapshots-${bid}"
    create_seaweedfs_bucket "microvm-assets"
    if declare -F stage_cp_microvm_assets >/dev/null; then
      stage_cp_microvm_assets
    fi
  fi
  provision_broker_db "$bid"
  enroll_broker_allowlist "$bid" "$jwk_json"
  log "enrolled broker ${bid} ECDSA P-256 public JWK and provisioned broker databases (${CP_CONTEXT})"
}

ensure_substrate_checkout() {
  local src="${BUILD_DIR}/substrate"
  mkdir -p "${BUILD_DIR}"
  if [[ ! -d "${src}/.git" ]]; then
    log "cloning Agent Substrate ${SUBSTRATE_VERSION} into ${src}"
    git clone -q --filter=blob:none https://github.com/agent-substrate/substrate.git "$src"
  fi
  if ! git -C "$src" rev-parse -q --verify "refs/tags/${SUBSTRATE_VERSION}^{commit}" >/dev/null 2>&1; then
    git -C "$src" fetch -q --tags origin
  fi
  local rev
  rev="$(git -C "$src" rev-parse --verify "refs/tags/${SUBSTRATE_VERSION}^{commit}")"
  require_substrate_commit "$rev"
  git -C "$src" -c advice.detachedHead=false checkout -q "$rev"
  printf '%s\n' "$src"
}

verify_file_sha256() {
  local file="$1" expected="$2" label="$3"
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] ||
    die "missing or invalid pinned SHA-256 digest for ${label}: ${expected:-empty}"
  local actual=""
  actual="$(sha256_hex "$file")"
  [[ "$actual" == "$expected" ]] ||
    die "SHA-256 mismatch for ${label}: got ${actual}, expected ${expected}"
}

ensure_microvm_assets_local() {
  local sub_src="$1" arch="$2"
  local out_dir="${sub_src}/bin/microvm-assets/${arch}"
  if [[ -f "${out_dir}/cloud-hypervisor" && -f "${out_dir}/virtiofsd" &&
    -f "${out_dir}/vmlinux" && -f "${out_dir}/rootfs.img" ]]; then
    return 0
  fi
  need_cmd curl
  need_cmd zstd
  need_cmd tar

  local ch_asset="" kata_sha="" kata_substrate_sha="" ch_sha=""
  case "$arch" in
    amd64)
      ch_asset="cloud-hypervisor-static"
      kata_sha="${KATA_LINUX_AMD64_SHA256:-}"
      kata_substrate_sha="${KATA_SUBSTRATE_LINUX_AMD64_SHA256:-}"
      ch_sha="${CLOUD_HYPERVISOR_LINUX_AMD64_SHA256:-}" ;;
    arm64)
      ch_asset="cloud-hypervisor-static-aarch64"
      kata_sha="${KATA_LINUX_ARM64_SHA256:-}"
      kata_substrate_sha="${KATA_SUBSTRATE_LINUX_ARM64_SHA256:-}"
      ch_sha="${CLOUD_HYPERVISOR_LINUX_ARM64_SHA256:-}" ;;
    *) die "unsupported microVM architecture: ${arch}" ;;
  esac
  local kata_ver="${KATA_VERSION:-}" ch_ver="${CLOUD_HYPERVISOR_VERSION:-}"
  [[ -n "$kata_ver" && -n "$ch_ver" ]] || die "KATA_VERSION and CLOUD_HYPERVISOR_VERSION must be set in versions.env"
  [[ "$kata_sha" =~ ^[0-9a-f]{64}$ ]] || die "missing or invalid Kata ${arch} SHA-256 pin in versions.env"
  [[ "$kata_substrate_sha" =~ ^[0-9a-f]{64}$ ]] || die "missing or invalid Kata Substrate ${arch} SHA-256 pin in versions.env"
  [[ "$ch_sha" =~ ^[0-9a-f]{64}$ ]] || die "missing or invalid Cloud Hypervisor ${arch} SHA-256 pin in versions.env"

  local microvm_go="${sub_src}/cmd/ate-setup/internal/steps/microvm.go"
  if [[ -f "$microvm_go" ]]; then
    local sub_kata_ver="" sub_ch_ver=""
    sub_kata_ver="$(sed -n 's/.*defaultKataVersion[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$microvm_go")"
    sub_kata_ver="${sub_kata_ver%%$'\n'*}"
    sub_ch_ver="$(sed -n 's/.*defaultCloudHypervisorVersion[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$microvm_go")"
    sub_ch_ver="${sub_ch_ver%%$'\n'*}"
    if [[ -n "$sub_kata_ver" && "$sub_kata_ver" != "$kata_ver" ]]; then
      die "Substrate microvm.go defaultKataVersion (${sub_kata_ver}) differs from pinned KATA_VERSION (${kata_ver}); update versions.env and SHA-256 pins"
    fi
    if [[ -n "$sub_ch_ver" && "$sub_ch_ver" != "$ch_ver" ]]; then
      die "Substrate microvm.go defaultCloudHypervisorVersion (${sub_ch_ver}) differs from pinned CLOUD_HYPERVISOR_VERSION (${ch_ver}); update versions.env and SHA-256 pins"
    fi
  fi

  log "assembling microVM assets locally for ${arch} (kata ${kata_ver}, cloud-hypervisor ${ch_ver})"
  (
    local work_tmp
    work_tmp="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$work_tmp'" EXIT
    local kata_substrate_url="https://github.com/kata-containers/kata-containers/releases/download/${kata_ver}/kata-static-substrate-${kata_ver}-${arch}.tar.zst"
    local kata_url="https://github.com/kata-containers/kata-containers/releases/download/${kata_ver}/kata-static-${kata_ver}-${arch}.tar.zst"
    local ch_url="https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/${ch_ver}/${ch_asset}"
    curl -fsSL "$kata_substrate_url" -o "${work_tmp}/kata-substrate.tar.zst"
    verify_file_sha256 "${work_tmp}/kata-substrate.tar.zst" "$kata_substrate_sha" "kata-static-substrate-${kata_ver}-${arch}.tar.zst"
    curl -fsSL "$kata_url" -o "${work_tmp}/kata.tar.zst"
    verify_file_sha256 "${work_tmp}/kata.tar.zst" "$kata_sha" "kata-static-${kata_ver}-${arch}.tar.zst"
    curl -fsSL "$ch_url" -o "${work_tmp}/cloud-hypervisor"
    verify_file_sha256 "${work_tmp}/cloud-hypervisor" "$ch_sha" "${ch_asset} (${ch_ver})"
    mkdir -p "${work_tmp}/kata-substrate" "${work_tmp}/kata-static"
    zstd -dc "${work_tmp}/kata-substrate.tar.zst" | tar -xf - -C "${work_tmp}/kata-substrate"
    zstd -dc "${work_tmp}/kata.tar.zst" | tar -xf - -C "${work_tmp}/kata-static"
    mkdir -p "$out_dir"
    cp -L "${work_tmp}/kata-substrate/opt/kata/share/kata-containers/vmlinux.container" "${out_dir}/vmlinux"
    cp -L "${work_tmp}/kata-substrate/opt/kata/share/kata-containers/kata-containers-substrate.img" "${out_dir}/rootfs.img"
    cp -L "${work_tmp}/kata-static/opt/kata/libexec/virtiofsd" "${out_dir}/virtiofsd"
    install -m 755 "${work_tmp}/cloud-hypervisor" "${out_dir}/cloud-hypervisor"
    chmod 755 "${out_dir}/virtiofsd"
    chmod 644 "${out_dir}/vmlinux" "${out_dir}/rootfs.img"
  )
}

stage_microvm_assets_seaweedfs() {
  local sub_src="$1" s3_url="$2"
  local tmpl="${sub_src}/manifests/ate-install/sandboxconfig-microvm.yaml.tmpl"
  [[ -f "$tmpl" ]] || die "missing microVM SandboxConfig template: ${tmpl}"

  local arch_csv="" local_arch
  local_arch="$(go env GOARCH 2>/dev/null || true)"
  if [[ "$local_arch" != "amd64" && "$local_arch" != "arm64" ]]; then
    case "$(uname -m)" in
      x86_64|amd64) local_arch="amd64" ;;
      aarch64|arm64) local_arch="arm64" ;;
      *) die "unsupported host architecture for microVM assets: $(uname -m)" ;;
    esac
  fi

  local -a arches=()
  local node_arches a seen=""
  local -a raw_arches=()
  node_arches="$(kubectl --context "$BROKER_CONTEXT" get nodes -o jsonpath='{.items[*].status.nodeInfo.architecture}' 2>/dev/null || true)"
  read -r -a raw_arches <<<"$node_arches"
  for a in "${raw_arches[@]}"; do
    if [[ "$a" == "amd64" || "$a" == "arm64" ]] && [[ ",${seen}," != *",${a},"* ]]; then
      arches+=("$a")
      seen="${seen:+${seen},}${a}"
    fi
  done
  if (( ${#arches[@]} == 0 )); then
    arches=("$local_arch")
  fi

  local target_arch
  for target_arch in "${arches[@]}"; do
    ensure_microvm_assets_local "$sub_src" "$target_arch"
    arch_csv="${arch_csv:+${arch_csv},}${target_arch}"
  done

  log "staging verified microVM assets (${arch_csv}) to SeaweedFS s3://microvm-assets/ and applying SandboxConfig/microvm"
  python3 "$py_seaweedfs" stage-microvm "$CP_CONTEXT" "$s3_url" \
    "$STATE_DIR/secrets/s3_assets_access_key" \
    "$STATE_DIR/secrets/s3_assets_secret_key" \
    "$sub_src" "$tmpl" "$arch_csv" |
    kubectl --context "$BROKER_CONTEXT" apply -f -
}

load_oauth_env() {
  local env_file="$1"
  [[ -f "$env_file" ]] || return 0
  local key val
  while IFS= read -r -d '' key && IFS= read -r -d '' val; do
    case "$key" in
      PORTAL_DOMAIN) [[ -n "$ingress_domain" ]] || ingress_domain="$val" ;;
      OAUTH_CLIENT_ID) [[ -n "$oidc_client_id" ]] || oidc_client_id="$val" ;;
      OAUTH_CLIENT_SECRET) [[ -n "$oidc_client_secret" ]] || oidc_client_secret="$val" ;;
      OIDC_ISSUER_URL) [[ -n "$oidc_issuer_url" ]] || oidc_issuer_url="$val" ;;
      OAUTH_ALLOWED_EMAILS) [[ -n "$allowed_emails" ]] || allowed_emails="$val" ;;
      OAUTH_ALLOWED_DOMAINS) [[ -n "$allowed_domains" ]] || allowed_domains="$val" ;;
      ADMIN_EMAILS) [[ -n "$admin_emails" ]] || admin_emails="$val" ;;
    esac
  done < <(python3 "$py_dotenv" export "$env_file" \
    PORTAL_DOMAIN OAUTH_CLIENT_ID OAUTH_CLIENT_SECRET OIDC_ISSUER_URL \
    OAUTH_ALLOWED_EMAILS OAUTH_ALLOWED_DOMAINS ADMIN_EMAILS)
}

validate_ingress_value() {
  local field="$1" raw="$2"
  python3 "$py_dotenv" validate "$field" "$raw"
}

resolve_portal_auth_config() {
  oidc_client_id="$OAUTH_CLIENT_ID"
  oidc_issuer_url="${OIDC_ISSUER_URL:-}"
  allowed_emails="$OAUTH_ALLOWED_EMAILS"
  allowed_domains="$OAUTH_ALLOWED_DOMAINS"
  admin_emails="$ADMIN_EMAILS"
  local ingress_domain="" oidc_client_secret=""
  load_oauth_env "$STATE_DIR/secrets/oauth.env"
  [[ -n "$oidc_client_id" ]] || die "portal requires OAUTH_CLIENT_ID (in env, config.env, or $STATE_DIR/secrets/oauth.env)"
  [[ -n "$admin_emails" ]] || die "portal requires at least one bootstrap admin in ADMIN_EMAILS (in env, config.env, or $STATE_DIR/secrets/oauth.env)"
  if [[ -n "$oidc_issuer_url" ]]; then
    oidc_issuer_url="$(validate_ingress_value issuer-url "$oidc_issuer_url")"
  fi
  admin_emails="$(validate_ingress_value emails "$admin_emails")"
  [[ -n "$admin_emails" ]] || die "portal requires at least one valid email in ADMIN_EMAILS"
  if [[ -n "$allowed_emails" ]]; then
    allowed_emails="$(validate_ingress_value emails "$allowed_emails")"
  fi
  if [[ -n "$allowed_domains" ]]; then
    allowed_domains="$(validate_ingress_value domains "$allowed_domains")"
  fi
}

resolve_and_validate_ingress_config() {
  ingress_domain="$PORTAL_DOMAIN"
  oidc_client_id="$OAUTH_CLIENT_ID"
  oidc_client_secret="$(config_value OAUTH_CLIENT_SECRET)"
  oidc_issuer_url="${OIDC_ISSUER_URL:-}"
  allowed_emails="$OAUTH_ALLOWED_EMAILS"
  allowed_domains="$OAUTH_ALLOWED_DOMAINS"
  admin_emails="$ADMIN_EMAILS"

  load_oauth_env "$STATE_DIR/secrets/oauth.env"
  [[ -n "$ingress_domain" ]] || die "ingress requires PORTAL_DOMAIN (in env, config.env, or $STATE_DIR/secrets/oauth.env)"
  [[ -n "$oidc_client_id" ]] || die "ingress requires OAUTH_CLIENT_ID (in env, config.env, or $STATE_DIR/secrets/oauth.env)"
  [[ -n "$oidc_client_secret" ]] || die "ingress requires OAUTH_CLIENT_SECRET (in env, config.env, or $STATE_DIR/secrets/oauth.env)"
  [[ -n "$admin_emails" ]] || die "ingress requires at least one bootstrap admin in ADMIN_EMAILS (in env, config.env, or $STATE_DIR/secrets/oauth.env)"
  if [[ -n "$oidc_issuer_url" ]]; then
    oidc_issuer_url="$(validate_ingress_value issuer-url "$oidc_issuer_url")"
  fi
  ingress_domain="$(validate_ingress_value domain "$ingress_domain")"
  admin_emails="$(validate_ingress_value emails "$admin_emails")"
  [[ -n "$admin_emails" ]] || die "ingress requires at least one valid email in ADMIN_EMAILS"
  if [[ -n "$allowed_emails" ]]; then
    allowed_emails="$(validate_ingress_value emails "$allowed_emails")"
  fi
  if [[ -n "$allowed_domains" ]]; then
    allowed_domains="$(validate_ingress_value domains "$allowed_domains")"
  fi
}

apply_ingress_secrets_and_config() {
  local domain="$1" client_id="$2" client_secret="$3" issuer_url="${4:-${OIDC_ISSUER_URL:-}}"
  issuer_url="${issuer_url:-https://accounts.google.com}"
  if [[ -n "$domain" ]] && declare -F export_control_plane_url >/dev/null; then
    export_control_plane_url "$domain"
  fi
  ensure_oauth_cookie_secret "$STATE_DIR/secrets/oauth_cookie_secret"

  printf '%s\0%s\0' "$client_id" "$client_secret" |
    python3 "$py_k8s" oauth2-proxy-secret "$STATE_DIR/secrets/oauth_cookie_secret" |
    kubectl --context "$CP_CONTEXT" apply -f -

  python3 "$py_k8s" oauth2-proxy-cm \
    "$ROOT/k8s/control-plane/ingress/oauth2-proxy-config.yaml.tmpl" \
    "$domain" "$issuer_url" |
    kubectl --context "$CP_CONTEXT" apply -f -
}

build_caddy_wildcard_tls() {
  local provider="$CADDY_DNS_PROVIDER" email="$CADDY_ACME_EMAIL" gcp_proj="${CADDY_ACME_GCP_PROJECT:-$PROJECT_ID}"
  if [[ -z "$provider" ]]; then
    printf '%s' 'tls internal'
    return 0
  fi
  [[ "$provider" =~ ^[a-z0-9_-]+$ ]] ||
    die "CADDY_DNS_PROVIDER must be 'on_demand' or a lowercase Caddy DNS module name, got: ${provider}"
  local tls_head="tls {"
  if [[ -n "$email" ]]; then
    email="$(validate_ingress_value emails "$email")"
    [[ "$email" != *,* ]] || die "CADDY_ACME_EMAIL must be a single email address"
    tls_head="tls ${email} {"
  fi
  if [[ "$provider" == "on_demand" || "$provider" == "on-demand" ]]; then
    printf '%s\n    %s\n    %s' "$tls_head" '    on_demand' '}'
    return 0
  fi
  if [[ "$provider" == "cloudflare" ]]; then
    printf '%s\n    %s\n    %s' "$tls_head" '    dns cloudflare {env.CLOUDFLARE_API_TOKEN}' '}'
    return 0
  fi
  if [[ "$provider" == "googleclouddns" ]]; then
    [[ -n "$gcp_proj" ]] || die "CADDY_DNS_PROVIDER=googleclouddns requires CADDY_ACME_GCP_PROJECT or PROJECT_ID"
    [[ "$gcp_proj" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] ||
      die "CADDY_ACME_GCP_PROJECT must be a valid GCP project id, got: ${gcp_proj}"
    printf '%s\n    %s\n    %s\n    %s\n    %s' \
      "$tls_head" \
      '    dns googleclouddns {' \
      "        gcp_project ${gcp_proj}" \
      '    }' \
      '}'
    return 0
  fi
  printf '%s\n    %s\n    %s' "$tls_head" "    dns ${provider}" '}'
}

resolve_effective_app_domain() {
  local portal_domain="${1:-}"
  if [[ -n "$APP_DOMAIN" ]]; then
    validate_ingress_value domain "$APP_DOMAIN"
  elif [[ -n "$portal_domain" ]]; then
    printf 'app.%s\n' "$portal_domain"
  fi
}

resolve_effective_broker_domain() {
  local portal_domain="${1:-}"
  if [[ -n "$BROKER_DOMAIN" ]]; then
    validate_ingress_value domain "$BROKER_DOMAIN"
  elif [[ -n "$portal_domain" ]]; then
    printf 'brokers.%s\n' "$portal_domain"
  fi
}

ensure_caddy_cloudflare_secret() {
  local cf_val="" cf_field="api_token"
  cf_val="$(config_value CLOUDFLARE_API_TOKEN)"
  [[ -n "$cf_val" ]] || die "CADDY_DNS_PROVIDER=cloudflare requires CLOUDFLARE_API_TOKEN in config.env"
  (
    set -uo pipefail
    umask 077
    local tmp_dir=""
    tmp_dir="$(mktemp -d)" || exit 1
    chmod 700 "$tmp_dir" || { rm -rf "$tmp_dir" 2>/dev/null || true; exit 1; }
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true' EXIT
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true; exit 130' INT
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true; exit 143' TERM
    printf '%s' "$cf_val" >"$tmp_dir/${cf_field}"
    apply_secret_from_files "$CP_CONTEXT" lots-cp caddy-cloudflare-dns "${cf_field}=$tmp_dir/${cf_field}"
  ) || die "failed to apply Secret/caddy-cloudflare-dns on ${CP_CONTEXT}"
}

ensure_broker_ca_resources() {
  local ctx="${1:-$CP_CONTEXT}"
  mkdir -p "$STATE_DIR/tls"
  chmod 700 "$STATE_DIR/tls"
  local crt="$STATE_DIR/tls/broker-ca.crt"
  local key="$STATE_DIR/tls/broker-ca.key"
  if [[ ! -s "$crt" || ! -s "$key" ]] ||
    ! grep -q "CA:TRUE" < <(openssl x509 -in "$crt" -noout -text 2>/dev/null); then
    (
      umask 077
      local err_file=""
      err_file="$(mktemp)"
      trap 'rm -f "$err_file"' EXIT
      if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -sha256 -nodes \
        -days 3650 -subj "/CN=lots-broker-ca" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -keyout "$key" -out "$crt" 2>"$err_file"; then
        cat "$err_file" >&2
        exit 1
      fi
    ) || die "generating control-plane Broker CA failed"
  fi
  chmod 600 "$key"
  kubectl --context "$ctx" -n lots-cp create configmap broker-ca \
    --from-file="ca.crt=$crt" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  kubectl --context "$ctx" -n lots-cp create secret generic broker-ca-key \
    --from-file="ca.crt=$crt" --from-file="ca.key=$key" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
}

ensure_seaweedfs_broker_tls() {
  local ctx="${1:-$CP_CONTEXT}" broker_domain="${2:-}" ingress_external_ip="${3:-}"
  local ca_crt="$STATE_DIR/tls/broker-ca.crt"
  local ca_key="$STATE_DIR/tls/broker-ca.key"
  if [[ ! -s "$ca_crt" || ! -s "$ca_key" ]]; then
    ensure_broker_ca_resources "$ctx"
  fi
  local san="DNS:seaweedfs-broker-s3.lots-cp.svc.cluster.local,DNS:seaweedfs-broker-s3.lots-cp.svc"
  if [[ -n "$broker_domain" ]]; then
    [[ "$broker_domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ && "$broker_domain" != *..* ]] ||
      die "invalid broker_domain for seaweedfs-broker-tls SAN: ${broker_domain}"
    san="${san},DNS:${broker_domain}"
  fi
  if [[ -n "$ingress_external_ip" ]]; then
    ingress_external_ip="$(validate_ip_address "seaweedfs-broker-tls IP" "$ingress_external_ip")"
    san="${san},IP:${ingress_external_ip}"
  fi
  (
    set -uo pipefail
    umask 077
    local tmp_dir="" err_file="" existing_crt_b64="" existing_key_b64=""
    tmp_dir="$(mktemp -d)" || exit 1
    chmod 700 "$tmp_dir" || { rm -rf "$tmp_dir" 2>/dev/null || true; exit 1; }
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true' EXIT
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true; exit 130' INT
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true; exit 143' TERM
    existing_crt_b64="$(kubectl --context "$ctx" -n lots-cp get secret seaweedfs-broker-tls \
      -o jsonpath='{.data.tls\.crt}' 2>/dev/null || true)"
    existing_key_b64="$(kubectl --context "$ctx" -n lots-cp get secret seaweedfs-broker-tls \
      -o jsonpath='{.data.tls\.key}' 2>/dev/null || true)"
    if [[ -n "$existing_crt_b64" && -n "$existing_key_b64" ]]; then
      if printf '%s' "$existing_crt_b64" | tr -d '[:space:]' | openssl base64 -d -A >"${tmp_dir}/existing.crt" 2>/dev/null &&
        openssl verify -CAfile "$ca_crt" "${tmp_dir}/existing.crt" >/dev/null 2>&1 &&
        openssl x509 -in "${tmp_dir}/existing.crt" -noout -checkend 2592000 >/dev/null 2>&1; then
        local got_sans="" want_sans=""
        got_sans="$(openssl x509 -in "${tmp_dir}/existing.crt" -noout -ext subjectAltName 2>/dev/null |
          awk 'NR>1 {print}' | tr ',' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^IP Address:/IP:/' |
          awk 'NF' | LC_ALL=C sort -u)"
        want_sans="$(printf '%s\n' "$san" | tr ',' '\n' | LC_ALL=C sort -u)"
        if [[ -n "$got_sans" && "$got_sans" == "$want_sans" ]]; then
          log "preserving existing Secret/seaweedfs-broker-tls on ${ctx} (SANs match and >30d remaining)"
          exit 0
        fi
      fi
    fi
    err_file="${tmp_dir}/openssl.err"
    if ! openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -subj "/CN=seaweedfs-broker-s3.lots-cp.svc.cluster.local" \
      -keyout "${tmp_dir}/tls.key" -out "${tmp_dir}/tls.csr" 2>"$err_file"; then
      cat "$err_file" >&2
      exit 1
    fi
    printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=%s\n' \
      "$san" >"${tmp_dir}/ext.cnf"
    if ! openssl x509 -req -in "${tmp_dir}/tls.csr" \
      -CA "$ca_crt" -CAkey "$ca_key" -CAcreateserial -CAserial "${tmp_dir}/ca.srl" \
      -out "${tmp_dir}/tls.crt" -days 365 -sha256 \
      -extfile "${tmp_dir}/ext.cnf" 2>"$err_file"; then
      cat "$err_file" >&2
      exit 1
    fi
    kubectl --context "$ctx" -n lots-cp create secret tls seaweedfs-broker-tls \
      --cert="${tmp_dir}/tls.crt" --key="${tmp_dir}/tls.key" \
      --dry-run=client -o yaml |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  ) || die "signing Secret/seaweedfs-broker-tls on ${ctx} failed"
}

ensure_cp_pki_ca() {
  local ctx="${1:-$CP_CONTEXT}"
  if declare -F apply_k8s_annotated >/dev/null; then
    apply_k8s_annotated "$ctx" <"$ROOT/k8s/control-plane/namespace.yaml"
  else
    kubectl --context "$ctx" apply -f "$ROOT/k8s/control-plane/namespace.yaml"
  fi
  if kubectl --context "$ctx" -n lots-cp get secret lots-cp-pki-ca >/dev/null 2>&1; then
    log "preserving existing Secret/lots-cp-pki-ca in namespace lots-cp (${ctx})"
    return 0
  fi
  log "generating Control Plane PKI root CA (Secret/lots-cp-pki-ca) in namespace lots-cp (${ctx})"
  (
    umask 077
    local tmp_dir="" err_file=""
    tmp_dir="$(mktemp -d)" || exit 1
    chmod 700 "$tmp_dir" || { rm -rf "$tmp_dir" 2>/dev/null || true; exit 1; }
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true' EXIT
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true; exit 130' INT
    trap 'rm -rf "$tmp_dir" 2>/dev/null || true; exit 143' TERM
    err_file="${tmp_dir}/openssl.err"
    if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -sha256 -nodes \
      -days 3650 -subj "/CN=lots-cp-pki-ca" \
      -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -addext "nameConstraints=critical,permitted;DNS:.lots-cp.svc,permitted;DNS:.lots-cp.svc.cluster.local,permitted;URI:cp.lots.local" \
      -keyout "${tmp_dir}/ca.key" -out "${tmp_dir}/ca.crt" 2>"$err_file"; then
      cat "$err_file" >&2
      exit 1
    fi
    kubectl --context "$ctx" -n lots-cp create secret generic lots-cp-pki-ca \
      --from-file="ca.crt=${tmp_dir}/ca.crt" \
      --from-file="ca.key=${tmp_dir}/ca.key" \
      --dry-run=client -o yaml |
      if declare -F annotate_k8s_stdin >/dev/null; then annotate_k8s_stdin; else cat; fi |
      kubectl --context "$ctx" create -f - >/dev/null
  ) || die "generating Control Plane PKI root CA (Secret/lots-cp-pki-ca) failed"
}

install_cp_podcert_signer() {
  local ctx="${1:-$CP_CONTEXT}"
  ensure_cp_pki_ca "$ctx"
  if declare -F sync_registry_pull_secrets >/dev/null; then
    sync_registry_pull_secrets "$ctx"
  fi
  export PORTAL_IMAGE
  log "applying lots-podcert-signer (${ctx})"
  render "k8s/control-plane/podcert-signer" PORTAL_IMAGE |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  log "waiting for lots-podcert-signer (${ctx})"
  kubectl --context "$ctx" -n lots-cp rollout status deployment/lots-podcert-signer --timeout=120s
  local ctb_name="cp.podcert.lots.dev:identity:live"
  local ctb_pem="" pem_dash="-----"
  local pem_begin="${pem_dash}BEGIN CERTIFICATE${pem_dash}"
  local pem_end="${pem_dash}END CERTIFICATE${pem_dash}"
  local deadline=$((SECONDS + 30))
  while :; do
    ctb_pem="$(kubectl --context "$ctx" get clustertrustbundle "$ctb_name" -o jsonpath='{.spec.trustBundle}' 2>/dev/null || true)"
    if [[ "$ctb_pem" == *"$pem_begin"* && "$ctb_pem" == *"$pem_end"* ]]; then
      return 0
    fi
    if (( SECONDS >= deadline )); then
      break
    fi
    sleep 1
  done
  die "timed out waiting for ClusterTrustBundle/${ctb_name} trustBundle PEM on ${ctx}"
}

deploy_control_plane_ingress() {
  local domain="$1" ingress_external_ip="${2:-}"
  if [[ "$CADDY_DNS_PROVIDER" == "cloudflare" || "$CADDY_DNS_PROVIDER" == "googleclouddns" ]]; then
    local stock_caddy_re='^((((index|registry-1)\.)?docker\.io/|((registry\.)?hub\.)docker\.com/|mirror\.gcr\.io/|public\.ecr\.aws/docker/)?(library/)?caddy|ghcr\.io/caddyserver/caddy)([:@].*)?$'
    local caddy_img_lc="${CADDY_IMAGE,,}"
    if [[ -z "${CADDY_IMAGE:-}" || "$caddy_img_lc" =~ $stock_caddy_re ]]; then
      die "CADDY_DNS_PROVIDER=${CADDY_DNS_PROVIDER} requires a custom CADDY_IMAGE built with dns.providers.${CADDY_DNS_PROVIDER} (stock image '${CADDY_IMAGE:-<unset>}' omits it); set CADDY_IMAGE in config.env or use CADDY_DNS_PROVIDER=on_demand"
    fi
  fi
  if [[ -n "$ingress_external_ip" ]]; then
    ingress_external_ip="$(validate_ip_address "--ingress-external-ip" "$ingress_external_ip")"
    local ingress_nodes=""
    if ! ingress_nodes="$(kubectl --context "$CP_CONTEXT" get nodes -l lots.dev/ingress=true -o name)"; then
      die "failed to list nodes labeled lots.dev/ingress=true on ${CP_CONTEXT}"
    fi
    if [[ -z "${ingress_nodes//[[:space:]]/}" ]]; then
      die "--ingress-external-ip requires a node labeled lots.dev/ingress=true on ${CP_CONTEXT}; run: kubectl label node <node> lots.dev/ingress=true"
    fi
  fi
  ensure_broker_ca_resources "$CP_CONTEXT"
  kubectl --context "$CP_CONTEXT" -n lots-cp delete secret caddy-broker-tls --ignore-not-found >/dev/null
  if kubectl --context "$CP_CONTEXT" -n lots-cp get svc portal >/dev/null 2>&1; then
    log "restricting svc/portal to ClusterIP so portal is reachable only via Caddy + oauth2-proxy"
    kubectl --context "$CP_CONTEXT" -n lots-cp patch svc portal \
      --type merge --patch-file "$cp_patches/portal-clusterip.yaml"
  fi

  local resolved_app_domain="" resolved_broker_domain=""
  resolved_app_domain="$(resolve_effective_app_domain "$domain")"
  [[ -n "$resolved_app_domain" ]] || die "could not resolve APP_DOMAIN for ${domain}"
  resolved_broker_domain="$(resolve_effective_broker_domain "$domain")"
  [[ -n "$resolved_broker_domain" ]] || die "could not resolve BROKER_DOMAIN for ${domain}"
  local ingress_overlay="k8s/control-plane/ingress"
  if [[ "$CADDY_DNS_PROVIDER" == "cloudflare" ]]; then
    ensure_caddy_cloudflare_secret
    if [[ -n "$ingress_external_ip" ]]; then
      ingress_overlay="k8s/control-plane/patches/caddy-cloudflare-pinned"
    else
      ingress_overlay="k8s/control-plane/patches/caddy-cloudflare"
    fi
  elif [[ -n "$ingress_external_ip" ]]; then
    ingress_overlay="k8s/control-plane/patches/caddy-ingress-pinned"
  fi

  log "applying ${ingress_overlay} (Caddy auto-HTTPS for ${domain}, broker mTLS ${resolved_broker_domain})"
  PORTAL_DOMAIN="$domain"
  if declare -F export_control_plane_url >/dev/null; then
    export_control_plane_url "$domain"
  fi
  local APP_DOMAIN="$resolved_app_domain"
  local BROKER_DOMAIN="$resolved_broker_domain"
  local CADDY_WILDCARD_TLS=""
  CADDY_WILDCARD_TLS="$(build_caddy_wildcard_tls)"
  export CADDY_IMAGE OAUTH2_PROXY_IMAGE PORTAL_DOMAIN APP_DOMAIN BROKER_DOMAIN CADDY_WILDCARD_TLS
  render "$ingress_overlay" CADDY_IMAGE OAUTH2_PROXY_IMAGE PORTAL_DOMAIN APP_DOMAIN BROKER_DOMAIN CADDY_WILDCARD_TLS |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi

  if [[ -n "$ingress_external_ip" ]]; then
    log "binding svc/caddy to externalIP ${ingress_external_ip} (ports 80/443) on ${CP_CONTEXT} (caddy-0 pinned to lots.dev/ingress=true via overlay)"
    patch_from_template "$CP_CONTEXT" lots-cp svc/caddy merge \
      "$cp_patches/caddy-vm-externalip.yaml.tmpl" \
      "NODE_IP=${ingress_external_ip}"
  fi

  kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart deployment/oauth2-proxy statefulset/caddy >/dev/null
  log "waiting for oauth2-proxy and Caddy ingress"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/oauth2-proxy --timeout=180s
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status statefulset/caddy --timeout=180s
}

ensure_gcp_adc_secret() {
  local ns="${1:-lots-cp}"
  if [[ -L "$GCP_CREDENTIALS_FILE" || ! -f "$GCP_CREDENTIALS_FILE" || ! -r "$GCP_CREDENTIALS_FILE" || ! -s "$GCP_CREDENTIALS_FILE" ]]; then
    local safe_path=""
    safe_path="$(printf '%s' "$GCP_CREDENTIALS_FILE" | LC_ALL=C tr -cd '\040-\176' | cut -c1-128)"
    die "GCP_CREDENTIALS_FILE must be a non-empty readable regular file (not a symlink): ${safe_path}"
  fi
  kubectl --context "$CP_CONTEXT" -n "$ns" create secret generic model-gateway-gcp-adc \
    --from-file="adc.json=${GCP_CREDENTIALS_FILE}" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
}

patch_model_gateway_otlp() {
  local otlp_endpoint="$1"
  [[ "$otlp_endpoint" =~ ^https?://[A-Za-z0-9._:@/-]+$ ]] ||
    die "OTLP_UPSTREAM_ENDPOINT must be a clean http(s) URL: ${otlp_endpoint}"
  log "enabling dual-sink telemetry on model-gateway (in-memory + OTLP -> ${otlp_endpoint})"
  patch_from_template "$CP_CONTEXT" lots-cp deployment/model-gateway strategic \
    "$cp_patches/model-gateway-otlp.yaml.tmpl" \
    "MODEL_GATEWAY_OTLP_ENDPOINT=${otlp_endpoint}"
}

patch_broker_gateway_otlp() {
  local ctx="$1" otlp_endpoint="$2"
  [[ "$otlp_endpoint" =~ ^https?://[A-Za-z0-9._:/-]+$ ]] ||
    die "BROKER_GATEWAY_OTLP_ENDPOINT must be a clean http(s) URL: ${otlp_endpoint}"
  log "enabling OTLP trace export on broker-gateway (${ctx} -> ${otlp_endpoint})"
  patch_from_template "$ctx" lots-broker-gateway deployment/broker-gateway strategic \
    "$cp_patches/broker-gateway-otlp.yaml.tmpl" \
    "BROKER_GATEWAY_OTLP_ENDPOINT=${otlp_endpoint}"
}

maybe_patch_broker_gateway_otlp() {
  local colocated="$1"
  if (( colocated )) &&
    kubectl --context "$CP_CONTEXT" -n otel-system get svc otel-collector >/dev/null 2>&1; then
    patch_broker_gateway_otlp "$BROKER_CONTEXT" "http://otel-collector.otel-system.svc.cluster.local:4318"
  elif (( ! colocated )) &&
    kubectl --context "$BROKER_CONTEXT" -n otel-system get svc opentelemetry-collector >/dev/null 2>&1; then
    patch_broker_gateway_otlp "$BROKER_CONTEXT" "http://opentelemetry-collector.otel-system.svc.cluster.local:4318"
  fi
}

update_portal_gateway_urls() {
  local gw_url="http://model-gateway.lots-cp.svc.cluster.local"
  patch_from_template "$CP_CONTEXT" lots-cp configmap/portal-settings merge \
    "$cp_patches/portal-settings-gateway.yaml.tmpl" \
    "MODEL_GATEWAY_URL=${gw_url}" \
    "SESSION_OTEL_ENDPOINT=${gw_url}/otlp"
}

ensure_seaweedfs_tuning_configmap() {
  local ctx="${1:-$CP_CONTEXT}"
  [[ -n "$ctx" ]] || die "set CP_CONTEXT"
  if kubectl --context "$ctx" -n lots-cp get configmap seaweedfs-tuning >/dev/null 2>&1; then
    log "preserving existing ConfigMap/seaweedfs-tuning in namespace lots-cp (${ctx})"
    return 0
  fi
  log "creating default ConfigMap/seaweedfs-tuning in namespace lots-cp (${ctx})"
  kubectl --context "$ctx" -n lots-cp create configmap seaweedfs-tuning \
    --from-literal=s3.cacheCapacityMB=1024 \
    --from-literal=s3.readerCacheSizeMB=512 \
    --from-literal=s3.idleTimeout=120 \
    --from-literal=filer.saveToFilerLimit=131072 \
    --from-literal=volume.index=memory \
    --from-literal=volume.hasSlowRead=true \
    --from-literal=volume.readBufferSizeMB=4 \
    --from-literal=volume.dat.readMode=buffered \
    --dry-run=client -o yaml |
    if declare -F annotate_k8s_stdin >/dev/null; then annotate_k8s_stdin; else cat; fi |
    kubectl --context "$ctx" create -f - >/dev/null
}

cmd_install_seaweedfs() {
  need_cmd kubectl
  need_cmd openssl
  need_cmd python3
  local broker_domain="${1:-}" ingress_external_ip="${2:-}"
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (kubectl context for the control-plane cluster)"
  if [[ -z "$broker_domain" ]] && declare -F resolve_effective_broker_domain >/dev/null; then
    broker_domain="$(resolve_effective_broker_domain "${PORTAL_DOMAIN:-}")"
  fi
  if [[ -n "$ingress_external_ip" ]]; then
    ingress_external_ip="$(validate_ip_address "--ingress-external-ip" "$ingress_external_ip")"
    local ingress_nodes=""
    if ! ingress_nodes="$(kubectl --context "$CP_CONTEXT" get nodes -l lots.dev/ingress=true -o name)"; then
      die "failed to list nodes labeled lots.dev/ingress=true on ${CP_CONTEXT}"
    fi
    if [[ -z "${ingress_nodes//[[:space:]]/}" ]]; then
      die "--ingress-external-ip requires a node labeled lots.dev/ingress=true on ${CP_CONTEXT}; run: kubectl label node <node> lots.dev/ingress=true"
    fi
  fi
  ensure_state_dir

  ensure_secret_file "$STATE_DIR/secrets/s3_portal_access_key" 12
  ensure_secret_file "$STATE_DIR/secrets/s3_portal_secret_key" 24
  ensure_secret_file "$STATE_DIR/secrets/s3_assets_access_key" 12
  ensure_secret_file "$STATE_DIR/secrets/s3_assets_secret_key" 24
  ensure_base64_secret_file "$STATE_DIR/secrets/s3_broker_sts_signing_key" 32

  log "installing SeaweedFS S3 in control plane (${CP_CONTEXT})"
  if declare -F apply_k8s_annotated >/dev/null; then
    apply_k8s_annotated "$CP_CONTEXT" <"$ROOT/k8s/control-plane/namespace.yaml"
  else
    kubectl --context "$CP_CONTEXT" apply -f "$ROOT/k8s/control-plane/namespace.yaml"
  fi
  ensure_broker_ca_resources "$CP_CONTEXT"
  ensure_seaweedfs_broker_tls "$CP_CONTEXT" "$broker_domain" "$ingress_external_ip"
  ensure_seaweedfs_tuning_configmap "$CP_CONTEXT"
  apply_secret_from_files "$CP_CONTEXT" lots-cp seaweedfs-portal-creds \
    "access_key=$STATE_DIR/secrets/s3_portal_access_key" \
    "secret_key=$STATE_DIR/secrets/s3_portal_secret_key"
  sync_seaweedfs_config
  python3 "$py_seaweedfs" broker-iam-secret "$STATE_DIR/secrets" |
    kubectl --context "$CP_CONTEXT" apply -f -

  local seaweedfs_overlay="k8s/control-plane/seaweedfs"
  if [[ -n "$ingress_external_ip" ]]; then
    seaweedfs_overlay="k8s/control-plane/patches/seaweedfs-ingress-pinned"
  fi
  export SEAWEEDFS_IMAGE SEAWEEDFS_STORAGE_SIZE
  SEAWEEDFS_STORAGE_SIZE="$(config_value SEAWEEDFS_STORAGE_SIZE)"
  SEAWEEDFS_STORAGE_SIZE="${SEAWEEDFS_STORAGE_SIZE:-100Gi}"
  render "$seaweedfs_overlay" SEAWEEDFS_IMAGE SEAWEEDFS_STORAGE_SIZE |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  if [[ -n "$ingress_external_ip" ]]; then
    log "binding svc/seaweedfs-broker-s3 to externalIP ${ingress_external_ip} (port 9443) on ${CP_CONTEXT} (seaweedfs-0 pinned to lots.dev/ingress=true via overlay)"
    patch_from_template "$CP_CONTEXT" lots-cp svc/seaweedfs-broker-s3 merge \
      "$cp_patches/caddy-vm-externalip.yaml.tmpl" \
      "NODE_IP=${ingress_external_ip}"
  fi
  wait_seaweedfs_ready
  create_seaweedfs_bucket "user-vault"
  create_seaweedfs_bucket "user-git"
  create_seaweedfs_bucket "lots-images"
  create_seaweedfs_bucket "microvm-assets"
}

cmd_uninstall_seaweedfs() {
  need_cmd kubectl
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT"
  log "removing SeaweedFS S3 from ${CP_CONTEXT}"
  kubectl --context "$CP_CONTEXT" -n lots-cp delete \
    statefulset/seaweedfs svc/seaweedfs-s3 svc/seaweedfs-broker-s3 \
    serviceaccount/seaweedfs configmap/seaweedfs-tuning \
    secret/seaweedfs-s3-config secret/seaweedfs-portal-creds \
    secret/seaweedfs-broker-tls secret/seaweedfs-broker-iam \
    --ignore-not-found
  kubectl --context "$CP_CONTEXT" -n lots-cp delete pvc -l app.kubernetes.io/name=seaweedfs --ignore-not-found
}

ensure_model_gateway_pg_role() {
  local mg_pw deadline
  mg_pw="$(tr -d '\r\n' <"$STATE_DIR/secrets/model_gateway_pg_app_pw")"
  [[ -n "$mg_pw" ]] || die "missing model_gateway_pg_app_pw in ${STATE_DIR}/secrets"
  [[ "$mg_pw" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid characters in model_gateway_pg_app_pw"
  log "ensuring model_gateway_app role in portal-postgres (${CP_CONTEXT})"
  # Wait for kubelet to project mg_app_password from secret/portal-postgres-auth
  # so PostgreSQL reads it via pg_read_file instead of inline SQL literals.
  deadline=$((SECONDS + 90))
  until kubectl --context "$CP_CONTEXT" -n lots-cp exec statefulset/portal-postgres -- \
    test -s /var/run/secrets/portal-postgres-auth/mg_app_password >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      die "timed out waiting for /var/run/secrets/portal-postgres-auth/mg_app_password in statefulset/portal-postgres"
    fi
    sleep 2
  done
  kubectl --context "$CP_CONTEXT" -n lots-cp exec -i statefulset/portal-postgres -- \
    psql -v ON_ERROR_STOP=1 --username postgres --dbname portal <<'SQL'
DO $$
DECLARE
  mg_app_pw text := trim(both E'\r\n' FROM pg_read_file('/var/run/secrets/portal-postgres-auth/mg_app_password'));
  tbl       text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'model_gateway_app') THEN
    EXECUTE format('CREATE ROLE model_gateway_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS PASSWORD %L', mg_app_pw);
  ELSE
    EXECUTE format('ALTER ROLE model_gateway_app WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS PASSWORD %L', mg_app_pw);
  END IF;

  REVOKE CREATE ON SCHEMA public FROM model_gateway_app;
  GRANT CONNECT ON DATABASE portal TO model_gateway_app;
  GRANT USAGE ON SCHEMA public TO model_gateway_app;

  FOREACH tbl IN ARRAY ARRAY[
    'mg_credentials',
    'mg_config',
    'mg_sessions',
    'mg_session_usage',
    'mg_unregistered',
    'mg_inflight'
  ] LOOP
    IF to_regclass(format('public.%I', tbl)) IS NOT NULL THEN
      EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.%I TO model_gateway_app', tbl);
    END IF;
  END LOOP;
END
$$;
SQL
}

ensure_portal_db_admin_role() {
  local LC_ALL=C
  local db_admin_pw want_sha got_sha deadline
  local pw_file="$STATE_DIR/secrets/portal_pg_db_admin_pw"
  db_admin_pw="$(tr -d '\r\n' <"$pw_file")"
  [[ -n "$db_admin_pw" ]] || die "missing portal_pg_db_admin_pw in ${STATE_DIR}/secrets"
  [[ "$db_admin_pw" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid characters in portal_pg_db_admin_pw"
  # Hash CR/LF-stripped bytes to match k8s_helpers.py secret-from-files without
  # placing the credential on argv.
  want_sha="$(tr -d '\r\n' <"$pw_file" | sha256_hex -)"
  log "ensuring portal_db_admin role in portal-postgres (${CP_CONTEXT})"
  # Wait for kubelet to project the matching db_admin_password from
  # secret/portal-postgres-auth so rotation never reconciles a stale secret and
  # PostgreSQL reads it via pg_read_file instead of inline SQL literals.
  deadline=$((SECONDS + 90))
  while true; do
    got_sha="$(kubectl --context "$CP_CONTEXT" -n lots-cp exec statefulset/portal-postgres -- \
      sha256sum /var/run/secrets/portal-postgres-auth/db_admin_password 2>/dev/null || true)"
    if [[ "${got_sha%% *}" == "$want_sha" ]]; then
      break
    fi
    if (( SECONDS >= deadline )); then
      die "timed out waiting for matching /var/run/secrets/portal-postgres-auth/db_admin_password in statefulset/portal-postgres"
    fi
    sleep 2
  done
  kubectl --context "$CP_CONTEXT" -n lots-cp exec -i statefulset/portal-postgres -- \
    psql -v ON_ERROR_STOP=1 --username postgres --dbname postgres <<'SQL'
DO $$
DECLARE
  db_admin_pw text := trim(both E'\r\n' FROM pg_read_file('/var/run/secrets/portal-postgres-auth/db_admin_password'));
  portal_role text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'portal_db_admin') THEN
    EXECUTE format('CREATE ROLE portal_db_admin LOGIN NOSUPERUSER CREATEDB CREATEROLE NOBYPASSRLS NOREPLICATION NOINHERIT CONNECTION LIMIT 8 PASSWORD %L', db_admin_pw);
  ELSE
    EXECUTE format('ALTER ROLE portal_db_admin WITH LOGIN NOSUPERUSER CREATEDB CREATEROLE NOBYPASSRLS NOREPLICATION NOINHERIT CONNECTION LIMIT 8 PASSWORD %L', db_admin_pw);
  END IF;

  REVOKE CONNECT, TEMPORARY ON DATABASE postgres FROM PUBLIC;
  GRANT CONNECT ON DATABASE postgres TO portal_db_admin;
  REVOKE CONNECT, TEMPORARY ON DATABASE template1 FROM PUBLIC;

  IF EXISTS (SELECT 1 FROM pg_database WHERE datname = 'portal') THEN
    REVOKE CONNECT, TEMPORARY ON DATABASE portal FROM PUBLIC;
    FOREACH portal_role IN ARRAY ARRAY['portal_migrate', 'portal_app', 'portal_backup', 'model_gateway_app'] LOOP
      IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = portal_role) THEN
        EXECUTE format('GRANT CONNECT ON DATABASE portal TO %I', portal_role);
      END IF;
    END LOOP;
  END IF;
END
$$;
SQL
}

k8s_storage_to_bytes() {
  local q="$1" num="" unit=""
  [[ "$q" =~ ^([0-9]+)(Ki|Mi|Gi|Ti|K|M|G|T)?$ ]] || return 1
  num="${BASH_REMATCH[1]}"
  unit="${BASH_REMATCH[2]}"
  case "$unit" in
    "") printf '%s\n' "$((10#$num))" ;;
    Ki) printf '%s\n' "$((10#$num * 1024))" ;;
    Mi) printf '%s\n' "$((10#$num * 1024 * 1024))" ;;
    Gi) printf '%s\n' "$((10#$num * 1024 * 1024 * 1024))" ;;
    Ti) printf '%s\n' "$((10#$num * 1024 * 1024 * 1024 * 1024))" ;;
    K)  printf '%s\n' "$((10#$num * 1000))" ;;
    M)  printf '%s\n' "$((10#$num * 1000 * 1000))" ;;
    G)  printf '%s\n' "$((10#$num * 1000 * 1000 * 1000))" ;;
    T)  printf '%s\n' "$((10#$num * 1000 * 1000 * 1000 * 1000))" ;;
  esac
}

ensure_portal_postgres_pvc_size() {
  local desired="${1:-20Gi}" rendered_manifest="${2:-}"
  (
    local cur="" err_file="" err_msg=""
    err_file="$(mktemp)"
    trap 'rm -f "$err_file"' EXIT
    trap 'rm -f "$err_file"; exit 130' INT
    trap 'rm -f "$err_file"; exit 143' TERM
    if ! cur="$(kubectl --context "$CP_CONTEXT" -n lots-cp get statefulset portal-postgres \
      -o jsonpath='{.spec.volumeClaimTemplates[0].spec.resources.requests.storage}' 2>"$err_file")"; then
      err_msg="$(<"$err_file")"
      if [[ "$err_msg" == *'statefulsets.apps "portal-postgres" not found'* ||
        "$err_msg" == *"(NotFound)"*"statefulset"*"portal-postgres"* ]]; then
        exit 0
      fi
      die "checking statefulset/portal-postgres on ${CP_CONTEXT} failed: ${err_msg:-kubectl exited non-zero}"
    fi
    [[ "$cur" != "$desired" ]] || exit 0
    local cur_bytes="" want_bytes=""
    cur_bytes="$(k8s_storage_to_bytes "$cur")" ||
      die "cannot parse statefulset/portal-postgres storage request '${cur}' on ${CP_CONTEXT}; leaving PVC and StatefulSet untouched"
    want_bytes="$(k8s_storage_to_bytes "$desired")" ||
      die "cannot parse desired portal-postgres storage request '${desired}'"
    if (( cur_bytes >= want_bytes )); then
      die "refusing to shrink or rewrite statefulset/portal-postgres PVC request from ${cur} to ${desired} on ${CP_CONTEXT}; leaving PVC and StatefulSet untouched"
    fi
    local pvc="data-portal-postgres-0" sc="" allow_exp="" pvc_cur="" pvc_bytes=""
    : >"$err_file"
    if ! sc="$(kubectl --context "$CP_CONTEXT" -n lots-cp get pvc "$pvc" -o jsonpath='{.spec.storageClassName}' 2>"$err_file")"; then
      err_msg="$(<"$err_file")"
      if [[ "$err_msg" == *"NotFound"* || "$err_msg" == *"not found"* ]]; then
        die "pvc/${pvc} not found on ${CP_CONTEXT} while expanding statefulset/portal-postgres from ${cur} to ${desired}; leaving StatefulSet untouched: ${err_msg}"
      fi
      die "checking pvc/${pvc} storageClassName on ${CP_CONTEXT} failed: ${err_msg:-kubectl exited non-zero}"
    fi
    if [[ -n "$sc" ]]; then
      : >"$err_file"
      if ! allow_exp="$(kubectl --context "$CP_CONTEXT" get storageclass "$sc" -o jsonpath='{.allowVolumeExpansion}' 2>"$err_file")"; then
        err_msg="$(<"$err_file")"
        die "checking storageclass/${sc} on ${CP_CONTEXT} failed: ${err_msg:-kubectl exited non-zero}"
      fi
    fi
    if [[ -z "$sc" || "$allow_exp" != "true" ]]; then
      die "cannot expand pvc/${pvc} on ${CP_CONTEXT} from ${cur} to ${desired}: StorageClass '${sc:-<unknown>}' does not set allowVolumeExpansion=true (PVC and statefulset/portal-postgres left untouched; back up PostgreSQL and migrate to a ${desired} PVC or enable expansion on a supporting StorageClass, then re-run)"
    fi
    : >"$err_file"
    if ! pvc_cur="$(kubectl --context "$CP_CONTEXT" -n lots-cp get pvc "$pvc" -o jsonpath='{.spec.resources.requests.storage}' 2>"$err_file")"; then
      err_msg="$(<"$err_file")"
      if [[ "$err_msg" == *"NotFound"* || "$err_msg" == *"not found"* ]]; then
        die "pvc/${pvc} not found on ${CP_CONTEXT} while reading storage request; leaving StatefulSet untouched: ${err_msg}"
      fi
      die "checking pvc/${pvc} storage request on ${CP_CONTEXT} failed: ${err_msg:-kubectl exited non-zero}"
    fi
    [[ -n "$pvc_cur" ]] ||
      die "pvc/${pvc} on ${CP_CONTEXT} returned an empty storage request; leaving PVC and StatefulSet untouched"
    pvc_bytes="$(k8s_storage_to_bytes "$pvc_cur")" ||
      die "cannot parse pvc/${pvc} storage request '${pvc_cur}' on ${CP_CONTEXT}; leaving PVC and StatefulSet untouched"
    if (( pvc_bytes > want_bytes )); then
      die "refusing to shrink pvc/${pvc} from ${pvc_cur} to ${desired} on ${CP_CONTEXT}; leaving PVC and StatefulSet untouched"
    fi
    if [[ -n "$rendered_manifest" ]]; then
      [[ -s "$rendered_manifest" ]] ||
        die "rendered portal-postgres manifest '${rendered_manifest}' is missing or empty; leaving PVC and StatefulSet untouched"
      : >"$err_file"
      if ! kubectl --context "$CP_CONTEXT" apply --dry-run=client -f "$rendered_manifest" >/dev/null 2>"$err_file"; then
        err_msg="$(<"$err_file")"
        die "client dry-run failed for rendered portal-postgres manifest on ${CP_CONTEXT}; leaving PVC and StatefulSet untouched: ${err_msg:-kubectl exited non-zero}"
      fi
    fi
    if (( pvc_bytes < want_bytes )); then
      log "expanding pvc/${pvc} from ${pvc_cur} to ${desired} on ${CP_CONTEXT} (StorageClass=${sc})"
      kubectl --context "$CP_CONTEXT" -n lots-cp patch pvc "$pvc" --type merge \
        --patch "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"${desired}\"}}}}"
    fi
    log "orphan-deleting statefulset/portal-postgres on ${CP_CONTEXT} to update immutable volumeClaimTemplates (${cur} -> ${desired}); pod and PVC are preserved"
    kubectl --context "$CP_CONTEXT" -n lots-cp delete statefulset portal-postgres --cascade=orphan
  )
}

install_portal_postgres() {
  ensure_secret_file "$STATE_DIR/secrets/portal_pg_superuser_pw" 24
  ensure_secret_file "$STATE_DIR/secrets/portal_pg_migrate_pw" 24
  ensure_secret_file "$STATE_DIR/secrets/portal_pg_app_pw" 24
  ensure_secret_file "$STATE_DIR/secrets/portal_pg_backup_pw" 24
  ensure_secret_file "$STATE_DIR/secrets/portal_pg_db_admin_pw" 24
  ensure_secret_file "$STATE_DIR/secrets/model_gateway_pg_app_pw" 24
  ensure_secret_file "$STATE_DIR/secrets/s3_pg_backup_access_key" 12
  ensure_secret_file "$STATE_DIR/secrets/s3_pg_backup_secret_key" 24

  local LC_ALL=C
  local migrate_pw app_pw mg_app_pw db_admin_pw db_admin_key="db_admin_password"
  migrate_pw="$(tr -d '\r\n' <"$STATE_DIR/secrets/portal_pg_migrate_pw")"
  app_pw="$(tr -d '\r\n' <"$STATE_DIR/secrets/portal_pg_app_pw")"
  mg_app_pw="$(tr -d '\r\n' <"$STATE_DIR/secrets/model_gateway_pg_app_pw")"
  db_admin_pw="$(tr -d '\r\n' <"$STATE_DIR/secrets/portal_pg_db_admin_pw")"
  [[ -n "$migrate_pw" ]] || die "missing portal_pg_migrate_pw in ${STATE_DIR}/secrets"
  [[ "$migrate_pw" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid characters in portal_pg_migrate_pw"
  [[ -n "$app_pw" ]] || die "missing portal_pg_app_pw in ${STATE_DIR}/secrets"
  [[ "$app_pw" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid characters in portal_pg_app_pw"
  [[ -n "$mg_app_pw" ]] || die "missing model_gateway_pg_app_pw in ${STATE_DIR}/secrets"
  [[ "$mg_app_pw" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid characters in model_gateway_pg_app_pw"
  [[ -n "$db_admin_pw" ]] || die "missing portal_pg_db_admin_pw in ${STATE_DIR}/secrets"
  [[ "$db_admin_pw" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid characters in portal_pg_db_admin_pw"
  (
    umask 077
    printf 'postgres://%s@portal-postgres.lots-cp.svc.cluster.local:5432/portal?sslmode=verify-full&sslrootcert=/etc/lots-cp-ca/trust-bundle.pem' \
      "portal_migrate:${migrate_pw}" >"$STATE_DIR/secrets/portal_pg_migrate_url"
    printf 'postgres://%s@portal-postgres.lots-cp.svc.cluster.local:5432/portal?sslmode=verify-full&sslrootcert=/etc/lots-cp-ca/trust-bundle.pem' \
      "portal_app:${app_pw}" >"$STATE_DIR/secrets/portal_pg_app_url"
    printf 'postgres://%s@portal-postgres.lots-cp.svc.cluster.local:5432/postgres?sslmode=verify-full&sslrootcert=/etc/lots-cp-ca/trust-bundle.pem' \
      "portal_db_admin:${db_admin_pw}" >"$STATE_DIR/secrets/portal_pg_db_admin_url"
    printf 'postgres://%s@portal-postgres.lots-cp.svc.cluster.local:5432/portal?sslmode=verify-full&sslrootcert=/etc/lots-cp-ca/trust-bundle.pem' \
      "model_gateway_app:${mg_app_pw}" >"$STATE_DIR/secrets/model_gateway_pg_app_url"
  )
  chmod 600 \
    "$STATE_DIR/secrets/portal_pg_migrate_url" \
    "$STATE_DIR/secrets/portal_pg_app_url" \
    "$STATE_DIR/secrets/portal_pg_db_admin_url" \
    "$STATE_DIR/secrets/portal_pg_db_admin_pw" \
    "$STATE_DIR/secrets/model_gateway_pg_app_url"

  apply_secret_from_files "$CP_CONTEXT" lots-cp portal-postgres-auth \
    "superuser_password=$STATE_DIR/secrets/portal_pg_superuser_pw" \
    "migrate_password=$STATE_DIR/secrets/portal_pg_migrate_pw" \
    "app_password=$STATE_DIR/secrets/portal_pg_app_pw" \
    "backup_password=$STATE_DIR/secrets/portal_pg_backup_pw" \
    "${db_admin_key}=$STATE_DIR/secrets/portal_pg_db_admin_pw" \
    "mg_app_password=$STATE_DIR/secrets/model_gateway_pg_app_pw"
  apply_secret_from_files "$CP_CONTEXT" lots-cp portal-postgres-backup \
    "password=$STATE_DIR/secrets/portal_pg_backup_pw"
  apply_secret_from_files "$CP_CONTEXT" lots-cp seaweedfs-pg-backup-creds \
    "access_key=$STATE_DIR/secrets/s3_pg_backup_access_key" \
    "secret_key=$STATE_DIR/secrets/s3_pg_backup_secret_key"
  apply_secret_from_files "$CP_CONTEXT" lots-cp portal-postgres-migrate \
    "database_url=$STATE_DIR/secrets/portal_pg_migrate_url"
  apply_secret_from_files "$CP_CONTEXT" lots-cp portal-postgres-app \
    "database_url=$STATE_DIR/secrets/portal_pg_app_url"
  apply_secret_from_files "$CP_CONTEXT" lots-cp portal-postgres-db-admin \
    "database_url=$STATE_DIR/secrets/portal_pg_db_admin_url"
  apply_secret_from_files "$CP_CONTEXT" lots-cp model-gateway-postgres-app \
    "database_url=$STATE_DIR/secrets/model_gateway_pg_app_url"

  if kubectl --context "$CP_CONTEXT" -n lots-cp get statefulset seaweedfs >/dev/null 2>&1; then
    sync_seaweedfs_config
    kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart statefulset/seaweedfs >/dev/null
    wait_seaweedfs_ready
    create_seaweedfs_bucket "portal-pg-backups"
  fi

  export POSTGRES_IMAGE PORTAL_IMAGE
  (
    local pg_manifest=""
    pg_manifest="$(mktemp)"
    trap 'rm -f "$pg_manifest"' EXIT
    trap 'rm -f "$pg_manifest"; exit 130' INT
    trap 'rm -f "$pg_manifest"; exit 143' TERM
    if declare -F annotate_k8s_stdin >/dev/null; then
      render "k8s/control-plane/postgres" POSTGRES_IMAGE PORTAL_IMAGE | annotate_k8s_stdin >"$pg_manifest"
    else
      render "k8s/control-plane/postgres" POSTGRES_IMAGE PORTAL_IMAGE >"$pg_manifest"
    fi
    [[ -s "$pg_manifest" ]] || die "rendered k8s/control-plane/postgres manifest is empty"
    ensure_portal_postgres_pvc_size "20Gi" "$pg_manifest"
    log "applying portal-postgres StatefulSet and backup CronJob (${CP_CONTEXT})"
    kubectl --context "$CP_CONTEXT" apply -f "$pg_manifest"
  )
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status statefulset/portal-postgres --timeout=180s

  ensure_model_gateway_pg_role
  ensure_portal_db_admin_role

  log "running portal-migrate Job (${CP_CONTEXT})"
  kubectl --context "$CP_CONTEXT" -n lots-cp delete job/portal-migrate --ignore-not-found >/dev/null
  # shellcheck disable=SC2016
  envsubst '${PORTAL_IMAGE}' <"$ROOT/k8s/control-plane/postgres/migrate-job.yaml.tmpl" |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  if ! kubectl --context "$CP_CONTEXT" -n lots-cp wait --for=condition=complete job/portal-migrate --timeout=300s; then
    kubectl --context "$CP_CONTEXT" -n lots-cp logs job/portal-migrate --tail=80 >&2 || true
    die "portal-migrate Job failed on ${CP_CONTEXT}"
  fi
  if declare -F seed_platform_update_channel >/dev/null; then
    seed_platform_update_channel "$CP_CONTEXT"
  fi
}

seed_platform_update_channel() {
  local ctx="${1:-$CP_CONTEXT}"
  local ch="${UPDATE_CHANNEL:-stable}"
  case "$ch" in
    stable|canary) ;;
    *) die "invalid UPDATE_CHANNEL '${ch}': must be stable or canary" ;;
  esac
  if [[ "$ch" == "stable" ]]; then
    return 0
  fi
  log "seeding untouched platform_update_state.channel='${ch}' on ${ctx}"
  kubectl --context "$ctx" -n lots-cp exec statefulset/portal-postgres -- \
    psql -v ON_ERROR_STOP=1 --username=portal_migrate --dbname=portal \
    -c "UPDATE public.platform_update_state SET channel = '${ch}' WHERE id = 1 AND updated_by = '' AND last_applied_seq = 0 AND available_seq = 0;" >/dev/null
}

resolve_effective_image_registry() {
  local ireg="${IMAGE_REGISTRY:-}"
  ireg="${ireg%/}"
  if [[ -n "$ireg" ]]; then
    printf '%s\n' "$ireg"
    return 0
  fi
  printf '%s\n' "$DEFAULT_IMAGE_REGISTRY"
}

sync_update_bundle_jwks_configmap() {
  local ctx="$1"
  local jwks_file="${UPDATE_BUNDLE_JWKS_FILE:-}"
  if [[ -z "$jwks_file" ]]; then
    jwks_file="$(config_value UPDATE_BUNDLE_JWKS_FILE)"
  fi
  if [[ -z "$jwks_file" && -f "$ROOT/update-bundle-jwks.json" && ! -L "$ROOT/update-bundle-jwks.json" && -r "$ROOT/update-bundle-jwks.json" ]]; then
    jwks_file="$ROOT/update-bundle-jwks.json"
  fi
  if [[ -z "$jwks_file" ]]; then
    warn "UPDATE_BUNDLE_JWKS_FILE is unset; skipping ConfigMap/lots-update-bundle-jwks (lots-updater cannot verify signed release bundles until configured)"
    return 0
  fi
  [[ -f "$jwks_file" && -r "$jwks_file" ]] ||
    die "UPDATE_BUNDLE_JWKS_FILE does not exist or is not readable: ${jwks_file}"
  local broker_pub="$STATE_DIR/secrets/portal_broker_signing.pub.pem"
  if [[ ! -f "$broker_pub" || ! -s "$broker_pub" ]]; then
    warn "portal-broker-signing public key is missing or empty (${broker_pub}); skipping key-separation check against portal-broker-signing (verify the update-bundle signing key is distinct)"
  fi
  python3 - "$jwks_file" "$broker_pub" "$py_brokers" <<'PY' || die "invalid UPDATE_BUNDLE_JWKS_FILE (${jwks_file})"
import base64, binascii, hashlib, json, os, re, subprocess, sys

jwks_path, broker_pub, py_brokers = sys.argv[1], sys.argv[2], sys.argv[3]
with open(jwks_path, "rb") as f:
    raw = f.read(65537)
if len(raw) == 0 or len(raw) > 65536:
    print("UPDATE_BUNDLE_JWKS_FILE must be between 1 and 65536 bytes", file=sys.stderr)
    sys.exit(1)

def reject_case_dup_keys(pairs: list[tuple[str, object]]) -> dict[str, object]:
    out: dict[str, object] = {}
    seen_lower: set[str] = set()
    for k, v in pairs:
        kl = k.lower()
        if kl in seen_lower:
            raise ValueError(f"duplicate JSON key (case-insensitive): {k!r}")
        seen_lower.add(kl)
        out[k] = v
    return out

try:
    doc = json.loads(raw.decode("utf-8"), object_pairs_hook=reject_case_dup_keys)
except Exception as exc:
    print(f"UPDATE_BUNDLE_JWKS_FILE invalid JSON: {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(doc, dict) or any(k.lower() == "keys" and k != "keys" for k in doc):
    print("UPDATE_BUNDLE_JWKS_FILE must contain canonical lowercase keys array", file=sys.stderr)
    sys.exit(1)
keys = doc.get("keys")
if not isinstance(keys, list) or len(keys) == 0:
    print("UPDATE_BUNDLE_JWKS_FILE must contain a non-empty keys array", file=sys.stderr)
    sys.exit(1)

B64URL_32_RE = re.compile(r"[A-Za-z0-9_-]{43}")
CANON_JWK_FIELDS = {"kty", "crv", "x", "y", "kid", "use", "alg", "key_ops"}

def decode_p256_coord(val: object, label: str) -> tuple[str, bytes]:
    if not isinstance(val, str) or not B64URL_32_RE.fullmatch(val):
        print(f"{label} must be a canonical unpadded 32-byte base64url string", file=sys.stderr)
        sys.exit(1)
    try:
        raw_coord = base64.urlsafe_b64decode(val + "=")
    except (binascii.Error, ValueError) as exc:
        print(f"{label} has invalid base64url encoding: {exc}", file=sys.stderr)
        sys.exit(1)
    canon = base64.urlsafe_b64encode(raw_coord).rstrip(b"=").decode("ascii")
    if len(raw_coord) != 32 or canon != val:
        print(f"{label} must be a canonical unpadded 32-byte base64url string", file=sys.stderr)
        sys.exit(1)
    return canon, raw_coord

def thumbprint(x: str, y: str) -> str:
    canon = json.dumps({"crv": "P-256", "kty": "EC", "x": x, "y": y}, separators=(",", ":"), sort_keys=True).encode("utf-8")
    return base64.urlsafe_b64encode(hashlib.sha256(canon).digest()).rstrip(b"=").decode("ascii")

bundle_kids = set()
bundle_xy = set()
for idx, k in enumerate(keys):
    if not isinstance(k, dict):
        print(f"UPDATE_BUNDLE_JWKS_FILE keys[{idx}] must be an object", file=sys.stderr)
        sys.exit(1)
    for field in k:
        fl = field.lower()
        if fl == "d":
            print(f"UPDATE_BUNDLE_JWKS_FILE keys[{idx}] must not contain private key material", file=sys.stderr)
            sys.exit(1)
        if fl in CANON_JWK_FIELDS and field != fl:
            print(f"UPDATE_BUNDLE_JWKS_FILE keys[{idx}] has non-canonical JWK field casing: {field!r}", file=sys.stderr)
            sys.exit(1)
    if k.get("kty") != "EC" or k.get("crv") != "P-256":
        print(f"UPDATE_BUNDLE_JWKS_FILE keys[{idx}] must be EC P-256", file=sys.stderr)
        sys.exit(1)
    x, y, kid = k.get("x", ""), k.get("y", ""), k.get("kid", "")
    if not isinstance(x, str) or not isinstance(y, str) or not x or not y:
        print(f"UPDATE_BUNDLE_JWKS_FILE keys[{idx}] missing x/y coordinates", file=sys.stderr)
        sys.exit(1)
    x_canon, x_raw = decode_p256_coord(x, f"UPDATE_BUNDLE_JWKS_FILE keys[{idx}].x")
    y_canon, y_raw = decode_p256_coord(y, f"UPDATE_BUNDLE_JWKS_FILE keys[{idx}].y")
    if isinstance(kid, str) and kid:
        bundle_kids.add(kid)
    bundle_kids.add(thumbprint(x_canon, y_canon))
    bundle_xy.add((x_raw, y_raw))

if broker_pub and os.path.isfile(broker_pub) and os.path.getsize(broker_pub) > 0:
    out = subprocess.check_output(["python3", py_brokers, "pubkey-jwk", broker_pub], text=True)
    broker_jwk = json.loads(out)
    b_kid = broker_jwk.get("kid", "")
    b_x_canon, b_x_raw = decode_p256_coord(broker_jwk.get("x", ""), "portal-broker-signing JWK x")
    b_y_canon, b_y_raw = decode_p256_coord(broker_jwk.get("y", ""), "portal-broker-signing JWK y")
    b_tp = thumbprint(b_x_canon, b_y_canon)
    if (isinstance(b_kid, str) and b_kid and b_kid in bundle_kids) or b_tp in bundle_kids or (b_x_raw, b_y_raw) in bundle_xy:
        print("UPDATE_BUNDLE_JWKS_FILE signing key must be distinct from portal-broker-signing key (kid collision)", file=sys.stderr)
        sys.exit(1)
PY
  log "installing ConfigMap/lots-update-bundle-jwks in namespace lots-cp (${ctx})"
  kubectl --context "$ctx" -n lots-cp create configmap lots-update-bundle-jwks \
    --from-file="jwks.json=${jwks_file}" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
}

sync_portal_broker_signing_jwks_configmap() {
  local ctx="$1"
  local broker_pub="$STATE_DIR/secrets/portal_broker_signing.pub.pem"
  if [[ ! -f "$broker_pub" || ! -s "$broker_pub" ]]; then
    warn "warning: $broker_pub missing or empty; skipping ConfigMap/lots-portal-broker-signing-jwks (lots-updater will fail closed until populated)"
    return 0
  fi
  (
    umask 077
    local jwks_tmp=""
    jwks_tmp="$(mktemp "$STATE_DIR/.portal-broker-jwks.XXXXXX")" || exit 1
    trap 'rm -f "$jwks_tmp"' EXIT
    trap 'rm -f "$jwks_tmp"; exit 130' INT
    trap 'rm -f "$jwks_tmp"; exit 143' TERM
    build_portal_broker_forbidden_jwks "$jwks_tmp" || exit 1
    log "installing ConfigMap/lots-portal-broker-signing-jwks in namespace lots-cp (${ctx})"
    kubectl --context "$ctx" -n lots-cp create configmap lots-portal-broker-signing-jwks \
      --from-file="jwks.json=${jwks_tmp}" \
      --dry-run=client -o yaml |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  ) || die "failed to install ConfigMap/lots-portal-broker-signing-jwks on ${ctx}"
}

seed_lots_updater_state_configmap() {
  local ctx="$1" err_file="" err_msg="" safe_err=""
  err_file="$(umask 077 && mktemp)" ||
    die "unable to create temp file while checking ConfigMap/lots-updater-state on ${ctx}"
  if kubectl --context "$ctx" -n lots-cp get configmap lots-updater-state >/dev/null 2>"$err_file"; then
    rm -f "$err_file"
    return 0
  fi
  err_msg="$(<"$err_file")"
  if [[ "$err_msg" != *"(NotFound)"*"lots-updater-state"* && "$err_msg" != *'configmaps "lots-updater-state" not found'* ]]; then
    rm -f "$err_file"
    safe_err="$(printf '%s' "${err_msg:-kubectl exited non-zero}" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
    die "failed to check ConfigMap/lots-updater-state on ${ctx}: ${safe_err:-kubectl exited non-zero}"
  fi
  log "seeding ConfigMap/lots-updater-state (lastAppliedSeq=0) in namespace lots-cp (${ctx})"
  if {
    kubectl --context "$ctx" -n lots-cp create configmap lots-updater-state \
      --from-literal="lastAppliedSeq=0" --dry-run=client -o yaml |
      if declare -F annotate_k8s_stdin >/dev/null; then annotate_k8s_stdin; else cat; fi |
      kubectl --context "$ctx" create -f -
  } >/dev/null 2>"$err_file"; then
    rm -f "$err_file"
    return 0
  fi
  err_msg="$(<"$err_file")"
  rm -f "$err_file"
  if [[ "$err_msg" == *"(AlreadyExists)"*"lots-updater-state"* || "$err_msg" == *'configmaps "lots-updater-state" already exists'* ]]; then
    log "ConfigMap/lots-updater-state already exists in namespace lots-cp (${ctx}); preserving existing lastAppliedSeq"
    return 0
  fi
  safe_err="$(printf '%s' "${err_msg:-kubectl exited non-zero}" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
  die "failed to create ConfigMap/lots-updater-state on ${ctx}: ${safe_err:-kubectl exited non-zero}"
}

resolve_installed_cp_commit() {
  local LC_ALL=C
  local commit="" raw=""
  if [[ -n "${LOTS_BUILD_SHORT_SHA:-}" ]]; then
    commit="${LOTS_BUILD_SHORT_SHA}"
  fi
  if [[ -z "$commit" && -f "$ROOT/scripts/ARCHIVE_COMMIT" && ! -L "$ROOT/scripts/ARCHIVE_COMMIT" ]]; then
    raw="$(head -c 64 "$ROOT/scripts/ARCHIVE_COMMIT" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$raw" =~ ^[0-9a-f]{7,40}$ ]]; then
      commit="${raw:0:12}"
    fi
  fi
  if [[ -z "$commit" ]] && [[ -d "$ROOT/.git" || -f "$ROOT/.git" ]] && command -v git >/dev/null 2>&1; then
    commit="$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || true)"
  fi
  if [[ -z "$commit" && "${PORTAL_IMAGE:-}" =~ :([0-9a-f]{7,40})@sha256:[0-9a-f]{64}$ ]]; then
    commit="${BASH_REMATCH[1]}"
  fi
  if [[ -n "$commit" && "$commit" != *$'\n'* && "$commit" =~ ^[0-9a-f]{7,40}$ ]]; then
    printf '%s\n' "$commit"
    return 0
  fi
  return 1
}

record_lots_updater_installed_commit() {
  local ctx="$1" commit=""
  commit="$(resolve_installed_cp_commit || true)"
  if [[ -z "$commit" ]]; then
    warn "unable to resolve Control Plane commit SHA; skipping ConfigMap/lots-updater-state installedCommit stamp (set LOTS_BUILD_SHORT_SHA on non-git checkouts)"
    return 0
  fi
  log "recording installedCommit=${commit} in ConfigMap/lots-updater-state (${ctx})"
  (
    err_file="$(umask 077 && mktemp)" ||
      die "unable to create temp file while stamping ConfigMap/lots-updater-state on ${ctx}"
    trap 'rm -f "$err_file"' EXIT
    trap 'rm -f "$err_file"; exit 130' INT
    trap 'rm -f "$err_file"; exit 143' TERM
    if kubectl --context "$ctx" -n lots-cp patch configmap lots-updater-state --type merge \
      -p "{\"data\":{\"installedCommit\":\"${commit}\"}}" >/dev/null 2>"$err_file"; then
      exit 0
    fi
    err_msg="$(<"$err_file")"
    safe_err="$(printf '%s' "${err_msg:-kubectl exited non-zero}" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
    die "failed to record installedCommit in ConfigMap/lots-updater-state on ${ctx}: ${safe_err:-kubectl exited non-zero}"
  )
}

validate_gcp_credentials_preflight() {
  local allow_flag="${1:-0}"
  local allow_env="${ALLOW_NO_GCP_CREDENTIALS:-0}"
  local cred_file="${GCP_CREDENTIALS_FILE:-}"
  if [[ -n "$cred_file" ]]; then
    [[ ! -L "$cred_file" && -f "$cred_file" && -r "$cred_file" && -s "$cred_file" ]] ||
      die "GCP_CREDENTIALS_FILE is set but is not a non-empty readable regular file (not a symlink); mint a 0600 lots-model-gateway (roles/aiplatform.user) JSON key (e.g. ~/.lots/model-gateway-key.json)"
    if declare -F _extract_gcp_sa_json >/dev/null && command -v python3 >/dev/null 2>&1; then
      _extract_gcp_sa_json raw-file "$cred_file" "" ||
        die "GCP_CREDENTIALS_FILE must be valid GCP service account JSON (\"type\": \"service_account\"); mint a 0600 lots-model-gateway (roles/aiplatform.user) JSON key"
    fi
    if [[ "${_gcp_creds_preflight_done:-0}" != "1" ]] && command -v python3 >/dev/null 2>&1; then
      local loose_mode=""
      loose_mode="$(python3 -c 'import os, stat, sys
try:
    mode = stat.S_IMODE(os.lstat(sys.argv[1]).st_mode)
    if mode & 0o077:
        print(f"{mode:04o}")
except OSError:
    pass' "$cred_file" 2>/dev/null || true)"
      if [[ -n "$loose_mode" ]]; then
        warn "GCP_CREDENTIALS_FILE has overly permissive mode ${loose_mode}; tighten with chmod 0600"
      fi
    fi
    return 0
  fi
  if [[ -n "${PROJECT_ID:-}" ]]; then
    if [[ "$allow_flag" == "1" ]] || [[ "$allow_env" == "1" || "$allow_env" == "true" ]]; then
      if [[ "${_gcp_creds_preflight_done:-0}" != "1" ]]; then
        warn "PROJECT_ID is set without GCP_CREDENTIALS_FILE (explicitly allowed via --allow-no-gcp-credentials / ALLOW_NO_GCP_CREDENTIALS=1); model-gateway will fall back to offline 503 mode unless GCE VM metadata or Workload Identity is attached"
      fi
      return 0
    fi
    die "PROJECT_ID is set but GCP_CREDENTIALS_FILE is unset: on baremetal / --no-service-account clusters, model-gateway will silently degrade to offline 503 mode (BUG-076). Mint a 0600 lots-model-gateway (roles/aiplatform.user) JSON key at ~/.lots/model-gateway-key.json and set GCP_CREDENTIALS_FILE in config.env, or pass --allow-no-gcp-credentials (or ALLOW_NO_GCP_CREDENTIALS=1) for GCE VM metadata / Workload Identity / intentional offline mode"
  fi
  return 0
}

install_portal_stack() {
  local with_obs="$1"
  local domain="$2" client_id="$3" allowed_emails_csv="$4" allowed_domains_csv="$5" admin_emails_csv="$6"
  local live_public_url="${7:-}" live_loki_url="${8:-}" live_loki_selector="${9:-}"
  local live_otel_ep="${10:-}" live_reg_url="${11:-}" live_gw_url="${12:-}" live_session_otel_ep="${13:-}"
  local live_mimir_url="${14:-}" ingress_external_ip="${15:-}" cp_kube_access="${16:-${KUBE_ACCESS_CP_MODE:-admin}}"
  local allow_no_gcp_credentials="${17:-0}"
  case "$cp_kube_access" in
    disabled|view|admin) ;;
    *) die "invalid KUBE_ACCESS_CP_MODE '${cp_kube_access}': must be disabled, view, or admin" ;;
  esac
  if declare -F validate_gcp_credentials_preflight >/dev/null; then
    validate_gcp_credentials_preflight "$allow_no_gcp_credentials"
  fi

  ensure_secret_file "$STATE_DIR/secrets/cookie_secret" 32
  ensure_secret_file "$STATE_DIR/secrets/session_key" 32
  ensure_secret_file "$STATE_DIR/secrets/gateway_admin_token" 32
  ensure_secret_file "$STATE_DIR/secrets/s3_portal_access_key" 12
  ensure_secret_file "$STATE_DIR/secrets/s3_portal_secret_key" 24

  local cp_domain_for_env="${domain:-${PORTAL_DOMAIN:-}}"
  if [[ -n "$cp_domain_for_env" ]] && declare -F export_control_plane_url >/dev/null; then
    export_control_plane_url "$cp_domain_for_env"
  fi

  log "applying control-plane namespace, network policy, and portal/gateway secrets (${CP_CONTEXT})"
  if declare -F apply_k8s_annotated >/dev/null; then
    apply_k8s_annotated "$CP_CONTEXT" <"$ROOT/k8s/control-plane/namespace.yaml"
    apply_k8s_annotated "$CP_CONTEXT" <"$ROOT/k8s/control-plane/network-policy.yaml"
  else
    kubectl --context "$CP_CONTEXT" apply -f "$ROOT/k8s/control-plane/namespace.yaml"
    kubectl --context "$CP_CONTEXT" apply -f "$ROOT/k8s/control-plane/network-policy.yaml"
  fi
  ensure_broker_ca_resources "$CP_CONTEXT"

  apply_secret_from_files "$CP_CONTEXT" lots-cp lots-portal \
    "COOKIE_SECRET=$STATE_DIR/secrets/cookie_secret"
  apply_secret_from_files "$CP_CONTEXT" lots-cp model-gateway-keys \
    "SESSION_KEY=$STATE_DIR/secrets/session_key" \
    "GATEWAY_ADMIN_TOKEN=$STATE_DIR/secrets/gateway_admin_token"
  apply_secret_from_files "$CP_CONTEXT" lots-cp seaweedfs-portal-creds \
    "access_key=$STATE_DIR/secrets/s3_portal_access_key" \
    "secret_key=$STATE_DIR/secrets/s3_portal_secret_key"
  ensure_k8s_hex_secret "$CP_CONTEXT" lots-cp lots-user-secrets-kek kek "$STATE_DIR/secrets/user_secrets_kek" 32
  ensure_k8s_hex_secret "$CP_CONTEXT" lots-cp ssh-gateway-token token "$STATE_DIR/secrets/ssh_gateway_token" 32
  ensure_k8s_hex_secret "$CP_CONTEXT" lots-cp kube-gateway-token token "$STATE_DIR/secrets/kube_gateway_token" 32
  ensure_k8s_hex_secret "$CP_CONTEXT" lots-cp lots-updater-token token "$STATE_DIR/secrets/lots_updater_token" 32
  ensure_k8s_hex_secret "$CP_CONTEXT" lots-cp git-gateway-admin-token token "$STATE_DIR/secrets/git_gateway_admin_token" 32
  ensure_k8s_hex_secret "$CP_CONTEXT" lots-cp internal-proxy-auth token "$STATE_DIR/secrets/internal_proxy_auth_token" 32
  sync_node_drain_token_secret "$CP_CONTEXT"
  ensure_ssh_gateway_host_key_secret "$CP_CONTEXT"
  if kubectl --context "$CP_CONTEXT" -n lots-cp get statefulset seaweedfs >/dev/null 2>&1; then
    wait_seaweedfs_ready
    create_seaweedfs_bucket "user-vault"
    create_seaweedfs_bucket "user-git"
    create_seaweedfs_bucket "portal-pg-backups"
    create_seaweedfs_bucket "lots-images"
    create_seaweedfs_bucket "microvm-assets"
  fi

  ensure_ecdsa_p256_keypair "$STATE_DIR/secrets/portal_broker_signing.key" "$STATE_DIR/secrets/portal_broker_signing.pub.pem"
  kubectl --context "$CP_CONTEXT" -n lots-cp create secret generic portal-broker-signing-key \
    --from-file="signing.key=$STATE_DIR/secrets/portal_broker_signing.key" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  if declare -F sync_portal_broker_signing_jwks_configmap >/dev/null; then
    sync_portal_broker_signing_jwks_configmap "$CP_CONTEXT"
  fi
  ensure_k8s_hex_secret "$CP_CONTEXT" lots-cp broker-jwks-feed-token token "$STATE_DIR/secrets/broker_jwks_feed_token" 32
  ensure_k8s_hex_secret "$CP_CONTEXT" lots-cp cred-provider-internal-token token "$STATE_DIR/secrets/cred_provider_internal_token" 32
  if declare -F sync_update_bundle_jwks_configmap >/dev/null; then
    sync_update_bundle_jwks_configmap "$CP_CONTEXT"
  fi
  if declare -F seed_lots_updater_state_configmap >/dev/null; then
    seed_lots_updater_state_configmap "$CP_CONTEXT"
  fi

  install_portal_postgres

  # Remove retired pre-ADR-014 static broker registry objects if present.
  kubectl --context "$CP_CONTEXT" -n lots-cp delete --ignore-not-found \
    configmap/lots-brokers secret/lots-broker-creds >/dev/null 2>&1 || true

  local update_channel="${UPDATE_CHANNEL:-stable}"
  case "$update_channel" in
    stable|canary) ;;
    *) die "invalid UPDATE_CHANNEL '${update_channel}': must be stable or canary" ;;
  esac

  local settings_args=(
    --from-literal="MAX_SESSIONS=${MAX_SESSIONS}"
    --from-literal="IDLE_SUSPEND_SECONDS=${IDLE_SUSPEND_SECONDS}"
    --from-literal="AWAKE_PER_PERSON=${AWAKE_PER_PERSON}"
    --from-literal="SESSIONS_PER_PERSON=${SESSIONS_PER_PERSON}"
    --from-literal="SNAPSHOT_FIDELITY=${SNAPSHOT_FIDELITY}"
    --from-literal="MODEL_GATEWAY_URL=${live_gw_url:-http://model-gateway.lots-cp.svc.cluster.local}"
    --from-literal="SESSION_OTEL_ENDPOINT=${live_session_otel_ep:-http://model-gateway.lots-cp.svc.cluster.local/otlp}"
    --from-literal="KUBE_ACCESS_MAX_TTL_SECONDS=${KUBE_ACCESS_MAX_TTL_SECONDS:-604800}"
    --from-literal="KUBE_ACCESS_CP_MODE=${cp_kube_access}"
    --from-literal="UPDATE_CHANNEL=${update_channel}"
    --from-literal="OIDC_CLIENT_ID=${client_id}"
    --from-literal="OAUTH_ALLOWED_EMAILS=${allowed_emails_csv}"
    --from-literal="OAUTH_ALLOWED_DOMAINS=${allowed_domains_csv}"
    --from-literal="ADMIN_EMAILS=${admin_emails_csv}"
  )
  if [[ -n "${OIDC_ISSUER_URL:-}" ]]; then
    settings_args+=(--from-literal="OIDC_ISSUER_URL=${OIDC_ISSUER_URL}")
  fi
  if [[ -n "${PROJECT_ID:-}" ]]; then
    settings_args+=(--from-literal="GOOGLE_CLOUD_PROJECT=${PROJECT_ID}")
  fi
  if [[ -n "${OCI_ALLOWED_REALM_HOSTS:-}" ]]; then
    OCI_ALLOWED_REALM_HOSTS="$(validate_ingress_value oci-realm-hosts "$OCI_ALLOWED_REALM_HOSTS")" ||
      die "OCI_ALLOWED_REALM_HOSTS is invalid"
    settings_args+=(--from-literal="OCI_ALLOWED_REALM_HOSTS=${OCI_ALLOWED_REALM_HOSTS}")
  fi
  if [[ -n "${OCI_ALLOWED_BLOB_REDIRECT_HOSTS:-}" ]]; then
    OCI_ALLOWED_BLOB_REDIRECT_HOSTS="$(validate_ingress_value oci-blob-redirect-hosts "$OCI_ALLOWED_BLOB_REDIRECT_HOSTS")" ||
      die "OCI_ALLOWED_BLOB_REDIRECT_HOSTS is invalid"
    settings_args+=(--from-literal="OCI_ALLOWED_BLOB_REDIRECT_HOSTS=${OCI_ALLOWED_BLOB_REDIRECT_HOSTS}")
  fi
  if [[ -n "$domain" ]]; then
    settings_args+=(--from-literal="PUBLIC_URL=https://${domain}")
  elif [[ -n "$live_public_url" ]]; then
    settings_args+=(--from-literal="PUBLIC_URL=${live_public_url}")
  fi
  local effective_portal_domain="${domain:-${PORTAL_DOMAIN:-}}"
  if [[ -n "$effective_portal_domain" ]]; then
    settings_args+=(--from-literal="PORTAL_DOMAIN=${effective_portal_domain}")
  fi
  local effective_app_domain="" effective_broker_domain=""
  effective_app_domain="$(resolve_effective_app_domain "$domain")"
  if [[ -n "$effective_app_domain" ]]; then
    settings_args+=(--from-literal="APP_DOMAIN=${effective_app_domain}")
  fi
  effective_broker_domain="$(resolve_effective_broker_domain "$domain")"
  if [[ -n "$effective_broker_domain" ]]; then
    settings_args+=(--from-literal="BROKER_DOMAIN=${effective_broker_domain}")
  fi
  local effective_image_registry="" effective_session_image_registry=""
  if declare -F resolve_effective_image_registry >/dev/null; then
    effective_image_registry="$(resolve_effective_image_registry)"
  elif [[ -n "${IMAGE_REGISTRY:-}" ]]; then
    effective_image_registry="${IMAGE_REGISTRY%/}"
  fi
  if [[ -n "$effective_image_registry" ]]; then
    settings_args+=(--from-literal="IMAGE_REGISTRY=${effective_image_registry}")
  fi
  if declare -F resolve_session_image_registry >/dev/null; then
    effective_session_image_registry="$(resolve_session_image_registry)"
  elif [[ -n "${SESSION_IMAGE_REGISTRY:-}" ]]; then
    effective_session_image_registry="${SESSION_IMAGE_REGISTRY%/}"
  fi
  if [[ -n "$effective_session_image_registry" ]]; then
    settings_args+=(--from-literal="SESSION_IMAGE_REGISTRY=${effective_session_image_registry}")
  fi
  if [[ -z "${SESSION_IMAGE:-}" ]]; then
    if is_in_cluster_zot_registry "${effective_session_image_registry:-$DEFAULT_SESSION_IMAGE_REGISTRY}"; then
      warn "SESSION_IMAGE is unset; Portal will boot in pre-session-image mode until 'make install-session-image' populates CP Zot (${effective_session_image_registry:-$DEFAULT_SESSION_IMAGE_REGISTRY})."
    else
      SESSION_IMAGE="${effective_session_image_registry:-$DEFAULT_SESSION_IMAGE_REGISTRY}/session-base:${SESSION_IMAGE_TAG:-v10}"
      warn "SESSION_IMAGE is unset; defaulting to ${SESSION_IMAGE}. Set SESSION_IMAGE to a digest-pinned reference or run 'make install-session-image'."
    fi
  fi
  if [[ -n "${SESSION_IMAGE:-}" ]]; then
    settings_args+=(--from-literal="SESSION_IMAGE=${SESSION_IMAGE}")
  fi
  if [[ -n "${LOTS_AGENT_IMAGE:-}" ]]; then
    settings_args+=(--from-literal="LOTS_AGENT_IMAGE=${LOTS_AGENT_IMAGE}")
  fi
  if [[ -n "${BROKER_GATEWAY_IMAGE:-}" ]]; then
    settings_args+=(--from-literal="BROKER_GATEWAY_IMAGE=${BROKER_GATEWAY_IMAGE}")
  fi
  if [[ -n "${TASKD_IMAGE:-}" ]]; then
    settings_args+=(--from-literal="TASKD_IMAGE=${TASKD_IMAGE}")
  fi
  if [[ -n "${LOTS_RUNNER_VOLUME_IMAGE:-}" ]]; then
    settings_args+=(--from-literal="LOTS_RUNNER_VOLUME_IMAGE=${LOTS_RUNNER_VOLUME_IMAGE}")
  fi
  local addon_chrome_image="${SESSION_ADDON_CHROME_IMAGE:-}" addon_agents_image="${SESSION_ADDON_AGENTS_IMAGE:-}" addon_image_volumes="${SESSION_ADDON_IMAGE_VOLUMES:-}"
  if [[ -z "$addon_chrome_image" ]]; then
    addon_chrome_image="$(config_value SESSION_ADDON_CHROME_IMAGE)"
  fi
  if [[ -z "$addon_agents_image" ]]; then
    addon_agents_image="$(config_value SESSION_ADDON_AGENTS_IMAGE)"
  fi
  if [[ -z "$addon_image_volumes" ]]; then
    addon_image_volumes="$(config_value SESSION_ADDON_IMAGE_VOLUMES)"
  fi
  if [[ -n "$addon_chrome_image" ]]; then
    settings_args+=(--from-literal="SESSION_ADDON_CHROME_IMAGE=${addon_chrome_image}")
  fi
  if [[ -n "$addon_agents_image" ]]; then
    settings_args+=(--from-literal="SESSION_ADDON_AGENTS_IMAGE=${addon_agents_image}")
  fi
  if [[ -n "$addon_image_volumes" ]]; then
    settings_args+=(--from-literal="SESSION_ADDON_IMAGE_VOLUMES=${addon_image_volumes}")
  fi
  if [[ -n "${LOTS_CRI_CRED_PROVIDER_IMAGE:-}" ]]; then
    settings_args+=(--from-literal="LOTS_CRI_CRED_PROVIDER_IMAGE=${LOTS_CRI_CRED_PROVIDER_IMAGE}")
  fi
  if [[ -n "${INTERNAL_PROXY_IMAGE:-}" ]]; then
    settings_args+=(--from-literal="INTERNAL_PROXY_IMAGE=${INTERNAL_PROXY_IMAGE}")
  fi
  if [[ -n "${OTEL_COLLECTOR_IMAGE:-}" ]]; then
    settings_args+=(--from-literal="OTEL_COLLECTOR_IMAGE=${OTEL_COLLECTOR_IMAGE}")
  fi
  if [[ -n "${ATEWORKER_MICROVM_IMAGE:-}" ]]; then
    settings_args+=(--from-literal="ATEWORKER_MICROVM_IMAGE=${ATEWORKER_MICROVM_IMAGE}")
  fi
  if (( with_obs )); then
    local loki_sel='{service_name="portal"}'
    if [[ -n "$live_loki_selector" ]]; then
      loki_sel="$live_loki_selector"
    fi
    settings_args+=(
      --from-literal="LOKI_URL=${live_loki_url:-http://loki.grafana.svc.cluster.local:3100}"
      --from-literal="LOKI_SELECTOR=${loki_sel}"
      --from-literal="MIMIR_URL=${live_mimir_url:-http://mimir.grafana.svc.cluster.local:9009}"
      --from-literal="OTEL_EXPORTER_OTLP_ENDPOINT=${live_otel_ep:-http://otel-collector.otel-system.svc.cluster.local:4318}"
    )
  fi
  settings_args+=(
    --from-literal="TASK_IMAGE_REGISTRY_URL=${live_reg_url:-https://zot.lots-cp.svc.cluster.local:5000}"
    --from-literal="TASK_IMAGE_REPOS=${TASK_IMAGE_REPOS:-zot.lots-cp.svc.cluster.local:5000/lots-tasks}"
  )
  kubectl --context "$CP_CONTEXT" -n lots-cp create configmap portal-settings \
    "${settings_args[@]}" --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  kubectl --context "$CP_CONTEXT" -n lots-cp create configmap internal-proxy-settings \
    --from-literal="INTERNAL_ALLOWED_CIDRS=${INTERNAL_ALLOWED_CIDRS}" \
    --from-literal="INTERNAL_DENIED_CIDRS=${INTERNAL_DENIED_CIDRS}" \
    --from-literal="CLUSTER_POD_CIDR=${CLUSTER_POD_CIDR}" \
    --from-literal="CLUSTER_SERVICE_CIDR=${CLUSTER_SERVICE_CIDR}" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi

  log "applying lots-builders namespace, quota, and network policy (${CP_CONTEXT})"
  if declare -F apply_k8s_annotated >/dev/null && [[ -n "${LOTS_CONTROL_PLANE_URL:-}" ]]; then
    kubectl kustomize "$ROOT/k8s/control-plane/builders" | apply_k8s_annotated "$CP_CONTEXT"
  else
    kubectl --context "$CP_CONTEXT" apply -k "$ROOT/k8s/control-plane/builders"
  fi

  log "applying model-gateway, portal, lots-updater, ssh-gateway, kube-gateway, git-gateway, build-gateway, internal-proxy, and cred-provider manifests"
  export PORTAL_IMAGE MODEL_GATEWAY_IMAGE SSH_GATEWAY_IMAGE KUBE_GATEWAY_IMAGE GIT_GATEWAY_IMAGE BUILD_GATEWAY_IMAGE INTERNAL_PROXY_IMAGE CRED_PROVIDER_IMAGE LOTS_UPDATER_IMAGE BUILDKIT_IMAGE PROJECT_ID SESSION_BUDGET_USD DEFAULT_IMAGE_VISIBILITY
  local -a portal_render_vars=(PORTAL_IMAGE DEFAULT_IMAGE_VISIBILITY)
  if [[ -n "${LOTS_RUNNER_VOLUME_IMAGE:-}" ]]; then
    export LOTS_RUNNER_VOLUME_IMAGE
    portal_render_vars+=(LOTS_RUNNER_VOLUME_IMAGE)
  fi
  DEFAULT_IMAGE_VISIBILITY="$(config_value DEFAULT_IMAGE_VISIBILITY)"
  DEFAULT_IMAGE_VISIBILITY="${DEFAULT_IMAGE_VISIBILITY:-private}"
  render "k8s/control-plane/model-gateway" MODEL_GATEWAY_IMAGE SESSION_BUDGET_USD |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  if [[ "$cp_kube_access" == "view" || "$cp_kube_access" == "admin" ]]; then
    log "applying portal and kube-gateway with control-plane access overlay (${cp_kube_access})"
    render "k8s/control-plane/patches/kube-gateway-cp-${cp_kube_access}" \
      "${portal_render_vars[@]}" KUBE_GATEWAY_IMAGE |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
    if [[ "$cp_kube_access" == "view" ]]; then
      kubectl --context "$CP_CONTEXT" delete --ignore-not-found \
        clusterrole/kube-gateway-impersonate-admin \
        clusterrolebinding/kube-gateway-impersonate-admin >/dev/null 2>&1 || true
      local ns_rc=0
      has_lots_agent_namespace "$CP_CONTEXT" || ns_rc=$?
      if (( ns_rc == 0 )); then
        # Colocated CP+Broker shares lots-k8s-admin with lots-agent; preserve it.
        log "preserving clusterrolebinding/lots-k8s-admin on ${CP_CONTEXT} (shared with colocated lots-agent namespace)"
      elif (( ns_rc == 1 )); then
        kubectl --context "$CP_CONTEXT" delete --ignore-not-found \
          clusterrolebinding/lots-k8s-admin >/dev/null 2>&1 || true
      fi
    fi
  else
    render "k8s/control-plane/portal" "${portal_render_vars[@]}" |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
    render "k8s/control-plane/kube-gateway" KUBE_GATEWAY_IMAGE |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
    kubectl --context "$CP_CONTEXT" -n lots-cp delete --ignore-not-found \
      serviceaccount/kube-gateway networkpolicy/kube-gateway-cp-apiserver >/dev/null 2>&1 || true
    kubectl --context "$CP_CONTEXT" delete --ignore-not-found \
      clusterrole/kube-gateway-impersonate-view clusterrolebinding/kube-gateway-impersonate-view \
      clusterrole/kube-gateway-impersonate-admin clusterrolebinding/kube-gateway-impersonate-admin >/dev/null 2>&1 || true
    local ns_rc=0
    has_lots_agent_namespace "$CP_CONTEXT" || ns_rc=$?
    if (( ns_rc == 0 )); then
      # Colocated CP+Broker shares lots-k8s-readonly and lots-k8s-admin with lots-agent; preserve them.
      log "preserving lots-k8s-readonly and lots-k8s-admin RBAC on ${CP_CONTEXT} (shared with colocated lots-agent namespace)"
    elif (( ns_rc == 1 )); then
      kubectl --context "$CP_CONTEXT" delete --ignore-not-found \
        clusterrole/lots-k8s-readonly clusterrolebinding/lots-k8s-readonly \
        clusterrolebinding/lots-k8s-admin >/dev/null 2>&1 || true
    fi
  fi
  deploy_colocated_node_drain_sentinel "$CP_CONTEXT"
  render "k8s/control-plane/ssh-gateway" SSH_GATEWAY_IMAGE |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  render "k8s/control-plane/git-gateway" GIT_GATEWAY_IMAGE |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  render "k8s/control-plane/build-gateway" BUILD_GATEWAY_IMAGE BUILDKIT_IMAGE |
    if declare -F inject_deployment_control_plane_env_stdin >/dev/null; then
      inject_deployment_control_plane_env_stdin build-gateway build-gateway lots-cp
    else
      cat
    fi |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  render "k8s/control-plane/internal-proxy" INTERNAL_PROXY_IMAGE |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  render "k8s/control-plane/cred-provider" CRED_PROVIDER_IMAGE |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  render "k8s/control-plane/lots-updater" LOTS_UPDATER_IMAGE |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  # Clean up retired vpc-proxy objects left over from pre-ADR-013 clusters.
  kubectl --context "$CP_CONTEXT" -n lots-cp delete --ignore-not-found \
    deploy/vpc-proxy svc/vpc-proxy sa/vpc-proxy secret/vpc-proxy-auth \
    configmap/vpc-proxy-settings \
    netpol/vpc-proxy-vpc-egress netpol/vpc-proxy-control-plane netpol/vpc-proxy-ingress >/dev/null
  if declare -F sync_registry_pull_secrets >/dev/null; then
    sync_registry_pull_secrets "$CP_CONTEXT"
  fi
  if [[ -n "$ingress_external_ip" ]]; then
    log "patching svc/ssh-gateway with externalIP ${ingress_external_ip} (port 2222) and pinning ssh-gateway to lots.dev/ingress=true on ${CP_CONTEXT}"
    patch_from_template "$CP_CONTEXT" lots-cp svc/ssh-gateway merge \
      "$cp_patches/caddy-vm-externalip.yaml.tmpl" \
      "NODE_IP=${ingress_external_ip}"
    kubectl --context "$CP_CONTEXT" -n lots-cp patch deployment ssh-gateway \
      --type strategic --patch-file "$cp_patches/ssh-gateway-ingress-node-pin.yaml"
  fi

  if [[ -n "$GCP_CREDENTIALS_FILE" ]]; then
    log "mounting GCP_CREDENTIALS_FILE into model-gateway (non-Workload-Identity mode)"
    ensure_gcp_adc_secret lots-cp
    kubectl --context "$CP_CONTEXT" -n lots-cp patch deployment model-gateway \
      --type strategic --patch-file "$cp_patches/model-gateway-gcp-adc.yaml"
  else
    # Safe on GKE Workload Identity and GCE VMs too: model-gateway still tries
    # ADC / metadata credentials first and only falls back to offline telemetry
    # when GCP credentials are unavailable.
    kubectl --context "$CP_CONTEXT" -n lots-cp patch deployment model-gateway \
      --type strategic --patch-file "$cp_patches/model-gateway-offline.yaml"
  fi
}

# has_lots_agent_namespace returns 0 if namespace/lots-agent exists, 1 if
# confirmed NotFound, and 2 on any other kubectl error (caller preserves RBAC).
has_lots_agent_namespace() {
  local ctx="$1" err_file="" err_msg="" safe_err=""
  if ! err_file="$(mktemp)"; then
    warn "unable to create temp file while checking namespace lots-agent on ${ctx}; preserving shared lots-k8s RBAC"
    return 2
  fi
  if kubectl --context "$ctx" get namespace lots-agent >/dev/null 2>"$err_file"; then
    rm -f "$err_file"
    return 0
  fi
  err_msg="$(<"$err_file")"
  rm -f "$err_file"
  local trimmed_err="${err_msg}"
  while [[ "$trimmed_err" == *$'\n' || "$trimmed_err" == *$'\r' ]]; do
    trimmed_err="${trimmed_err%?}"
  done
  if [[ "$trimmed_err" == 'Error from server (NotFound): namespaces "lots-agent" not found' ]]; then
    return 1
  fi
  safe_err="$(printf '%s' "${err_msg:-kubectl exited non-zero}" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
  warn "unable to verify whether namespace lots-agent exists on ${ctx} (${safe_err:-kubectl exited non-zero}); preserving shared lots-k8s RBAC"
  return 2
}

# get_portal_settings_cm_json CONTEXT prints ConfigMap/portal-settings JSON
# when present, prints nothing (returns 0) when confirmed NotFound, and dies
# on any other kubectl error.
get_portal_settings_cm_json() {
  local ctx="$1" err_file="" err_msg="" safe_err="" cm_json=""
  err_file="$(umask 077 && mktemp)" || die "unable to create temp file while reading portal-settings"
  chmod 0600 "$err_file"
  if cm_json="$(kubectl --context "$ctx" -n lots-cp get configmap portal-settings -o json 2>"$err_file")"; then
    rm -f "$err_file"
    printf '%s' "$cm_json"
    return 0
  fi
  err_msg="$(<"$err_file")"
  rm -f "$err_file"
  local trimmed_err="${err_msg}"
  while [[ "$trimmed_err" == *$'\n' || "$trimmed_err" == *$'\r' ]]; do
    trimmed_err="${trimmed_err%?}"
  done
  if [[ "$trimmed_err" == 'Error from server (NotFound): configmaps "portal-settings" not found' || \
    "$trimmed_err" == 'Error from server (NotFound): namespaces "lots-cp" not found' ]]; then
    return 0
  fi
  safe_err="$(printf '%s' "${err_msg:-kubectl exited non-zero}" | LC_ALL=C tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
  die "failed to read ConfigMap/portal-settings on ${ctx}: ${safe_err:-kubectl exited non-zero}"
}

has_podcert_trust_bundle() {
  local ctx="$1"
  local signers="" ready="" err_file="" err_msg=""
  err_file="$(mktemp)"

  if ! signers="$(kubectl --context "$ctx" get clustertrustbundles -l podcert.ate.dev/canarying=live -o jsonpath='{.items[*].spec.signerName}' 2>"$err_file")"; then
    err_msg="$(<"$err_file")"
    rm -f "$err_file"
    if [[ "$err_msg" == *"the server doesn't have a resource type"* || "$err_msg" == *"the server could not find the requested resource"* || "$err_msg" == *"NotFound"* ]]; then
      return 1
    fi
    die "checking ClusterTrustBundles on ${ctx} failed: ${err_msg:-kubectl exited non-zero}"
  fi
  signers="${signers//$'\n'/ }"
  signers="${signers//$'\t'/ }"
  if [[ " ${signers} " != *" servicedns.podcert.ate.dev/identity "* ]] ||
    [[ " ${signers} " != *" podidentity.podcert.ate.dev/identity "* ]]; then
    rm -f "$err_file"
    return 1
  fi

  if ! ready="$(kubectl --context "$ctx" -n podcertificate-controller-system get pods -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>"$err_file")"; then
    err_msg="$(<"$err_file")"
    rm -f "$err_file"
    if [[ "$err_msg" == *"NotFound"* ]]; then
      return 1
    fi
    die "checking podcertificate-controller-system pods on ${ctx} failed: ${err_msg:-kubectl exited non-zero}"
  fi
  rm -f "$err_file"
  grep -qx 'True' <<<"$ready"
}

wait_cred_provider_if_podcert_ready() {
  local ctx="$1"
  if has_podcert_trust_bundle "$ctx"; then
    log "waiting for cred-provider"
    kubectl --context "$ctx" -n lots-cp rollout status deployment/cred-provider --timeout=120s
  else
    log "deferring cred-provider readiness until Substrate podcertificate-controller is installed on ${ctx}"
  fi
}

cmd_install_portal() {
  local allow_no_gcp_credentials=0
  while (( $# > 0 )); do
    case "$1" in
      --allow-no-gcp-credentials) allow_no_gcp_credentials=1 ;;
      -h|--help) usage; return 0 ;;
      *) die "unknown flag for install-portal: $1" ;;
    esac
    shift
  done
  need_cmd kubectl
  need_cmd openssl
  need_cmd python3
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (kubectl context for the control-plane cluster)"
  resolve_cp_project_id
  ensure_state_dir
  load_images_env
  [[ -n "${PORTAL_IMAGE:-}" && -n "${MODEL_GATEWAY_IMAGE:-}" && -n "${SSH_GATEWAY_IMAGE:-}" && -n "${KUBE_GATEWAY_IMAGE:-}" && -n "${GIT_GATEWAY_IMAGE:-}" && -n "${BUILD_GATEWAY_IMAGE:-}" && -n "${INTERNAL_PROXY_IMAGE:-}" && -n "${CRED_PROVIDER_IMAGE:-}" && -n "${LOTS_UPDATER_IMAGE:-}" ]] ||
    die "run 'scripts/platform.sh build' first (or provide images.env / export PORTAL_IMAGE, MODEL_GATEWAY_IMAGE, SSH_GATEWAY_IMAGE, KUBE_GATEWAY_IMAGE, GIT_GATEWAY_IMAGE, BUILD_GATEWAY_IMAGE, INTERNAL_PROXY_IMAGE, CRED_PROVIDER_IMAGE, LOTS_UPDATER_IMAGE)"

  local oidc_client_id="" oidc_issuer_url="" allowed_emails="" allowed_domains="" admin_emails=""
  resolve_portal_auth_config

  local with_obs=0 domain="" has_otel_svc=0
  local live_public_url="" live_portal_domain="" live_app_domain="" live_broker_domain="" live_agent_image="" live_loki_url="" live_loki_selector="" live_mimir_url=""
  local live_broker_gw_image="" live_tasks_image="" live_runner_volume_image="" live_cri_cred_image="" live_otel_image="" live_ateworker_image=""
  local live_otel_ep="" live_reg_url="" live_task_repos="" live_gw_url="" live_session_otel_ep=""
  local live_kube_max_ttl="" live_kube_cp_mode="" live_image_registry="" live_session_image_registry="" live_update_channel=""
  local live_oidc_issuer_url="" live_oci_realm_hosts="" live_oci_blob_hosts=""
  local live_google_cloud_project="" live_addon_chrome_image="" live_addon_agents_image="" live_addon_image_volumes=""
  local existing_cm=""
  existing_cm="$(get_portal_settings_cm_json "$CP_CONTEXT")"
  if [[ -n "$existing_cm" ]]; then
    local _cm_k="" _cm_v="" _cm_tmp=""
    _cm_tmp="$(umask 077 && mktemp)" || die "unable to create temp file while parsing portal-settings"
    chmod 0600 "$_cm_tmp"
    if ! printf '%s' "$existing_cm" | python3 -c 'import json, sys
def no_dup(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            sys.exit(1)
        out[k] = v
    return out
def no_const(_):
    sys.exit(1)
doc = json.load(sys.stdin, object_pairs_hook=no_dup, parse_constant=no_const)
if not isinstance(doc, dict):
    sys.exit(1)
d = doc.get("data")
if d is None:
    d = {}
if not isinstance(d, dict):
    sys.exit(1)
for k in sys.argv[1:]:
    if k not in d or d[k] is None:
        continue
    v = d[k]
    if not isinstance(v, str) or "\0" in v:
        sys.exit(1)
    if v:
        sys.stdout.write(f"{k}\0{v}\0")' \
      PUBLIC_URL PORTAL_DOMAIN APP_DOMAIN BROKER_DOMAIN IMAGE_REGISTRY SESSION_IMAGE_REGISTRY LOTS_AGENT_IMAGE BROKER_GATEWAY_IMAGE TASKD_IMAGE LOTS_RUNNER_VOLUME_IMAGE \
      LOTS_CRI_CRED_PROVIDER_IMAGE OTEL_COLLECTOR_IMAGE ATEWORKER_MICROVM_IMAGE LOKI_URL LOKI_SELECTOR \
      MIMIR_URL OTEL_EXPORTER_OTLP_ENDPOINT TASK_IMAGE_REGISTRY_URL TASK_IMAGE_REPOS MODEL_GATEWAY_URL SESSION_OTEL_ENDPOINT \
      KUBE_ACCESS_MAX_TTL_SECONDS KUBE_ACCESS_CP_MODE UPDATE_CHANNEL OIDC_ISSUER_URL OCI_ALLOWED_REALM_HOSTS OCI_ALLOWED_BLOB_REDIRECT_HOSTS GOOGLE_CLOUD_PROJECT SESSION_ADDON_CHROME_IMAGE SESSION_ADDON_AGENTS_IMAGE SESSION_ADDON_IMAGE_VOLUMES >"$_cm_tmp"; then
      rm -f "$_cm_tmp"
      die "failed to parse ConfigMap/portal-settings JSON on ${CP_CONTEXT}"
    fi
    while IFS= read -r -d '' _cm_k && IFS= read -r -d '' _cm_v; do
      case "$_cm_k" in
        PUBLIC_URL) live_public_url="$_cm_v" ;;
        PORTAL_DOMAIN) live_portal_domain="$_cm_v" ;;
        APP_DOMAIN) live_app_domain="$_cm_v" ;;
        BROKER_DOMAIN) live_broker_domain="$_cm_v" ;;
        IMAGE_REGISTRY) live_image_registry="$_cm_v" ;;
        SESSION_IMAGE_REGISTRY) live_session_image_registry="$_cm_v" ;;
        LOTS_AGENT_IMAGE) live_agent_image="$_cm_v" ;;
        BROKER_GATEWAY_IMAGE) live_broker_gw_image="$_cm_v" ;;
        TASKD_IMAGE) live_tasks_image="$_cm_v" ;;
        LOTS_RUNNER_VOLUME_IMAGE) live_runner_volume_image="$_cm_v" ;;
        LOTS_CRI_CRED_PROVIDER_IMAGE) live_cri_cred_image="$_cm_v" ;;
        OTEL_COLLECTOR_IMAGE) live_otel_image="$_cm_v" ;;
        ATEWORKER_MICROVM_IMAGE) live_ateworker_image="$_cm_v" ;;
        LOKI_URL) live_loki_url="$_cm_v" ;;
        LOKI_SELECTOR) live_loki_selector="$_cm_v" ;;
        MIMIR_URL) live_mimir_url="$_cm_v" ;;
        OTEL_EXPORTER_OTLP_ENDPOINT) live_otel_ep="$_cm_v" ;;
        TASK_IMAGE_REGISTRY_URL) live_reg_url="$_cm_v" ;;
        TASK_IMAGE_REPOS) live_task_repos="$_cm_v" ;;
        MODEL_GATEWAY_URL) live_gw_url="$_cm_v" ;;
        SESSION_OTEL_ENDPOINT) live_session_otel_ep="$_cm_v" ;;
        KUBE_ACCESS_MAX_TTL_SECONDS) live_kube_max_ttl="$_cm_v" ;;
        KUBE_ACCESS_CP_MODE) live_kube_cp_mode="$_cm_v" ;;
        UPDATE_CHANNEL) live_update_channel="$_cm_v" ;;
        OIDC_ISSUER_URL) live_oidc_issuer_url="$_cm_v" ;;
        OCI_ALLOWED_REALM_HOSTS) live_oci_realm_hosts="$_cm_v" ;;
        OCI_ALLOWED_BLOB_REDIRECT_HOSTS) live_oci_blob_hosts="$_cm_v" ;;
        GOOGLE_CLOUD_PROJECT) live_google_cloud_project="$_cm_v" ;;
        SESSION_ADDON_CHROME_IMAGE) live_addon_chrome_image="$_cm_v" ;;
        SESSION_ADDON_AGENTS_IMAGE) live_addon_agents_image="$_cm_v" ;;
        SESSION_ADDON_IMAGE_VOLUMES) live_addon_image_volumes="$_cm_v" ;;
      esac
    done <"$_cm_tmp"
    rm -f "$_cm_tmp"
  fi
  if [[ -n "$(kubectl --context "$CP_CONTEXT" -n otel-system get svc otel-collector -o name 2>/dev/null || true)" ]]; then
    has_otel_svc=1
    with_obs=1
  elif [[ -n "$live_loki_url" || -n "$live_mimir_url" || -n "$live_otel_ep" ]]; then
    with_obs=1
  fi
  if [[ "$live_public_url" == https://* ]]; then
    domain="${live_public_url#https://}"
    domain="${domain%%/*}"
    if [[ -z "${PORTAL_DOMAIN:-}" ]]; then
      domain="$(validate_ingress_value domain "$domain")" ||
        die "live portal-settings PUBLIC_URL domain is invalid; set PORTAL_DOMAIN explicitly to override"
    else
      domain="$(validate_ingress_value domain "$PORTAL_DOMAIN")"
    fi
  elif [[ -n "$(kubectl --context "$CP_CONTEXT" -n lots-cp get svc caddy -o name 2>/dev/null || true)" ]] &&
    [[ -n "${PORTAL_DOMAIN:-}" ]]; then
    domain="$(validate_ingress_value domain "$PORTAL_DOMAIN")"
  fi
  if [[ -z "${PORTAL_DOMAIN:-}" && -n "$live_portal_domain" ]]; then
    live_portal_domain="$(validate_ingress_value domain "$live_portal_domain")" ||
      die "live portal-settings PORTAL_DOMAIN is invalid; set PORTAL_DOMAIN explicitly to override"
  fi
  if [[ -z "${IMAGE_REGISTRY:-}" && -n "$live_image_registry" ]]; then
    local _stripped_live_reg=""
    _stripped_live_reg="$(printf '%s' "$live_image_registry" | LC_ALL=C tr -cd '\041-\176')"
    if [[ "$live_image_registry" != "$_stripped_live_reg" || "$live_image_registry" == *"://"* || "$live_image_registry" == -* ]]; then
      die "live portal-settings IMAGE_REGISTRY is invalid (must contain only printable non-whitespace ASCII without a URL scheme or leading '-'); set IMAGE_REGISTRY explicitly to override"
    fi
  fi
  if [[ -z "${SESSION_IMAGE_REGISTRY:-}" && -n "$live_session_image_registry" ]]; then
    local _stripped_live_sreg=""
    _stripped_live_sreg="$(printf '%s' "$live_session_image_registry" | LC_ALL=C tr -cd '\041-\176')"
    if [[ "$live_session_image_registry" != "$_stripped_live_sreg" || "$live_session_image_registry" == *"://"* || "$live_session_image_registry" == -* ]]; then
      die "live portal-settings SESSION_IMAGE_REGISTRY is invalid (must contain only printable non-whitespace ASCII without a URL scheme or leading '-'); set SESSION_IMAGE_REGISTRY explicitly to override"
    fi
  fi
  if [[ -n "$live_update_channel" ]]; then
    case "$live_update_channel" in
      stable|canary) ;;
      *) die "live portal-settings UPDATE_CHANNEL is invalid (must be stable or canary)" ;;
    esac
  fi
  local explicit_update_channel=""
  if [[ -n "${UPDATE_CHANNEL:-}" && -z "${_config_file_defaults[UPDATE_CHANNEL]:-}" ]]; then
    explicit_update_channel="${UPDATE_CHANNEL}"
  elif [[ -f "${ROOT}/config.env" ]] && declare -F _env_file_value >/dev/null; then
    explicit_update_channel="$(_env_file_value "${ROOT}/config.env" UPDATE_CHANNEL || true)"
  fi
  if [[ -z "${PROJECT_ID:-}" && -n "$live_google_cloud_project" ]]; then
    local _stripped_live_proj=""
    _stripped_live_proj="$(printf '%s' "$live_google_cloud_project" | LC_ALL=C tr -cd '\041-\176')"
    if [[ "$live_google_cloud_project" != "$_stripped_live_proj" || "$live_google_cloud_project" == -* ]]; then
      die "live portal-settings GOOGLE_CLOUD_PROJECT is invalid; set PROJECT_ID explicitly to override"
    fi
  fi
  if [[ -z "${oidc_issuer_url:-}" && -z "${OIDC_ISSUER_URL:-}" && -n "$live_oidc_issuer_url" ]]; then
    if ! live_oidc_issuer_url="$(validate_ingress_value issuer-url "$live_oidc_issuer_url")"; then
      die "live portal-settings OIDC_ISSUER_URL is invalid; set OIDC_ISSUER_URL explicitly to override"
    fi
  fi
  if [[ -n "${OCI_ALLOWED_REALM_HOSTS:-}" ]]; then
    if ! OCI_ALLOWED_REALM_HOSTS="$(validate_ingress_value oci-realm-hosts "$OCI_ALLOWED_REALM_HOSTS")"; then
      die "OCI_ALLOWED_REALM_HOSTS is invalid"
    fi
  elif [[ -n "$live_oci_realm_hosts" ]]; then
    if ! live_oci_realm_hosts="$(validate_ingress_value oci-realm-hosts "$live_oci_realm_hosts")"; then
      die "live portal-settings OCI_ALLOWED_REALM_HOSTS is invalid; set OCI_ALLOWED_REALM_HOSTS explicitly to override"
    fi
  fi
  if [[ -n "${OCI_ALLOWED_BLOB_REDIRECT_HOSTS:-}" ]]; then
    if ! OCI_ALLOWED_BLOB_REDIRECT_HOSTS="$(validate_ingress_value oci-blob-redirect-hosts "$OCI_ALLOWED_BLOB_REDIRECT_HOSTS")"; then
      die "OCI_ALLOWED_BLOB_REDIRECT_HOSTS is invalid"
    fi
  elif [[ -n "$live_oci_blob_hosts" ]]; then
    if ! live_oci_blob_hosts="$(validate_ingress_value oci-blob-redirect-hosts "$live_oci_blob_hosts")"; then
      die "live portal-settings OCI_ALLOWED_BLOB_REDIRECT_HOSTS is invalid; set OCI_ALLOWED_BLOB_REDIRECT_HOSTS explicitly to override"
    fi
  fi
  local addon_cfg_chrome="" addon_cfg_agents="" addon_cfg_volumes=""
  if [[ -z "${SESSION_ADDON_CHROME_IMAGE:-}" ]]; then
    addon_cfg_chrome="$(config_value SESSION_ADDON_CHROME_IMAGE)"
  fi
  if [[ -z "${SESSION_ADDON_AGENTS_IMAGE:-}" ]]; then
    addon_cfg_agents="$(config_value SESSION_ADDON_AGENTS_IMAGE)"
  fi
  if [[ -z "${SESSION_ADDON_IMAGE_VOLUMES:-}" ]]; then
    addon_cfg_volumes="$(config_value SESSION_ADDON_IMAGE_VOLUMES)"
  fi
  local _addon_k="" _addon_v="" _addon_override="" _addon_stripped=""
  for _addon_k in SESSION_ADDON_CHROME_IMAGE SESSION_ADDON_AGENTS_IMAGE SESSION_ADDON_IMAGE_VOLUMES; do
    case "$_addon_k" in
      SESSION_ADDON_CHROME_IMAGE) _addon_override="${SESSION_ADDON_CHROME_IMAGE:-${addon_cfg_chrome:-}}"; _addon_v="$live_addon_chrome_image" ;;
      SESSION_ADDON_AGENTS_IMAGE) _addon_override="${SESSION_ADDON_AGENTS_IMAGE:-${addon_cfg_agents:-}}"; _addon_v="$live_addon_agents_image" ;;
      SESSION_ADDON_IMAGE_VOLUMES) _addon_override="${SESSION_ADDON_IMAGE_VOLUMES:-${addon_cfg_volumes:-}}"; _addon_v="$live_addon_image_volumes" ;;
    esac
    if [[ -z "$_addon_override" && -n "$_addon_v" ]]; then
      if [[ "$_addon_k" == "SESSION_ADDON_IMAGE_VOLUMES" ]]; then
        _addon_stripped="$(printf '%s' "$_addon_v" | LC_ALL=C tr -cd '\040-\176')"
      else
        _addon_stripped="$(printf '%s' "$_addon_v" | LC_ALL=C tr -cd '\041-\176')"
      fi
      if [[ "$_addon_v" != "$_addon_stripped" ]]; then
        die "live portal-settings ${_addon_k} is invalid (must not contain control characters or newlines); set ${_addon_k} explicitly to override"
      fi
    fi
  done
  local PROJECT_ID="${PROJECT_ID:-$live_google_cloud_project}"
  local SESSION_ADDON_CHROME_IMAGE="${SESSION_ADDON_CHROME_IMAGE:-${addon_cfg_chrome:-$live_addon_chrome_image}}"
  local SESSION_ADDON_AGENTS_IMAGE="${SESSION_ADDON_AGENTS_IMAGE:-${addon_cfg_agents:-$live_addon_agents_image}}"
  local SESSION_ADDON_IMAGE_VOLUMES="${SESSION_ADDON_IMAGE_VOLUMES:-${addon_cfg_volumes:-$live_addon_image_volumes}}"
  local UPDATE_CHANNEL="${explicit_update_channel:-${live_update_channel:-${UPDATE_CHANNEL:-stable}}}"
  local OIDC_ISSUER_URL="${oidc_issuer_url:-${OIDC_ISSUER_URL:-$live_oidc_issuer_url}}"
  local OCI_ALLOWED_REALM_HOSTS="${OCI_ALLOWED_REALM_HOSTS:-$live_oci_realm_hosts}"
  local OCI_ALLOWED_BLOB_REDIRECT_HOSTS="${OCI_ALLOWED_BLOB_REDIRECT_HOSTS:-$live_oci_blob_hosts}"
  local PORTAL_DOMAIN="${PORTAL_DOMAIN:-$live_portal_domain}"
  local APP_DOMAIN="${APP_DOMAIN:-$live_app_domain}"
  local BROKER_DOMAIN="${BROKER_DOMAIN:-$live_broker_domain}"
  local IMAGE_REGISTRY="${IMAGE_REGISTRY:-$live_image_registry}"
  local SESSION_IMAGE_REGISTRY="${SESSION_IMAGE_REGISTRY:-$live_session_image_registry}"
  local LOTS_AGENT_IMAGE="${LOTS_AGENT_IMAGE:-$live_agent_image}"
  local BROKER_GATEWAY_IMAGE="${BROKER_GATEWAY_IMAGE:-$live_broker_gw_image}"
  local TASKD_IMAGE="${TASKD_IMAGE:-$live_tasks_image}"
  local LOTS_RUNNER_VOLUME_IMAGE="${LOTS_RUNNER_VOLUME_IMAGE:-$live_runner_volume_image}"
  local LOTS_CRI_CRED_PROVIDER_IMAGE="${LOTS_CRI_CRED_PROVIDER_IMAGE:-$live_cri_cred_image}"
  local OTEL_COLLECTOR_IMAGE="${OTEL_COLLECTOR_IMAGE:-$live_otel_image}"
  local ATEWORKER_MICROVM_IMAGE="${ATEWORKER_MICROVM_IMAGE:-$live_ateworker_image}"
  local TASK_IMAGE_REPOS="${TASK_IMAGE_REPOS:-$live_task_repos}"
  local explicit_kube_max_ttl="" explicit_kube_cp_mode=""
  if [[ -n "${KUBE_ACCESS_MAX_TTL_SECONDS:-}" && -z "${_config_file_defaults[KUBE_ACCESS_MAX_TTL_SECONDS]:-}" ]]; then
    explicit_kube_max_ttl="${KUBE_ACCESS_MAX_TTL_SECONDS}"
  elif [[ -f "${ROOT}/config.env" ]] && declare -F _env_file_value >/dev/null; then
    explicit_kube_max_ttl="$(_env_file_value "${ROOT}/config.env" KUBE_ACCESS_MAX_TTL_SECONDS || true)"
  fi
  if [[ -n "$live_kube_max_ttl" && -n "$explicit_kube_max_ttl" && "$explicit_kube_max_ttl" != "$live_kube_max_ttl" ]]; then
    local safe_live_ttl safe_ttl
    safe_live_ttl="$(printf '%s' "$live_kube_max_ttl" | LC_ALL=C tr -cd '0-9A-Za-z._-')"
    safe_ttl="$(printf '%s' "$explicit_kube_max_ttl" | LC_ALL=C tr -cd '0-9A-Za-z._-')"
    warn "preserving live portal-settings KUBE_ACCESS_MAX_TTL_SECONDS=${safe_live_ttl:-invalid} (env/config.env sets ${safe_ttl:-invalid}; re-run install-cp to change it)"
  fi
  if [[ -n "${KUBE_ACCESS_CP_MODE:-}" && -z "${_config_file_defaults[KUBE_ACCESS_CP_MODE]:-}" ]]; then
    explicit_kube_cp_mode="${KUBE_ACCESS_CP_MODE}"
  elif [[ -f "${ROOT}/config.env" ]] && declare -F _env_file_value >/dev/null; then
    explicit_kube_cp_mode="$(_env_file_value "${ROOT}/config.env" KUBE_ACCESS_CP_MODE || true)"
  fi
  if [[ -n "$live_kube_cp_mode" && -n "$explicit_kube_cp_mode" && "$explicit_kube_cp_mode" != "$live_kube_cp_mode" ]]; then
    local safe_live_cp_mode safe_cp_mode
    safe_live_cp_mode="$(printf '%s' "$live_kube_cp_mode" | LC_ALL=C tr -cd '0-9A-Za-z._-')"
    safe_cp_mode="$(printf '%s' "$explicit_kube_cp_mode" | LC_ALL=C tr -cd '0-9A-Za-z._-')"
    local cp_hint="install-cp --with-cp-kube-access=<disabled|view|admin>"
    if [[ "$explicit_kube_cp_mode" =~ ^(disabled|view|admin)$ ]]; then
      cp_hint="install-cp --with-cp-kube-access=${explicit_kube_cp_mode}"
    fi
    warn "preserving live portal-settings KUBE_ACCESS_CP_MODE=${safe_live_cp_mode:-invalid} (env/config.env sets ${safe_cp_mode:-invalid}; re-run ${cp_hint} to change it)"
  fi
  local KUBE_ACCESS_MAX_TTL_SECONDS="${live_kube_max_ttl:-${KUBE_ACCESS_MAX_TTL_SECONDS:-604800}}"
  local cp_kube_access=""
  if [[ -n "$live_kube_cp_mode" ]]; then
    cp_kube_access="$live_kube_cp_mode"
  elif [[ -n "$existing_cm" ]]; then
    cp_kube_access="disabled"
    warn "existing ConfigMap/portal-settings omits KUBE_ACCESS_CP_MODE; preserving legacy disabled mode (re-run install-cp --with-cp-kube-access=admin|view to enable)"
  else
    cp_kube_access="${KUBE_ACCESS_CP_MODE:-admin}"
  fi
  local _gcp_creds_preflight_done=0
  validate_gcp_credentials_preflight "$allow_no_gcp_credentials"
  _gcp_creds_preflight_done=1

  if [[ -n "${domain:-${PORTAL_DOMAIN:-}}" ]] && declare -F export_control_plane_url >/dev/null; then
    export_control_plane_url "${domain:-${PORTAL_DOMAIN:-}}"
  fi
  if declare -F install_cp_podcert_signer >/dev/null; then
    install_cp_podcert_signer "$CP_CONTEXT"
  fi
  if declare -F ensure_registry_credentials >/dev/null; then
    ensure_registry_credentials "$CP_CONTEXT"
  fi
  install_portal_stack "$with_obs" "$domain" \
    "$oidc_client_id" "$allowed_emails" "$allowed_domains" "$admin_emails" \
    "$live_public_url" "$live_loki_url" "$live_loki_selector" \
    "$live_otel_ep" "$live_reg_url" "$live_gw_url" "$live_session_otel_ep" \
    "$live_mimir_url" "" "$cp_kube_access" "$allow_no_gcp_credentials"
  if [[ -n "$OTLP_UPSTREAM_ENDPOINT" ]]; then
    patch_model_gateway_otlp "$OTLP_UPSTREAM_ENDPOINT"
  elif (( has_otel_svc )); then
    patch_model_gateway_otlp "http://otel-collector.otel-system.svc.cluster.local:4318"
  fi

  log "waiting for model-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/model-gateway --timeout=180s
  update_portal_gateway_urls
  log "restarting portal so updated portal-settings take effect"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart deployment/portal
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/portal --timeout=120s
  log "waiting for ssh-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/ssh-gateway --timeout=120s
  log "waiting for kube-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/kube-gateway --timeout=120s
  log "waiting for git-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/git-gateway --timeout=120s
  log "waiting for build-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/build-gateway --timeout=120s
  log "restarting internal-proxy so updated internal-proxy-settings take effect"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart deployment/internal-proxy
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/internal-proxy --timeout=120s
  wait_cred_provider_if_podcert_ready "$CP_CONTEXT"
  log "waiting for lots-updater"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/lots-updater --timeout=120s

  local portal_ep=""
  portal_ep="$(resolve_svc_endpoint "$CP_CONTEXT" lots-cp portal 80 || true)"
  if [[ -n "$portal_ep" ]]; then
    printf '%s\n' "$portal_ep" >"$STATE_DIR/portal_endpoint"
  fi
}

cmd_uninstall_portal() {
  need_cmd kubectl
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT"
  log "removing portal, lots-updater, portal-postgres, model-gateway, ssh-gateway, kube-gateway, git-gateway, build-gateway, internal-proxy, and cred-provider from ${CP_CONTEXT}"
  kubectl --context "$CP_CONTEXT" -n lots-cp delete \
    deployment/portal svc/portal svc/portal-sandbox svc/portal-webhook serviceaccount/portal pvc/portal-data \
    deployment/lots-podcert-signer serviceaccount/lots-podcert-signer networkpolicy/lots-podcert-signer-control-plane secret/lots-cp-pki-ca \
    deployment/lots-updater serviceaccount/lots-updater role/lots-updater rolebinding/lots-updater \
    secret/lots-updater-token configmap/lots-update-bundle-jwks configmap/lots-portal-broker-signing-jwks configmap/lots-updater-state \
    networkpolicy/lots-updater-control-plane \
    daemonset/node-drain-sentinel \
    role/portal-pod-reader rolebinding/portal-pod-reader \
    role/portal-seaweedfs-tuner rolebinding/portal-seaweedfs-tuner \
    configmap/portal-settings configmap/internal-proxy-settings configmap/lots-brokers configmap/broker-ca \
    secret/lots-portal secret/lots-broker-creds secret/lots-user-secrets-kek \
    secret/lots-node-drain-token secret/broker-ca-key secret/zot-ca-key \
    statefulset/portal-postgres svc/portal-postgres serviceaccount/portal-postgres configmap/portal-postgres-init configmap/portal-postgres-hba \
    serviceaccount/zot \
    cronjob/portal-pg-backup job/portal-migrate job/portal-import-json \
    secret/portal-postgres-auth secret/portal-postgres-backup \
    secret/seaweedfs-pg-backup-creds secret/portal-pg-backup-s3 \
    secret/portal-postgres-migrate secret/portal-postgres-app secret/portal-postgres-db-admin secret/model-gateway-postgres-app \
    networkpolicy/portal-postgres-control-plane \
    networkpolicy/portal-migrate-control-plane \
    networkpolicy/portal-pg-backup-control-plane \
    networkpolicy/node-drain-sentinel-control-plane \
    networkpolicy/kube-gateway-control-plane \
    networkpolicy/kube-gateway-cp-apiserver \
    deployment/model-gateway pdb/model-gateway svc/model-gateway pvc/model-gateway-data \
    serviceaccount/model-gateway secret/model-gateway-keys secret/model-gateway-gcp-adc \
    deployment/ssh-gateway svc/ssh-gateway serviceaccount/ssh-gateway secret/ssh-gateway-token secret/ssh-gateway-host-key \
    deployment/kube-gateway pdb/kube-gateway svc/kube-gateway serviceaccount/kube-gateway secret/kube-gateway-token \
    deployment/git-gateway svc/git-gateway serviceaccount/git-gateway secret/git-gateway-admin-token \
    deployment/build-gateway svc/build-gateway svc/build-gateway-registry serviceaccount/build-gateway \
    deployment/internal-proxy svc/internal-proxy serviceaccount/internal-proxy secret/internal-proxy-auth \
    deployment/cred-provider pdb/cred-provider svc/cred-provider serviceaccount/cred-provider \
    --ignore-not-found
  kubectl --context "$CP_CONTEXT" delete \
    mutatingwebhookconfiguration/lots-worker-pod-mutator \
    clusterrole/lots-podcert-signer clusterrolebinding/lots-podcert-signer \
    clustertrustbundle/cp.podcert.lots.dev:identity:live \
    clusterrole/portal-node-reader clusterrolebinding/portal-node-reader \
    clusterrole/kube-gateway-impersonate-view clusterrolebinding/kube-gateway-impersonate-view \
    clusterrole/kube-gateway-impersonate-admin clusterrolebinding/kube-gateway-impersonate-admin \
    --ignore-not-found
  local ns_rc=0
  has_lots_agent_namespace "$CP_CONTEXT" || ns_rc=$?
  if (( ns_rc == 0 )); then
    # Colocated CP+Broker shares lots-k8s-readonly and lots-k8s-admin with lots-agent; preserve them.
    log "preserving lots-k8s-readonly and lots-k8s-admin RBAC on ${CP_CONTEXT} (shared with colocated lots-agent namespace)"
  elif (( ns_rc == 1 )); then
    kubectl --context "$CP_CONTEXT" delete --ignore-not-found \
      clusterrole/lots-k8s-readonly clusterrolebinding/lots-k8s-readonly \
      clusterrolebinding/lots-k8s-admin
  fi
  kubectl --context "$CP_CONTEXT" -n lots-sessions delete \
    role/portal-worker-manager rolebinding/portal-worker-manager \
    secret/lots-node-drain-token \
    --ignore-not-found
  kubectl --context "$CP_CONTEXT" -n lots-cp delete pvc -l app.kubernetes.io/name=portal-postgres --ignore-not-found
  kubectl --context "$CP_CONTEXT" -n lots-builders delete \
    role/build-gateway-builders rolebinding/build-gateway-builders \
    --ignore-not-found
  rm -f "$STATE_DIR/portal_endpoint"
}

install_observability_stack() {
  local with_gcp_obs="$1" domain="${2:-}"
  if [[ -n "$domain" ]] && declare -F export_control_plane_url >/dev/null; then
    export_control_plane_url "$domain"
  fi
  local obs_svc
  for obs_svc in loki mimir tempo; do
    ensure_secret_file "$STATE_DIR/secrets/s3_obs_${obs_svc}_access_key" 12
    ensure_secret_file "$STATE_DIR/secrets/s3_obs_${obs_svc}_secret_key" 24
  done

  if declare -F apply_k8s_annotated >/dev/null; then
    apply_k8s_annotated "$CP_CONTEXT" <"$ROOT/k8s/control-plane/namespace.yaml"
    apply_k8s_annotated "$CP_CONTEXT" <"$ROOT/k8s/control-plane/observability/namespaces.yaml"
  else
    kubectl --context "$CP_CONTEXT" apply -f "$ROOT/k8s/control-plane/namespace.yaml"
    kubectl --context "$CP_CONTEXT" apply -f "$ROOT/k8s/control-plane/observability/namespaces.yaml"
  fi
  for obs_svc in loki mimir tempo; do
    apply_secret_from_files "$CP_CONTEXT" grafana "seaweedfs-obs-${obs_svc}" \
      "access_key=$STATE_DIR/secrets/s3_obs_${obs_svc}_access_key" \
      "secret_key=$STATE_DIR/secrets/s3_obs_${obs_svc}_secret_key"
  done
  sync_seaweedfs_config

  log "restarting SeaweedFS and provisioning observability buckets (obs-loki, obs-mimir, obs-tempo)"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart statefulset/seaweedfs >/dev/null
  wait_seaweedfs_ready
  local obs_bucket
  for obs_bucket in obs-loki obs-mimir obs-tempo; do
    create_seaweedfs_bucket "$obs_bucket"
  done

  local GRAFANA_ROOT_URL="http://localhost:3000/grafana/"
  if [[ -n "$domain" ]]; then
    GRAFANA_ROOT_URL="https://${domain}/grafana/"
  fi
  export LOKI_IMAGE MIMIR_IMAGE TEMPO_IMAGE GRAFANA_IMAGE OTEL_COLLECTOR_IMAGE GRAFANA_ROOT_URL OBS_RETENTION
  local obs_dep
  for obs_dep in mimir tempo; do
    if kubectl --context "$CP_CONTEXT" -n grafana get "deployment/${obs_dep}" >/dev/null 2>&1; then
      log "removing legacy emptyDir deployment/${obs_dep} before creating StatefulSet"
      kubectl --context "$CP_CONTEXT" -n grafana delete "deployment/${obs_dep}" --cascade=foreground --wait=true --timeout=120s >/dev/null
      kubectl --context "$CP_CONTEXT" -n grafana wait --for=delete pod -l "app.kubernetes.io/name=${obs_dep}" --timeout=120s >/dev/null 2>&1 || true
    fi
  done
  render "k8s/control-plane/observability" LOKI_IMAGE MIMIR_IMAGE TEMPO_IMAGE GRAFANA_IMAGE OTEL_COLLECTOR_IMAGE GRAFANA_ROOT_URL OBS_RETENTION |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi

  if (( with_gcp_obs )); then
    log "enabling additive GCP OTLP copy to telemetry.googleapis.com:443 (same otelcol-contrib image; local LGTM stays primary)"
    export PROJECT_ID
    render "k8s/control-plane/observability-gcp" PROJECT_ID |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
    if [[ -n "$OTEL_GCP_SA_EMAIL" ]]; then
      kubectl --context "$CP_CONTEXT" -n otel-system annotate serviceaccount otel-collector \
        "iam.gke.io/gcp-service-account=${OTEL_GCP_SA_EMAIL}" --overwrite
    fi
    if [[ -n "$GCP_CREDENTIALS_FILE" ]]; then
      log "mounting GCP_CREDENTIALS_FILE into otel-collector for additive GCP OTLP copy"
      ensure_gcp_adc_secret otel-system
      kubectl --context "$CP_CONTEXT" -n otel-system patch deployment otel-collector \
        --type strategic --patch-file "$cp_patches/otel-collector-gcp-adc.yaml"
    fi
  else
    kubectl --context "$CP_CONTEXT" -n otel-system delete networkpolicy otel-collector-gcp-egress --ignore-not-found >/dev/null
  fi

  if kubectl --context "$CP_CONTEXT" -n lots-cp get deployment model-gateway >/dev/null 2>&1; then
    patch_model_gateway_otlp "http://otel-collector.otel-system.svc.cluster.local:4318"
  fi
  if kubectl --context "$CP_CONTEXT" -n lots-broker-gateway get deployment broker-gateway >/dev/null 2>&1; then
    patch_broker_gateway_otlp "$CP_CONTEXT" "http://otel-collector.otel-system.svc.cluster.local:4318"
  fi

  log "waiting for Loki, Mimir, Tempo, Grafana (grafana), and OTel Collector (otel-system / otel-logs)"
  kubectl --context "$CP_CONTEXT" -n grafana rollout restart \
    statefulset/loki statefulset/mimir statefulset/tempo deployment/grafana >/dev/null
  kubectl --context "$CP_CONTEXT" -n otel-system rollout restart deployment/otel-collector >/dev/null
  kubectl --context "$CP_CONTEXT" -n grafana rollout status statefulset/loki --timeout=180s
  kubectl --context "$CP_CONTEXT" -n grafana rollout status statefulset/mimir --timeout=180s
  kubectl --context "$CP_CONTEXT" -n grafana rollout status statefulset/tempo --timeout=180s
  kubectl --context "$CP_CONTEXT" -n grafana rollout status deployment/grafana --timeout=180s
  kubectl --context "$CP_CONTEXT" -n otel-system rollout status deployment/otel-collector --timeout=180s
  if kubectl --context "$CP_CONTEXT" -n otel-logs get daemonset otel-collector-logs >/dev/null 2>&1; then
    kubectl --context "$CP_CONTEXT" -n otel-logs rollout status daemonset/otel-collector-logs --timeout=180s
  fi
}

cmd_install_observability() {
  need_cmd kubectl
  need_cmd openssl
  need_cmd python3
  local with_gcp_obs=0
  while (( $# > 0 )); do
    case "$1" in
      --with-gcp-observability) with_gcp_obs=1 ;;
      *) die "unknown flag for install-observability: $1" ;;
    esac
    shift
  done
  validate_observability_settings "$with_gcp_obs"
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (kubectl context for the control-plane cluster)"
  if (( with_gcp_obs )); then
    resolve_cp_project_id
  fi
  ensure_state_dir

  local domain=""
  if [[ -n "$PORTAL_DOMAIN" ]]; then
    domain="$(validate_ingress_value domain "$PORTAL_DOMAIN")"
  elif [[ -f "$STATE_DIR/portal_endpoint" ]]; then
    local saved_ep
    saved_ep="$(tr -d '[:space:]' <"$STATE_DIR/portal_endpoint")"
    if [[ "$saved_ep" == https://* ]]; then
      domain="${saved_ep#https://}"
      domain="${domain%%/*}"
    fi
  fi

  install_observability_stack "$with_gcp_obs" "$domain"
  if kubectl --context "$CP_CONTEXT" -n lots-cp get configmap portal-settings >/dev/null 2>&1; then
    kubectl --context "$CP_CONTEXT" -n lots-cp patch configmap portal-settings \
      --type merge --patch-file "$cp_patches/portal-settings-observability.yaml"
    kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart deployment/portal >/dev/null 2>&1 || true
  fi
}

cmd_uninstall_observability() {
  need_cmd kubectl
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT"
  log "removing observability stack (grafana, otel-system, otel-logs) from ${CP_CONTEXT}"
  kubectl --context "$CP_CONTEXT" -n grafana delete \
    statefulset/loki statefulset/mimir statefulset/tempo deployment/mimir deployment/tempo deployment/grafana \
    svc/loki svc/mimir svc/tempo svc/grafana \
    configmap/loki-config configmap/mimir-config configmap/tempo-config \
    configmap/grafana-provisioning configmap/grafana-dashboards configmap/grafana-alerting \
    secret/seaweedfs-obs-loki secret/seaweedfs-obs-mimir secret/seaweedfs-obs-tempo \
    networkpolicy/default-deny networkpolicy/loki-control-plane \
    networkpolicy/mimir-control-plane networkpolicy/tempo-control-plane \
    networkpolicy/grafana-control-plane \
    --ignore-not-found
  kubectl --context "$CP_CONTEXT" -n otel-system delete \
    deployment/otel-collector svc/otel-collector serviceaccount/otel-collector \
    configmap/otel-collector-config configmap/otel-collector-gcp \
    secret/model-gateway-gcp-adc \
    networkpolicy/default-deny networkpolicy/observability-oss-control-plane \
    networkpolicy/otel-collector-gcp-egress \
    --ignore-not-found
  kubectl --context "$CP_CONTEXT" -n otel-logs delete \
    daemonset/otel-collector-logs configmap/otel-collector-logs-config serviceaccount/otel-collector-logs \
    networkpolicy/default-deny networkpolicy/otel-collector-logs \
    --ignore-not-found
  kubectl --context "$CP_CONTEXT" delete \
    clusterrole/lots-otel-collector-scrape clusterrolebinding/lots-otel-collector-scrape \
    --ignore-not-found
  kubectl --context "$CP_CONTEXT" -n grafana delete pvc \
    -l 'app.kubernetes.io/name in (loki,mimir,tempo,grafana)' --ignore-not-found
  delete_lots_owned_namespace "$CP_CONTEXT" lots-logs --wait=false
}

cmd_install_ingress() {
  need_cmd kubectl
  need_cmd openssl
  need_cmd python3
  local ingress_external_ip=""
  while (( $# > 0 )); do
    case "$1" in
      --ingress-external-ip)
        shift
        ingress_external_ip="$(validate_ip_address "--ingress-external-ip" "${1:-}")"
        ;;
      --ingress-external-ip=*)
        ingress_external_ip="$(validate_ip_address "--ingress-external-ip" "${1#*=}")"
        ;;
      *) die "unknown flag for install-ingress: $1" ;;
    esac
    shift || true
  done
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (kubectl context for the control-plane cluster)"
  ensure_state_dir

  local ingress_domain="" oidc_client_id="" oidc_client_secret="" oidc_issuer_url=""
  local allowed_emails="" allowed_domains="" admin_emails=""
  resolve_and_validate_ingress_config

  if [[ -z "$oidc_issuer_url" ]]; then
    local ingress_cm_json="" live_ingress_oidc_issuer="" _ing_k="" _ing_v="" _ing_tmp=""
    ingress_cm_json="$(get_portal_settings_cm_json "$CP_CONTEXT")"
    if [[ -n "$ingress_cm_json" ]]; then
      _ing_tmp="$(umask 077 && mktemp)" || die "unable to create temp file while parsing portal-settings"
      chmod 0600 "$_ing_tmp"
      if ! printf '%s' "$ingress_cm_json" | python3 -c 'import json, sys
def no_dup(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            sys.exit(1)
        out[k] = v
    return out
def no_const(_):
    sys.exit(1)
doc = json.load(sys.stdin, object_pairs_hook=no_dup, parse_constant=no_const)
if not isinstance(doc, dict):
    sys.exit(1)
d = doc.get("data")
if d is None:
    d = {}
if not isinstance(d, dict):
    sys.exit(1)
if "OIDC_ISSUER_URL" in d and d["OIDC_ISSUER_URL"] is not None:
    v = d["OIDC_ISSUER_URL"]
    if not isinstance(v, str) or "\0" in v:
        sys.exit(1)
    if v:
        sys.stdout.write(f"OIDC_ISSUER_URL\0{v}\0")' >"$_ing_tmp"; then
        rm -f "$_ing_tmp"
        die "failed to parse ConfigMap/portal-settings JSON on ${CP_CONTEXT}"
      fi
      while IFS= read -r -d '' _ing_k && IFS= read -r -d '' _ing_v; do
        if [[ "$_ing_k" == "OIDC_ISSUER_URL" ]]; then
          live_ingress_oidc_issuer="$_ing_v"
        fi
      done <"$_ing_tmp"
      rm -f "$_ing_tmp"
    fi
    if [[ -n "$live_ingress_oidc_issuer" ]]; then
      if ! oidc_issuer_url="$(validate_ingress_value issuer-url "$live_ingress_oidc_issuer")"; then
        die "live portal-settings OIDC_ISSUER_URL is invalid; set OIDC_ISSUER_URL explicitly to override"
      fi
    fi
  fi

  if [[ -n "$ingress_domain" ]] && declare -F export_control_plane_url >/dev/null; then
    export_control_plane_url "$ingress_domain"
  fi
  if declare -F apply_k8s_annotated >/dev/null; then
    apply_k8s_annotated "$CP_CONTEXT" <"$ROOT/k8s/control-plane/namespace.yaml"
  else
    kubectl --context "$CP_CONTEXT" apply -f "$ROOT/k8s/control-plane/namespace.yaml"
  fi
  apply_ingress_secrets_and_config "$ingress_domain" "$oidc_client_id" "$oidc_client_secret" "$oidc_issuer_url"
  deploy_control_plane_ingress "$ingress_domain" "$ingress_external_ip"
  printf 'https://%s\n' "$ingress_domain" >"$STATE_DIR/portal_endpoint"

  if kubectl --context "$CP_CONTEXT" -n lots-cp get configmap portal-settings >/dev/null 2>&1; then
    local effective_app_domain="" effective_broker_domain="" effective_oidc_issuer=""
    effective_app_domain="$(resolve_effective_app_domain "$ingress_domain")"
    effective_broker_domain="$(resolve_effective_broker_domain "$ingress_domain")"
    effective_oidc_issuer="${oidc_issuer_url:-https://accounts.google.com}"
    patch_from_template "$CP_CONTEXT" lots-cp configmap/portal-settings merge \
      "$cp_patches/portal-settings-ingress.yaml.tmpl" \
      "OIDC_CLIENT_ID=${oidc_client_id}" \
      "OIDC_ISSUER_URL=${effective_oidc_issuer}" \
      "OAUTH_ALLOWED_EMAILS=${allowed_emails}" \
      "OAUTH_ALLOWED_DOMAINS=${allowed_domains}" \
      "ADMIN_EMAILS=${admin_emails}" \
      "PORTAL_DOMAIN=${ingress_domain}" \
      "BROKER_DOMAIN=${effective_broker_domain}"
    if [[ -n "$effective_app_domain" ]]; then
      local app_domain_patch=""
      app_domain_patch="$(python3 -c 'import json, sys; print(json.dumps({"data": {"APP_DOMAIN": sys.argv[1]}}, separators=(",", ":")))' "$effective_app_domain")"
      kubectl --context "$CP_CONTEXT" -n lots-cp patch configmap portal-settings \
        --type merge --patch "$app_domain_patch"
    fi
    kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart deployment/portal >/dev/null 2>&1 || true
  fi
}

cmd_uninstall_ingress() {
  need_cmd kubectl
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT"
  log "removing Caddy and oauth2-proxy ingress from ${CP_CONTEXT}"
  kubectl --context "$CP_CONTEXT" -n lots-cp delete \
    statefulset/caddy svc/caddy configmap/caddy-config serviceaccount/caddy \
    deployment/oauth2-proxy svc/oauth2-proxy configmap/oauth2-proxy-config \
    secret/oauth2-proxy-creds secret/caddy-cloudflare-dns secret/caddy-broker-tls serviceaccount/oauth2-proxy \
    networkpolicy/caddy-ingress networkpolicy/oauth2-proxy-ingress \
    --ignore-not-found
  kubectl --context "$CP_CONTEXT" -n lots-cp delete pvc -l app.kubernetes.io/name=caddy --ignore-not-found
}

# check_cp_node_ownership_advisory runs non-blocking Control Plane preflight
# checks (ADR-021 § 1): warns on missing default StorageClass (both GA and beta
# annotations), missing lots.dev/ingress=true node label when
# --ingress-external-ip is set, and non-Lots LoadBalancer/externalIPs Services
# claiming ports 80, 443, or 2222 on the target IP, without blocking unrelated
# foreign namespaces.
check_cp_node_ownership_advisory() {
  local ctx="$1" ingress_external_ip="${2:-}"
  local sc_json="" svc_json="" ingress_nodes="" msg=""

  sc_json="$(kubectl --context "$ctx" get storageclass -o json 2>/dev/null || true)"
  if [[ -n "$sc_json" ]]; then
    local has_default=""
    has_default="$(python3 -c '
import json, sys
try:
    items = json.load(sys.stdin).get("items") or []
except Exception:
    sys.exit(0)
for sc in items:
    ann = ((sc.get("metadata") or {}).get("annotations")) or {}
    if ann.get("storageclass.kubernetes.io/is-default-class") == "true" or \
       ann.get("storageclass.beta.kubernetes.io/is-default-class") == "true":
        print("yes")
        sys.exit(0)
print("no")
' <<<"$sc_json" 2>/dev/null || true)"
    if [[ "$has_default" == "no" ]]; then
      warn "advisory: cluster ${ctx} has no default StorageClass (checked storageclass.kubernetes.io/is-default-class and storageclass.beta.kubernetes.io/is-default-class); Lots PVCs may remain Pending"
    fi
  fi

  if [[ -n "$ingress_external_ip" ]]; then
    ingress_nodes="$(kubectl --context "$ctx" get nodes -l lots.dev/ingress=true -o name 2>/dev/null || true)"
    if [[ -z "$ingress_nodes" ]]; then
      warn "advisory: --ingress-external-ip ${ingress_external_ip} is set on ${ctx}, but no node has label lots.dev/ingress=true (label target node: kubectl --context ${ctx} label node <node> lots.dev/ingress=true)"
    fi
  fi

  svc_json="$(kubectl --context "$ctx" get svc -A -o json 2>/dev/null || true)"
  if [[ -n "$svc_json" ]]; then
    while IFS= read -r msg; do
      [[ -n "$msg" ]] && warn "$msg"
    done < <(python3 -c '
import json, sys
target_ip = sys.argv[1]
lots_ns = {
    "lots-cp", "lots-builders", "grafana", "otel-system", "otel-logs",
    "lots-agent", "lots-broker-gateway", "lots-taskd", "lots-sessions",
    "lots", "lots-logs",
}
target_ports = {80, 443, 2222}
try:
    items = json.load(sys.stdin).get("items") or []
except Exception:
    sys.exit(0)
safe = lambda s: "".join(ch for ch in str(s) if ord(ch) >= 0x20 and not (0x7f <= ord(ch) <= 0x9f))
for svc in items:
    meta = svc.get("metadata") or {}
    ns = meta.get("namespace") or ""
    name = meta.get("name") or ""
    if ns in lots_ns:
        continue
    spec = svc.get("spec") or {}
    svc_type = spec.get("type") or ""
    ext_ips = list(spec.get("externalIPs") or [])
    if svc_type != "LoadBalancer" and not ext_ips:
        continue
    ports = sorted({int(p["port"]) for p in (spec.get("ports") or []) if isinstance(p.get("port"), int) and int(p["port"]) in target_ports})
    if not ports:
        continue
    lb_ips = []
    if spec.get("loadBalancerIP"):
        lb_ips.append(str(spec["loadBalancerIP"]))
    for ing in (((svc.get("status") or {}).get("loadBalancer") or {}).get("ingress") or []):
        if ing.get("ip"):
            lb_ips.append(str(ing["ip"]))
    claimed_ips = set(ext_ips) | set(lb_ips)
    if target_ip and target_ip not in claimed_ips:
        continue
    port_list = ",".join(str(p) for p in ports)
    ip_note = f" on IP {safe(target_ip)}" if target_ip else ""
    kind = svc_type or "externalIPs"
    print(f"advisory: non-Lots Service {safe(ns)}/{safe(name)} ({safe(kind)}) claims port(s) {port_list}{ip_note}; ensure it does not conflict with Lots ingress/SSH")
' "$ingress_external_ip" <<<"$svc_json" 2>/dev/null || true)
  fi
  return 0
}

cmd_install_control_plane() {
  need_cmd kubectl
  need_cmd openssl
  need_cmd python3
  local with_obs=1 with_gcp_obs=0 with_ingress=1 ingress_external_ip="" allow_no_gcp_credentials=0
  local cp_kube_access="${KUBE_ACCESS_CP_MODE:-admin}"
  local install_session_addons="${INSTALL_SESSION_ADDONS:-1}" skip_session_seed=0
  while (( $# > 0 )); do
    case "$1" in
      --with-observability) with_obs=1 ;;
      --with-gcp-observability) with_gcp_obs=1 ;;
      --with-ingress) with_ingress=1 ;;
      --allow-no-gcp-credentials) allow_no_gcp_credentials=1 ;;
      --no-addons) install_session_addons=0 ;;
      --skip-session-seed) skip_session_seed=1 ;;
      --ingress-external-ip)
        shift
        ingress_external_ip="$(validate_ip_address "--ingress-external-ip" "${1:-}")"
        ;;
      --ingress-external-ip=*)
        ingress_external_ip="$(validate_ip_address "--ingress-external-ip" "${1#*=}")"
        ;;
      --with-cp-kube-access)
        shift
        cp_kube_access="${1:-}"
        ;;
      --with-cp-kube-access=*)
        cp_kube_access="${1#*=}"
        ;;
      -h|--help) usage; return 0 ;;
      *) die "unknown flag for install-cp: $1" ;;
    esac
    shift || true
  done
  case "$install_session_addons" in
    0|1) ;;
    *) die "invalid INSTALL_SESSION_ADDONS='${install_session_addons}' (must be 0 or 1)" ;;
  esac
  case "$cp_kube_access" in
    disabled|view|admin) ;;
    *) die "invalid --with-cp-kube-access '${cp_kube_access}': must be disabled, view, or admin" ;;
  esac
  if (( with_gcp_obs )); then
    with_obs=1
  fi
  if (( with_obs )); then
    validate_observability_settings "$with_gcp_obs"
  fi
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (kubectl context for the control-plane cluster)"
  resolve_cp_project_id
  local _gcp_creds_preflight_done=0
  validate_gcp_credentials_preflight "$allow_no_gcp_credentials"
  _gcp_creds_preflight_done=1
  ensure_state_dir
  load_images_env
  [[ -n "${PORTAL_IMAGE:-}" && -n "${MODEL_GATEWAY_IMAGE:-}" && -n "${SSH_GATEWAY_IMAGE:-}" && -n "${KUBE_GATEWAY_IMAGE:-}" && -n "${GIT_GATEWAY_IMAGE:-}" && -n "${BUILD_GATEWAY_IMAGE:-}" && -n "${INTERNAL_PROXY_IMAGE:-}" && -n "${CRED_PROVIDER_IMAGE:-}" && -n "${LOTS_UPDATER_IMAGE:-}" ]] ||
    die "run 'scripts/platform.sh build' first (or provide images.env / export PORTAL_IMAGE, MODEL_GATEWAY_IMAGE, SSH_GATEWAY_IMAGE, KUBE_GATEWAY_IMAGE, GIT_GATEWAY_IMAGE, BUILD_GATEWAY_IMAGE, INTERNAL_PROXY_IMAGE, CRED_PROVIDER_IMAGE, LOTS_UPDATER_IMAGE)"

  local ingress_domain="" oidc_client_id="" oidc_client_secret="" oidc_issuer_url=""
  local allowed_emails="" allowed_domains="" admin_emails=""
  if (( with_ingress )); then
    resolve_and_validate_ingress_config
  else
    resolve_portal_auth_config
  fi
  local OIDC_ISSUER_URL="${oidc_issuer_url:-${OIDC_ISSUER_URL:-}}"
  if [[ -n "${ingress_domain:-${PORTAL_DOMAIN:-}}" ]] && declare -F export_control_plane_url >/dev/null; then
    export_control_plane_url "${ingress_domain:-${PORTAL_DOMAIN:-}}"
  fi

  if declare -F check_cp_node_ownership_advisory >/dev/null; then
    check_cp_node_ownership_advisory "$CP_CONTEXT" "$ingress_external_ip"
  fi

  install_cp_podcert_signer "$CP_CONTEXT"
  ensure_registry_credentials "$CP_CONTEXT"

  local seaweedfs_broker_domain=""
  if declare -F resolve_effective_broker_domain >/dev/null; then
    seaweedfs_broker_domain="$(resolve_effective_broker_domain "$ingress_domain")"
  fi
  cmd_install_seaweedfs "$seaweedfs_broker_domain" "$ingress_external_ip"
  if declare -F stage_cp_microvm_assets >/dev/null; then
    stage_cp_microvm_assets
  fi
  install_portal_stack "$with_obs" \
    "$ingress_domain" "$oidc_client_id" "$allowed_emails" "$allowed_domains" "$admin_emails" \
    "" "" "" "" "" "" "" "" "$ingress_external_ip" "$cp_kube_access" "$allow_no_gcp_credentials"

  if (( with_obs )); then
    install_observability_stack "$with_gcp_obs" "${ingress_domain}"
  elif [[ -n "$OTLP_UPSTREAM_ENDPOINT" ]]; then
    patch_model_gateway_otlp "$OTLP_UPSTREAM_ENDPOINT"
  fi

  export ZOT_IMAGE
  render "k8s/control-plane/registry" ZOT_IMAGE |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$CP_CONTEXT"; else kubectl --context "$CP_CONTEXT" apply -f -; fi
  if (( with_ingress )); then
    apply_ingress_secrets_and_config "$ingress_domain" "$oidc_client_id" "$oidc_client_secret" "$oidc_issuer_url"
    deploy_control_plane_ingress "$ingress_domain" "$ingress_external_ip"
  fi

  log "waiting for model-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/model-gateway --timeout=180s

  update_portal_gateway_urls
  log "restarting portal so updated portal-settings take effect"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart deployment/portal
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/portal --timeout=120s
  log "waiting for ssh-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/ssh-gateway --timeout=120s
  log "waiting for kube-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/kube-gateway --timeout=120s
  log "waiting for git-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/git-gateway --timeout=120s
  log "waiting for build-gateway"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/build-gateway --timeout=120s
  log "restarting internal-proxy so updated internal-proxy-settings take effect"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart deployment/internal-proxy
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/internal-proxy --timeout=120s
  wait_cred_provider_if_podcert_ready "$CP_CONTEXT"
  log "waiting for lots-updater"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/lots-updater --timeout=120s
  if declare -F record_lots_updater_installed_commit >/dev/null; then
    record_lots_updater_installed_commit "$CP_CONTEXT"
  fi
  if (( ! skip_session_seed )) &&
    declare -F cmd_install_session_image >/dev/null &&
    declare -F is_in_cluster_zot_registry >/dev/null &&
    declare -F resolve_session_image_registry >/dev/null; then
    local cp_session_reg=""
    cp_session_reg="$(resolve_session_image_registry)"
    if is_in_cluster_zot_registry "$cp_session_reg"; then
      log "waiting for zot"
      kubectl --context "$CP_CONTEXT" -n lots-cp rollout status statefulset/zot --timeout=180s
      local -a seed_args=(
        --context "$CP_CONTEXT"
        --tag "${SESSION_IMAGE_TAG:-v10}"
        --skip-if-exists
        --best-effort-addons
      )
      if [[ "$install_session_addons" == "0" ]]; then
        seed_args+=(--no-addons)
      fi
      log "seeding in-cluster CP Zot golden session image(s) (idempotent)"
      cmd_install_session_image "${seed_args[@]}"
    fi
  fi

  local portal_ep="" caddy_ep="" ssh_ep="" resolved_broker_domain=""
  ssh_ep="$(resolve_svc_endpoint "$CP_CONTEXT" lots-cp ssh-gateway 2222 || true)"
  if (( with_ingress )); then
    caddy_ep="$(resolve_svc_endpoint "$CP_CONTEXT" lots-cp caddy 443 || true)"
    resolved_broker_domain="$(resolve_effective_broker_domain "$ingress_domain")"
    printf 'https://%s\n' "$ingress_domain" >"$STATE_DIR/portal_endpoint"
    local grafana_line="" allowlist_note="admins only (manage in Admin -> Access)"
    if (( with_obs )); then
      grafana_line=$'\n'"  Grafana (admin):  https://${ingress_domain}/grafana/"
    fi
    if [[ -n "$allowed_emails" || -n "$allowed_domains" ]]; then
      allowlist_note="${allowed_emails:+emails=${allowed_emails} }${allowed_domains:+domains=${allowed_domains}}"
    fi
    cat <<EOF

Control plane installed in context: ${CP_CONTEXT}
  Portal HTTPS URL: https://${ingress_domain}${grafana_line}
  Broker mTLS URL:  https://${resolved_broker_domain} (DNS-only, TLS 1.3 mTLS)
  Caddy ingress:    ${caddy_ep:-pending}
  SSH Gateway:      ${ssh_ep:-pending} (ssh -p 2222 <session>@${ingress_domain})
  Bootstrap admins: ${admin_emails}
  Seed allowlist:   ${allowlist_note}

Next: adopt broker clusters from Portal Admin -> Clusters (or attach manually via scripts/platform.sh install-broker).
EOF
  else
    portal_ep="$(resolve_svc_endpoint "$CP_CONTEXT" lots-cp portal 80 || true)"
    if [[ -n "$portal_ep" ]]; then
      printf '%s\n' "$portal_ep" >"$STATE_DIR/portal_endpoint"
    fi
    cat <<EOF

Control plane installed in context: ${CP_CONTEXT}
  Portal UI:        ${portal_ep:+http://${portal_ep} (or }kubectl --context ${CP_CONTEXT} -n lots-cp port-forward svc/portal 8080:80${portal_ep:+)}
  SSH Gateway:      ${ssh_ep:-pending}
  Bootstrap admins: ${admin_emails}

Next: adopt broker clusters from Portal Admin -> Clusters (or attach manually via scripts/platform.sh install-broker).
EOF
  fi
}

write_broker_bundle() {
  local bdir="$1" bid="$2" out_path="$3"
  python3 "$py_brokers" export-bundle "$bdir" "$bid" "$out_path"
}

harden_substrate_egress_envoy() {
  log "hardening Substrate ate-system/atenet-egress Envoy isolation config"
  local cm_json patched_cm effective_cm cm_changed=0 envoy_sha256 dep_json current_sha256 patch_json
  cm_json="$(kubectl --context "$BROKER_CONTEXT" -n ate-system get cm atenet-egress -o json)"
  patched_cm="$(
    printf '%s\n' "$cm_json" |
      python3 "$py_k8s" harden-atenet-egress-envoy -
  )"
  effective_cm="$cm_json"
  if [[ -n "$patched_cm" ]]; then
    cm_changed=1
    effective_cm="$patched_cm"
    printf '%s\n' "$patched_cm" | kubectl --context "$BROKER_CONTEXT" apply -f -
  fi
  envoy_sha256="$(
    printf '%s\n' "$effective_cm" |
      python3 -c 'import hashlib, json, sys
raw = (json.load(sys.stdin).get("data") or {}).get("envoy.yaml")
if not isinstance(raw, str) or not raw:
    raise SystemExit("atenet-egress ConfigMap missing envoy.yaml")
print(hashlib.sha256(raw.encode("utf-8")).hexdigest())'
  )"
  dep_json="$(kubectl --context "$BROKER_CONTEXT" -n ate-system get deployment/atenet-egress -o json)"
  current_sha256="$(
    printf '%s\n' "$dep_json" |
      python3 -c 'import json, sys
dep = json.load(sys.stdin)
ann = (((dep.get("spec") or {}).get("template") or {}).get("metadata") or {}).get("annotations") or {}
print(ann.get("lots.dev/egress-envoy-sha256", ""))'
  )"
  if (( cm_changed )) || [[ "$current_sha256" != "$envoy_sha256" ]]; then
    patch_json="$(
      python3 -c 'from datetime import datetime, timezone
import json, sys
restarted_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
ann = {"kubectl.kubernetes.io/restartedAt": restarted_at, "lots.dev/egress-envoy-sha256": sys.argv[1]}
print(json.dumps({"spec": {"template": {"metadata": {"annotations": ann}}}}, separators=(",", ":")))' "$envoy_sha256"
    )"
    kubectl --context "$BROKER_CONTEXT" -n ate-system patch deployment/atenet-egress \
      --type merge -p "$patch_json" >/dev/null
    log "hardened atenet-egress Envoy config and triggered rollout (cmChanged=${cm_changed}, sha256=${envoy_sha256})"
  else
    log "Substrate ate-system/atenet-egress Envoy config and Deployment digest are already hardened (sha256=${envoy_sha256})"
  fi
  kubectl --context "$BROKER_CONTEXT" -n ate-system rollout status deployment/atenet-egress --timeout=120s
}

bridge_substrate_otel_to_control_plane() {
  local target_url="${1:-}"
  [[ "$target_url" =~ ^https?://[A-Za-z0-9._:@/-]+$ ]] || die "invalid OTel collector target URL: ${target_url}"
  log "bridging Substrate otel-system collector -> ${target_url}"
  local patched_cm
  patched_cm="$(
    kubectl --context "$BROKER_CONTEXT" -n otel-system get cm opentelemetry-collector-config -o json |
      python3 "$py_k8s" substrate-otel-bridge - "$target_url"
  )"
  if [[ -z "$patched_cm" ]]; then
    log "Substrate otel-system collector is already bridged to ${target_url}"
    return 0
  fi
  printf '%s\n' "$patched_cm" | kubectl --context "$BROKER_CONTEXT" apply -f -
  kubectl --context "$BROKER_CONTEXT" -n otel-system rollout restart deployment/opentelemetry-collector
  kubectl --context "$BROKER_CONTEXT" -n otel-system rollout status deployment/opentelemetry-collector --timeout=120s
}

maybe_bridge_substrate_otel() {
  local colocated="$1"
  if ! kubectl --context "$BROKER_CONTEXT" -n otel-system get cm opentelemetry-collector-config >/dev/null 2>&1; then
    return 0
  fi
  if (( colocated )) &&
    kubectl --context "$CP_CONTEXT" -n otel-system get svc otel-collector >/dev/null 2>&1; then
    bridge_substrate_otel_to_control_plane "http://otel-collector.otel-system.svc.cluster.local:4318"
  elif (( ! colocated )) &&
    kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway get svc broker-gateway-sandbox >/dev/null 2>&1; then
    bridge_substrate_otel_to_control_plane "http://broker-gateway-sandbox.lots-broker-gateway.svc.cluster.local:4318"
  fi
}

ensure_workload_toleration() {
  local ctx="$1" ns="$2" resource="$3" key="$4" op="$5" effect="$6" val="${7:-}"
  local obj_json="" patch_json=""
  obj_json="$(kubectl --context "$ctx" -n "$ns" get "$resource" -o json 2>/dev/null || true)"
  [[ -n "$obj_json" ]] || return 0
  local -a args=(ensure-toleration - "$key" "$op" "$effect")
  if [[ "$op" == "Equal" ]]; then
    args+=("$val")
  fi
  patch_json="$(python3 "$py_k8s" "${args[@]}" <<<"$obj_json")"
  if [[ -n "$patch_json" ]]; then
    kubectl --context "$ctx" -n "$ns" patch "$resource" --type=json -p "$patch_json" >/dev/null
  fi
}

patch_substrate_tolerations() {
  local ctx="$1"
  local w
  for w in deployment/ate-api-server deployment/ate-controller deployment/ate-idp-server deployment/atenet-egress deployment/atenet-router; do
    ensure_workload_toleration "$ctx" ate-system "$w" "node-role.kubernetes.io/control-plane" "Exists" "NoSchedule"
  done
  ensure_workload_toleration "$ctx" podcertificate-controller-system deployment/podcertificate-controller "node-role.kubernetes.io/control-plane" "Exists" "NoSchedule"
  ensure_workload_toleration "$ctx" otel-system deployment/opentelemetry-collector "node-role.kubernetes.io/control-plane" "Exists" "NoSchedule"
  ensure_workload_toleration "$ctx" ate-system daemonset/atelet "lots.dev/sandbox" "Equal" "NoSchedule" "microvm"
}

cmd_install_substrate() {
  need_cmd kubectl
  need_cmd openssl
  need_cmd python3
  need_cmd git
  need_cmd go
  local bid="${1:-}" remote_broker=0 broker_db_id=""
  validate_broker_id "$bid" "install-substrate"
  broker_db_id="$(sanitize_broker_db_id "$bid")"
  shift
  while (( $# > 0 )); do
    case "$1" in
      --remote) remote_broker=1 ;;
      *) die "unknown flag for install-substrate: $1" ;;
    esac
    shift || true
  done
  if (( ! remote_broker )); then
    [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (control-plane kubectl context)"
  fi
  [[ -n "$BROKER_CONTEXT" ]] || die "set BROKER_CONTEXT (sandbox-broker kubectl context)"

  local colocated=0
  if (( ! remote_broker )) && [[ -n "$CP_CONTEXT" && "$CP_CONTEXT" == "$BROKER_CONTEXT" ]]; then
    colocated=1
  fi
  ensure_state_dir
  if [[ -z "${LOTS_CRI_CRED_PROVIDER_IMAGE:-}" ]]; then
    load_images_env
  fi
  [[ -n "${LOTS_CRI_CRED_PROVIDER_IMAGE:-}" ]] ||
    die "run 'scripts/platform.sh build' first (or export LOTS_CRI_CRED_PROVIDER_IMAGE)"
  export LOTS_CRI_CRED_PROVIDER_IMAGE

  local bdir="$STATE_DIR/brokers/$bid"
  mkdir -p "$bdir"
  chmod 700 "$bdir"
  printf '%s\n' "$BROKER_CONTEXT" >"$bdir/context"

  if [[ -n "${WORKER_REPLICAS:-}" ]]; then
    [[ "$WORKER_REPLICAS" =~ ^[0-9]+$ ]] || die "WORKER_REPLICAS must be a non-negative integer: ${WORKER_REPLICAS}"
  fi
  [[ -n "$ATEWORKER_MICROVM_IMAGE" ]] || die "ATEWORKER_MICROVM_IMAGE must not be empty"
  log "configuring microVM-only Substrate on ${BROKER_CONTEXT} (replicas=${WORKER_REPLICAS:-auto}, remote=${remote_broker})"

  # ADR-014 / ADR-020 (L18): ALL brokers (remote and colocated) hold ZERO
  # SeaweedFS S3 credentials and route S3 traffic through
  # broker-gateway-sandbox:8333 -> Portal /cp/s3/* (bucket-scoped & re-signed).
  local s3_url="http://broker-gateway-sandbox.lots-broker-gateway.svc.cluster.local:8333"
  printf 'broker-proxy\n' >"$bdir/s3_access_key"
  printf 'broker-proxy\n' >"$bdir/s3_secret_key"
  chmod 600 "$bdir/s3_access_key" "$bdir/s3_secret_key"
  if (( ! remote_broker )); then
    ensure_secret_file "$STATE_DIR/secrets/s3_assets_access_key" 12
    ensure_secret_file "$STATE_DIR/secrets/s3_assets_secret_key" 24

    log "provisioning SeaweedFS buckets snapshots-${bid} and microvm-assets on ${CP_CONTEXT}"
    sync_seaweedfs_config
    kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart statefulset/seaweedfs
    wait_seaweedfs_ready
    create_seaweedfs_bucket "snapshots-${bid}"
    create_seaweedfs_bucket "microvm-assets"
  fi

  log "installing upstream Agent Substrate ${SUBSTRATE_VERSION} via ate-setup on ${BROKER_CONTEXT}"
  local sub_src
  sub_src="$(ensure_substrate_checkout)"
  local sub_cfg="$bdir/substrate-install.yaml"
  # Always pass SANDBOX_CLASSES=gvisor to ate-setup so upstream does not attempt
  # GCS uploads for microvm; stage_microvm_assets_seaweedfs stages microVM
  # assets to SeaweedFS and applies SandboxConfig/microvm below.
  python3 "$py_k8s" render-template "$broker_substrate_dir/ate-setup.yaml.tmpl" \
    "BROKER_CONTEXT=${BROKER_CONTEXT}" \
    "SANDBOX_CLASSES=gvisor" \
    "SUBSTRATE_VERSION=${SUBSTRATE_VERSION}" \
    "BROKER_ID=${bid}" \
    "BROKER_DB_ID=${broker_db_id}" \
    "PROJECT_ID=${PROJECT_ID:-local-project}" >"$sub_cfg"

  local workload
  for workload in deployment/ate-api-server daemonset/atelet; do
    if kubectl --context "$BROKER_CONTEXT" -n ate-system get "$workload" >/dev/null 2>&1; then
      kubectl --context "$BROKER_CONTEXT" -n ate-system patch "$workload" \
        --type=strategic --patch-file "$broker_substrate_dir/s3-env-reset-patch.yaml"
    fi
  done
  if kubectl --context "$BROKER_CONTEXT" -n ate-system get daemonset/atelet >/dev/null 2>&1; then
    local atelet_reset_patch=""
    atelet_reset_patch="$(kubectl --context "$BROKER_CONTEXT" -n ate-system get daemonset/atelet -o json | python3 -c '
import json, sys
ds = json.load(sys.stdin)
containers = ds.get("spec", {}).get("template", {}).get("spec", {}).get("containers") or []
idx = next((i for i, c in enumerate(containers) if c.get("name") == "atelet"), None)
ops = []
if idx is not None:
    mounts = containers[idx].get("volumeMounts") or []
    for i, m in enumerate(mounts):
        if m.get("mountPath") == "/run/image-credential-provider/config.yaml" and m.get("subPath"):
            ops.append({"op": "replace", "path": f"/spec/template/spec/containers/{idx}/volumeMounts/{i}", "value": {
                "mountPath": "/run/image-credential-provider/config.yaml",
                "name": "image-credential-provider-config",
                "readOnly": True,
            }})
print(json.dumps(ops))
')"
    if [[ -n "$atelet_reset_patch" && "$atelet_reset_patch" != "[]" ]]; then
      kubectl --context "$BROKER_CONTEXT" -n ate-system patch daemonset/atelet --type=json -p "$atelet_reset_patch"
    fi
  fi
  if ! kubectl --context "$BROKER_CONTEXT" get crd podmonitorings.monitoring.googleapis.com >/dev/null 2>&1; then
    log "installing PodMonitoring CRD on ${BROKER_CONTEXT}"
    kubectl --context "$BROKER_CONTEXT" apply -f "${ROOT}/k8s/prereqs/podmonitoring-crd.yaml"
    kubectl --context "$BROKER_CONTEXT" wait --for=condition=Established \
      crd/podmonitorings.monitoring.googleapis.com --timeout=60s
  fi
  _sub_cp_tainted_nodes="$(kubectl --context "$BROKER_CONTEXT" get nodes -l node-role.kubernetes.io/control-plane \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .spec.taints[*]}{.key}={.effect}{","}{end}{"\n"}{end}' 2>/dev/null |
    awk '/node-role\.kubernetes\.io\/control-plane=NoSchedule/ {print $1}' || true)"
  _sub_patch_tmp="$(mktemp -d)"
  _sub_broker_ctx="$BROKER_CONTEXT"
  _cleanup_install_substrate() {
    if [[ -n "${_sub_patch_tmp:-}" ]]; then
      rm -rf "${_sub_patch_tmp}"
      _sub_patch_tmp=""
    fi
    if [[ -n "${_sub_cp_tainted_nodes:-}" ]]; then
      local n
      for n in ${_sub_cp_tainted_nodes}; do
        kubectl --context "${_sub_broker_ctx}" taint nodes "$n" node-role.kubernetes.io/control-plane:NoSchedule --overwrite >/dev/null 2>&1 || true
      done
      _sub_cp_tainted_nodes=""
    fi
  }
  trap _cleanup_install_substrate EXIT INT TERM RETURN
  local _ate_rc=0
  if [[ -n "${_sub_cp_tainted_nodes}" ]]; then
    log "temporarily relaxing control-plane taint during upstream ate-setup deploy (will restore immediately after toleration patches)"
    local n
    for n in ${_sub_cp_tainted_nodes}; do
      kubectl --context "$BROKER_CONTEXT" taint nodes "$n" node-role.kubernetes.io/control-plane- >/dev/null 2>&1 || true
    done
  fi
  if kubectl --context "$BROKER_CONTEXT" get ns ate-system >/dev/null 2>&1; then
    ensure_atelet_registry_auth "$BROKER_CONTEXT"
  fi
  (cd "$sub_src" && GOWORK=off go run ./cmd/ate-setup deploy ate-system --config "$sub_cfg") || _ate_rc=$?
  if (( _ate_rc == 0 )); then
    patch_substrate_tolerations "$BROKER_CONTEXT" || _ate_rc=$?
  fi
  if [[ -n "${_sub_cp_tainted_nodes}" ]]; then
    log "restoring node-role.kubernetes.io/control-plane:NoSchedule taint on control-plane node(s)"
    local n
    for n in ${_sub_cp_tainted_nodes}; do
      kubectl --context "$BROKER_CONTEXT" taint nodes "$n" node-role.kubernetes.io/control-plane:NoSchedule --overwrite >/dev/null
    done
    local cp_nodes_for_evict="${_sub_cp_tainted_nodes}"
    _sub_cp_tainted_nodes=""
    if (( _ate_rc == 0 )); then
      local dedicated_check=0
      dedicated_check="$(kubectl --context "$BROKER_CONTEXT" get nodes -l lots.dev/sandbox=microvm -o name 2>/dev/null | grep -c '^node/' || true)"
      if (( dedicated_check > 0 )); then
        for n in ${cp_nodes_for_evict}; do
          kubectl --context "$BROKER_CONTEXT" -n ate-system delete pod -l app.kubernetes.io/name=atelet --field-selector "spec.nodeName=${n}" --ignore-not-found >/dev/null 2>&1 || true
          kubectl --context "$BROKER_CONTEXT" -n ate-system delete pod -l app=atelet --field-selector "spec.nodeName=${n}" --ignore-not-found >/dev/null 2>&1 || true
        done
      fi
    fi
  fi
  if (( _ate_rc != 0 )); then
    _cleanup_install_substrate
    trap - EXIT INT TERM RETURN
    return "${_ate_rc}"
  fi

  local patch_tmp="${_sub_patch_tmp}"

  apply_secret_from_files "$BROKER_CONTEXT" ate-system seaweedfs-s3-creds \
    "access_key=$bdir/s3_access_key" \
    "secret_key=$bdir/s3_secret_key"

  python3 "$py_k8s" split-yaml-docs "$broker_substrate_dir/s3-patch.yaml.tmpl" "$patch_tmp" \
    "SEAWEEDFS_S3_EXTERNAL_URL=${s3_url}"
  kubectl --context "$BROKER_CONTEXT" -n ate-system patch deployment ate-api-server --patch-file "$patch_tmp/patch-0.yaml"
  kubectl --context "$BROKER_CONTEXT" -n ate-system patch daemonset/atelet --patch-file "$patch_tmp/patch-1.yaml"
  apply_substrate_otlp_reset_patch "$BROKER_CONTEXT"
  ensure_atelet_registry_auth "$BROKER_CONTEXT"
  if declare -F sync_registry_pull_secrets >/dev/null; then
    sync_registry_pull_secrets "$BROKER_CONTEXT"
  fi
  if kubectl --context "$BROKER_CONTEXT" -n ate-system get daemonset/atelet >/dev/null 2>&1; then
    local atelet_ca_reset_patch=""
    atelet_ca_reset_patch="$(kubectl --context "$BROKER_CONTEXT" -n ate-system get daemonset/atelet -o json | python3 -c '
import json, sys
ds = json.load(sys.stdin)
containers = ds.get("spec", {}).get("template", {}).get("spec", {}).get("containers") or []
idx = next((i for i, c in enumerate(containers) if c.get("name") == "atelet"), None)
ops = []
if idx is not None:
    mounts = containers[idx].get("volumeMounts") or []
    ops.extend(
        {"op": "remove", "path": f"/spec/template/spec/containers/{idx}/volumeMounts/{i}"}
        for i in range(len(mounts) - 1, -1, -1)
        if mounts[i].get("mountPath") == "/etc/ssl/lots/ca-certificates.crt"
    )
vols = ds.get("spec", {}).get("template", {}).get("spec", {}).get("volumes") or []
for i, v in enumerate(vols):
    if v.get("name") == "lots-cri-bin" and "hostPath" in v:
        ops.append({"op": "replace", "path": f"/spec/template/spec/volumes/{i}", "value": {"name": "lots-cri-bin", "emptyDir": {}}})
print(json.dumps(ops))
')"
    if [[ -n "$atelet_ca_reset_patch" && "$atelet_ca_reset_patch" != "[]" ]]; then
      kubectl --context "$BROKER_CONTEXT" -n ate-system patch daemonset/atelet --type=json -p "$atelet_ca_reset_patch"
    fi
  fi
  python3 "$py_k8s" render-template "$broker_substrate_dir/atelet-registry-patch.yaml.tmpl" \
    "LOTS_CRI_CRED_PROVIDER_IMAGE=${LOTS_CRI_CRED_PROVIDER_IMAGE}" >"$patch_tmp/atelet-registry-patch.yaml"
  kubectl --context "$BROKER_CONTEXT" -n ate-system patch daemonset/atelet --patch-file "$patch_tmp/atelet-registry-patch.yaml"
  local atelet_args_patch=""
  atelet_args_patch="$(kubectl --context "$BROKER_CONTEXT" -n ate-system get daemonset/atelet -o json | python3 -c '
import json, sys
ds = json.load(sys.stdin)
containers = ds.get("spec", {}).get("template", {}).get("spec", {}).get("containers") or []
idx = next((i for i, c in enumerate(containers) if c.get("name") == "atelet"), None)
if idx is None:
    sys.stderr.write("error: container \"atelet\" not found in daemonset/atelet\n")
    sys.exit(1)
c = containers[idx]
orig = list(c.get("args") or [])
set_flags = [
    ("--image-credential-provider-config", "/run/lots-image-credential-provider/config/config.yaml"),
    ("--image-credential-provider-bin-dir", "/run/lots-image-credential-provider/bin"),
]
set_map = dict(set_flags)
preserve_defaults = [
    ("--snapshot-upload-delay", "30s"),
    ("--snapshot-detach-delay", "1800s"),
    ("--snapshot-cache-max-bytes", "21474836480"),
]
cleaned = []
seen_set = set()
seen_preserved = set()
skip_next = False
for i, raw in enumerate(orig):
    if skip_next:
        skip_next = False
        continue
    s = str(raw)
    if s == "--localhost-registry-replacement":
        if i + 1 < len(orig) and not str(orig[i + 1]).startswith("-"):
            skip_next = True
        continue
    if s.startswith("--localhost-registry-replacement="):
        continue
    matched_set = None
    for flag in set_map:
        if s == flag:
            if i + 1 < len(orig) and not str(orig[i + 1]).startswith("-"):
                skip_next = True
            matched_set = flag
            break
        if s.startswith(flag + "="):
            matched_set = flag
            break
    if matched_set is not None:
        if matched_set not in seen_set:
            seen_set.add(matched_set)
            cleaned.append(f"{matched_set}={set_map[matched_set]}")
        continue
    for flag, _ in preserve_defaults:
        if s == flag or s.startswith(flag + "="):
            seen_preserved.add(flag)
    cleaned.append(raw)
for flag, val in set_flags:
    if flag not in seen_set:
        cleaned.append(f"{flag}={val}")
for flag, default_val in preserve_defaults:
    if flag not in seen_preserved:
        cleaned.append(f"{flag}={default_val}")
if cleaned == orig and "args" in c:
    print("[]")
else:
    op = "replace" if "args" in c and c["args"] is not None else "add"
    print(json.dumps([{"op": op, "path": f"/spec/template/spec/containers/{idx}/args", "value": cleaned}]))
')"
  if [[ -n "$atelet_args_patch" && "$atelet_args_patch" != "[]" ]]; then
    kubectl --context "$BROKER_CONTEXT" -n ate-system patch daemonset/atelet --type=json -p "$atelet_args_patch"
  fi
  kubectl --context "$BROKER_CONTEXT" -n ate-system rollout status deployment/ate-api-server --timeout=120s
  kubectl --context "$BROKER_CONTEXT" -n ate-system rollout status deployment/ate-controller --timeout=120s
  kubectl --context "$BROKER_CONTEXT" -n ate-system rollout status daemonset/atelet --timeout=120s
  if declare -F apply_k8s_annotated >/dev/null; then
    apply_k8s_annotated "$BROKER_CONTEXT" <"$broker_substrate_dir/router-network-policy.yaml"
    apply_k8s_annotated "$BROKER_CONTEXT" <"$broker_substrate_dir/egress-network-policy.yaml"
  else
    kubectl --context "$BROKER_CONTEXT" apply -f "$broker_substrate_dir/router-network-policy.yaml"
    kubectl --context "$BROKER_CONTEXT" apply -f "$broker_substrate_dir/egress-network-policy.yaml"
  fi
  harden_substrate_egress_envoy
  if (( colocated )) && kubectl --context "$CP_CONTEXT" -n lots-cp get deployment/cred-provider >/dev/null 2>&1; then
    local cred_avail=""
    cred_avail="$(kubectl --context "$CP_CONTEXT" -n lots-cp get deployment/cred-provider -o jsonpath='{.status.availableReplicas}')"
    if [[ ! "$cred_avail" =~ ^[0-9]+$ ]] || (( cred_avail < 1 )); then
      log "restarting cred-provider so a fresh pod mounts podcert volumes without backoff"
      kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart deployment/cred-provider
    fi
    log "waiting for cred-provider"
    kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/cred-provider --timeout=120s
  fi
  if (( remote_broker )); then
    log "applying SandboxConfig/microvm pointing to s3://microvm-assets via broker-gateway-sandbox:8333"
    python3 "$py_seaweedfs" render-microvm "${sub_src}/manifests/ate-install/sandboxconfig-microvm.yaml.tmpl" |
      kubectl --context "$BROKER_CONTEXT" apply -f -
  else
    stage_microvm_assets_seaweedfs "$sub_src" "$s3_url"
  fi

  if declare -F apply_k8s_annotated >/dev/null; then
    apply_k8s_annotated "$BROKER_CONTEXT" <"$ROOT/k8s/broker/namespace.yaml"
  else
    kubectl --context "$BROKER_CONTEXT" apply -f "$ROOT/k8s/broker/namespace.yaml"
  fi
  if declare -F sync_registry_pull_secrets >/dev/null; then
    sync_registry_pull_secrets "$BROKER_CONTEXT"
  fi
  if (( colocated )); then
    deploy_colocated_node_drain_sentinel "$CP_CONTEXT"
  fi
  kubectl --context "$BROKER_CONTEXT" -n lots-sessions delete ciliumnetworkpolicy/block-internal-egress --ignore-not-found >/dev/null 2>&1 || true
  if kubectl --context "$BROKER_CONTEXT" -n lots-sessions get workerpool/agents >/dev/null 2>&1; then
    log "draining legacy workerpool/agents on ${BROKER_CONTEXT}"
    kubectl --context "$BROKER_CONTEXT" -n lots-sessions scale workerpool/agents --replicas=0 >/dev/null 2>&1 || true
  fi
  kubectl --context "$BROKER_CONTEXT" -n lots-sessions delete workerpool/agents --ignore-not-found --wait=true --timeout=120s

  local dedicated_workers=0 sessions_overlay="k8s/broker/sessions" effective_worker_replicas="${WORKER_REPLICAS:-1}"
  dedicated_workers="$(kubectl --context "$BROKER_CONTEXT" get nodes -l lots.dev/sandbox=microvm -o name 2>/dev/null | grep -c '^node/' || true)"
  if (( dedicated_workers > 0 )); then
    sessions_overlay="k8s/broker/sessions/dedicated-node"
    if [[ -z "${WORKER_REPLICAS:-}" ]] || (( effective_worker_replicas < dedicated_workers )); then
      effective_worker_replicas="$dedicated_workers"
    fi
    log "detected ${dedicated_workers} dedicated microVM worker node(s); selecting ${sessions_overlay} (replicas=${effective_worker_replicas})"
  fi
  log "deploying microVM WorkerPool (replicas=${effective_worker_replicas}, image=${ATEWORKER_MICROVM_IMAGE}) on ${BROKER_CONTEXT}"
  local WORKER_REPLICAS="$effective_worker_replicas"
  export WORKER_REPLICAS ATEWORKER_MICROVM_IMAGE
  render "$sessions_overlay" WORKER_REPLICAS ATEWORKER_MICROVM_IMAGE |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$BROKER_CONTEXT"; else kubectl --context "$BROKER_CONTEXT" apply -f -; fi
  if [[ -z "${SESSION_IMAGE:-}" ]]; then
    load_images_env
  fi
  if [[ -n "${SESSION_IMAGE:-}" ]] && declare -F deploy_session_image_prepull >/dev/null; then
    deploy_session_image_prepull "$BROKER_CONTEXT"
  fi
  maybe_bridge_substrate_otel "$colocated"
}

cmd_uninstall_substrate() {
  need_cmd kubectl
  local bid="${1:-}"
  [[ -n "$bid" ]] || die "usage: scripts/platform.sh uninstall-substrate <broker-id>"
  local ctx
  ctx="$(resolve_broker_context "$bid")"
  [[ -n "$ctx" ]] || die "set BROKER_CONTEXT (or ensure $STATE_DIR/brokers/$bid/context exists)"
  log "deleting Substrate and session namespaces from ${ctx}"
  kubectl --context "$ctx" delete namespace lots-sessions ate-system podcertificate-controller-system --ignore-not-found --wait=false
  delete_lots_owned_namespace "$ctx" agent-sessions --wait=false
  kubectl --context "$ctx" delete clustertrustbundles -l podcert.ate.dev/canarying --ignore-not-found >/dev/null 2>&1 || true
}

cmd_install_taskd() {
  need_cmd kubectl
  need_cmd python3
  local bid="" standalone=0
  while (( $# > 0 )); do
    case "$1" in
      --standalone) standalone=1 ;;
      -*) die "unknown flag for install-taskd: $1" ;;
      *)
        [[ -z "$bid" ]] || die "usage: scripts/platform.sh install-taskd [<broker-id>|--standalone]"
        bid="$1"
        ;;
    esac
    shift || true
  done
  local target_ctx="${BROKER_CONTEXT:-}" manifest_dir="k8s/broker/taskd"
  if (( standalone )); then
    manifest_dir="k8s/standalone/taskd"
    target_ctx="${target_ctx:-$(kubectl config current-context 2>/dev/null || true)}"
    [[ -n "$target_ctx" ]] || die "set BROKER_CONTEXT or a current kubectl context for install-taskd --standalone"
  else
    validate_broker_id "$bid" "install-taskd"
    [[ -n "$target_ctx" ]] || die "set BROKER_CONTEXT (sandbox-broker kubectl context)"
  fi
  ensure_state_dir
  load_images_env
  [[ -n "${TASKD_IMAGE:-}" && -n "${LOTS_RUNNER_VOLUME_IMAGE:-}" ]] ||
    die "run 'scripts/platform.sh build' first (or export TASKD_IMAGE and LOTS_RUNNER_VOLUME_IMAGE)"

  log "deploying taskd (${manifest_dir}) on ${target_ctx}"
  if (( ! standalone )); then
    if declare -F apply_k8s_annotated >/dev/null; then
      apply_k8s_annotated "$target_ctx" <"$ROOT/k8s/broker/namespace.yaml"
    else
      kubectl --context "$target_ctx" apply -f "$ROOT/k8s/broker/namespace.yaml"
    fi
    if declare -F sync_registry_pull_secrets >/dev/null; then
      sync_registry_pull_secrets "$target_ctx"
    fi
  fi

  export TASKD_IMAGE LOTS_RUNNER_VOLUME_IMAGE
  if (( standalone )); then
    render "$manifest_dir" TASKD_IMAGE LOTS_RUNNER_VOLUME_IMAGE |
      kubectl --context "$target_ctx" apply -f -
  else
    render "$manifest_dir" TASKD_IMAGE LOTS_RUNNER_VOLUME_IMAGE |
      if declare -F inject_deployment_control_plane_env_stdin >/dev/null; then
        inject_deployment_control_plane_env_stdin taskd taskd lots-taskd
      else
        cat
      fi |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$target_ctx"; else kubectl --context "$target_ctx" apply -f -; fi
  fi
  if declare -F sync_registry_pull_secrets >/dev/null; then
    sync_registry_pull_secrets "$target_ctx"
  fi
}

cmd_uninstall_taskd() {
  need_cmd kubectl
  local bid="" standalone=0
  while (( $# > 0 )); do
    case "$1" in
      --standalone) standalone=1 ;;
      -*) die "unknown flag for uninstall-taskd: $1" ;;
      *)
        [[ -z "$bid" ]] || die "usage: scripts/platform.sh uninstall-taskd [<broker-id>|--standalone]"
        bid="$1"
        ;;
    esac
    shift || true
  done
  local ctx=""
  if (( standalone )); then
    ctx="${BROKER_CONTEXT:-$(kubectl config current-context 2>/dev/null || true)}"
    [[ -n "$ctx" ]] || die "set BROKER_CONTEXT or a current kubectl context for uninstall-taskd --standalone"
  else
    [[ -n "$bid" ]] || die "usage: scripts/platform.sh uninstall-taskd [<broker-id>|--standalone]"
    ctx="$(resolve_broker_context "$bid")"
    [[ -n "$ctx" ]] || die "set BROKER_CONTEXT (or ensure $STATE_DIR/brokers/$bid/context exists)"
  fi
  log "deleting lots-taskd namespace from ${ctx}"
  kubectl --context "$ctx" delete namespace lots-taskd --ignore-not-found --wait=false
  local legacy_ns=""
  for legacy_ns in taskd lots-tasks ax-system; do
    delete_lots_owned_namespace "$ctx" "$legacy_ns" --wait=false
  done
}

render_broker_gateway_bootstrap() {
  (
    local tmp_dir=""
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "$tmp_dir"' EXIT
    trap 'rm -rf "$tmp_dir"; exit 130' INT
    trap 'rm -rf "$tmp_dir"; exit 143' TERM
    cat >"$tmp_dir/all.yaml"
    cat >"$tmp_dir/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
- all.yaml
patches:
- patch: |-
    apiVersion: rbac.authorization.k8s.io/v1
    kind: Role
    metadata:
      name: broker-gateway-pod-reader
      namespace: ate-system
    $patch: delete
- patch: |-
    apiVersion: rbac.authorization.k8s.io/v1
    kind: RoleBinding
    metadata:
      name: broker-gateway-pod-reader
      namespace: ate-system
    $patch: delete
- patch: |-
    apiVersion: admissionregistration.k8s.io/v1
    kind: MutatingWebhookConfiguration
    metadata:
      name: lots-broker-worker-pod-mutator
    $patch: delete
- patch: |-
    apiVersion: v1
    kind: Service
    metadata:
      name: broker-gateway-webhook
      namespace: lots-broker-gateway
    $patch: delete
- patch: |-
    apiVersion: apps/v1
    kind: Deployment
    metadata:
      name: broker-gateway
      namespace: lots-broker-gateway
    spec:
      template:
        spec:
          containers:
          - name: broker-gateway
            env:
            - name: BROKER_BOOTSTRAP_MODE
              value: "true"
            volumeMounts:
            - {$patch: delete, mountPath: /run/servicedns-ca}
            - {$patch: delete, mountPath: /run/servicedns.podcert.ate.dev}
            - {$patch: delete, mountPath: /run/podidentity.podcert.ate.dev}
            - {$patch: delete, mountPath: /run/podidentity-ca}
          volumes:
          - {$patch: delete, name: servicedns-ca}
          - {$patch: delete, name: servicedns-server}
          - {$patch: delete, name: podidentity}
          - {$patch: delete, name: podidentity-ca}
EOF
    kubectl kustomize "$tmp_dir"
  )
}

cmd_install_broker_gateway() {
  need_cmd kubectl
  need_cmd openssl
  need_cmd python3
  local bid="${1:-}" no_register=0 bootstrap=0
  validate_broker_id "$bid" "install-broker-gateway"
  shift
  while (( $# > 0 )); do
    case "$1" in
      --bootstrap) bootstrap=1 ;;
      --no-register) no_register=1 ;;
      *) die "unknown flag for install-broker-gateway: $1" ;;
    esac
    shift || true
  done
  [[ -n "$BROKER_CONTEXT" ]] || die "set BROKER_CONTEXT (sandbox-broker kubectl context)"
  local colocated=0
  if [[ -n "$CP_CONTEXT" && "$CP_CONTEXT" == "$BROKER_CONTEXT" && "${PORTAL_UPSTREAM_URL:-}" != https://* ]]; then
    colocated=1
  fi
  ensure_state_dir
  load_images_env
  [[ -n "${BROKER_GATEWAY_IMAGE:-}" ]] ||
    die "run 'scripts/platform.sh build' first (or export BROKER_GATEWAY_IMAGE)"

  local portal_upstream="${PORTAL_UPSTREAM_URL:-}"
  if [[ -z "$portal_upstream" ]] && (( colocated )); then
    local effective_broker_domain=""
    effective_broker_domain="$(resolve_effective_broker_domain "${PORTAL_DOMAIN:-}")"
    if [[ -z "$effective_broker_domain" && -n "${CP_CONTEXT:-}" ]]; then
      effective_broker_domain="$(kubectl --context "$CP_CONTEXT" -n lots-cp get configmap portal-settings -o jsonpath='{.data.BROKER_DOMAIN}' 2>/dev/null || true)"
      if [[ -n "$effective_broker_domain" ]]; then
        effective_broker_domain="$(validate_ingress_value domain "$effective_broker_domain")"
      fi
    fi
    [[ -n "$effective_broker_domain" ]] ||
      die "colocated broker-gateway requires BROKER_DOMAIN (or PORTAL_DOMAIN / PORTAL_UPSTREAM_URL); set BROKER_DOMAIN or PORTAL_DOMAIN in config.env"
    portal_upstream="https://${effective_broker_domain}:443"
  fi
  if (( bootstrap )) && [[ -z "$portal_upstream" ]]; then
    die "install-broker-gateway --bootstrap requires PORTAL_UPSTREAM_URL (or colocated CP_CONTEXT == BROKER_CONTEXT with BROKER_DOMAIN; PORTAL_DOMAIN sits behind oauth2-proxy and cannot be used)"
  fi

  local portal_upstream_host=""
  if [[ -n "$portal_upstream" ]]; then
    portal_upstream_host="$(python3 -c '
import sys, urllib.parse
raw = sys.argv[1]
if "\\" in raw or any(ord(c) <= 0x20 or ord(c) >= 0x7F for c in raw):
    sys.exit(1)
parsed = urllib.parse.urlsplit(raw)
try:
    port = parsed.port
except ValueError:
    sys.exit(1)
if (
    parsed.scheme.lower() != "https"
    or not parsed.hostname
    or parsed.username is not None
    or parsed.password is not None
    or (port is not None and not (1 <= port <= 65535))
):
    sys.exit(1)
host = parsed.hostname.lower()
if ".." in host or host.startswith("."):
    sys.exit(1)
if host.endswith("."):
    host = host[:-1]
if not host:
    sys.exit(1)
print(host)
' "$portal_upstream" 2>/dev/null)" ||
      die "invalid PORTAL_UPSTREAM_URL: must be a valid https:// URL without userinfo or invalid port"
  fi

  local portal_upstream_ip="${PORTAL_UPSTREAM_IP:-}" host_aliases_patch=""
  if (( colocated )) && [[ -z "$portal_upstream_ip" ]] && [[ -n "$portal_upstream_host" ]]; then
    if ! portal_upstream_ip="$(kubectl --context "$CP_CONTEXT" -n lots-cp get svc caddy -o jsonpath='{.spec.clusterIP}' 2>/dev/null)" ||
      [[ -z "$portal_upstream_ip" || "$portal_upstream_ip" == "None" ]]; then
      die "colocated broker-gateway requires Caddy's TLS 1.3 ${portal_upstream_host} vhost (svc/caddy ClusterIP missing in namespace lots-cp on ${CP_CONTEXT}); run 'scripts/platform.sh install-local --with-ingress' or 'scripts/platform.sh install-ingress', or set PORTAL_UPSTREAM_URL and PORTAL_UPSTREAM_IP"
    fi
  fi
  if [[ -n "$portal_upstream_ip" && -n "$portal_upstream_host" ]]; then
    host_aliases_patch="$(python3 -c '
import ipaddress, json, sys
ip = str(ipaddress.ip_address(sys.argv[1]))
host = sys.argv[2]
try:
    ipaddress.ip_address(host)
    sys.exit(0)
except ValueError:
    pass
print(json.dumps({"spec": {"template": {"spec": {"hostAliases": [{"ip": ip, "hostnames": [host]}]}}}}, separators=(",", ":")))
' "$portal_upstream_ip" "$portal_upstream_host" 2>/dev/null)" ||
      die "invalid PORTAL_UPSTREAM_IP '${portal_upstream_ip}': must be a valid IPv4 or IPv6 address"
  fi

  local has_portal_ca=0 portal_ca_file=""
  if [[ -e "$STATE_DIR/tls/portal-ca.crt" || -L "$STATE_DIR/tls/portal-ca.crt" ]]; then
    [[ -f "$STATE_DIR/tls/portal-ca.crt" && -r "$STATE_DIR/tls/portal-ca.crt" && -s "$STATE_DIR/tls/portal-ca.crt" ]] ||
      die "portal CA file is empty, non-regular, or unreadable: ${STATE_DIR}/tls/portal-ca.crt"
    portal_ca_file="$STATE_DIR/tls/portal-ca.crt"
    has_portal_ca=1
  fi

  local bdir="$STATE_DIR/brokers/$bid"
  ensure_broker_signing_identity "$bid"
  printf '%s\n' "$BROKER_CONTEXT" >"$bdir/context"

  if (( bootstrap && ! no_register )); then
    [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (control-plane kubectl context) to enroll broker"
    provision_broker_db "$bid"
    enroll_broker_allowlist "$bid" "$(<"$bdir/public.jwk.json")"
  fi

  if (( bootstrap )); then
    log "deploying broker-gateway in bootstrap mode on ${BROKER_CONTEXT} (ADR-019 PG tunnels only)"
  else
    log "deploying broker-gateway on ${BROKER_CONTEXT} (ADR-014 ES256 + TLS 1.3)"
  fi
  if declare -F apply_k8s_annotated >/dev/null; then
    apply_k8s_annotated "$BROKER_CONTEXT" <"$ROOT/k8s/broker/namespace.yaml"
  else
    kubectl --context "$BROKER_CONTEXT" apply -f "$ROOT/k8s/broker/namespace.yaml"
  fi
  if declare -F sync_registry_pull_secrets >/dev/null; then
    sync_registry_pull_secrets "$BROKER_CONTEXT"
  fi
  kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway create secret generic broker-gateway-signing-key \
    --from-file="signing.key=$bdir/signing.key" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$BROKER_CONTEXT"; else kubectl --context "$BROKER_CONTEXT" apply -f -; fi
  if [[ -n "$portal_ca_file" ]]; then
    kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway create configmap portal-ca \
      --from-file="ca.crt=$portal_ca_file" \
      --dry-run=client -o yaml |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$BROKER_CONTEXT"; else kubectl --context "$BROKER_CONTEXT" apply -f -; fi
  fi
  kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway delete secret broker-gateway-auth --ignore-not-found >/dev/null

  local broker_ep_cfg="${BROKER_ENDPOINT_URL:-}"
  if [[ -z "$broker_ep_cfg" ]] && (( colocated )); then
    broker_ep_cfg="https://broker-gateway.lots-broker-gateway.svc.cluster.local:443"
  fi
  if (( ! colocated && ! bootstrap )); then
    if declare -F ensure_atelet_registry_auth >/dev/null && kubectl --context "$BROKER_CONTEXT" get ns ate-system >/dev/null 2>&1; then
      ensure_atelet_registry_auth "$BROKER_CONTEXT"
    fi
  fi
  apply_broker_gateway_config "$BROKER_CONTEXT" "$colocated" "$portal_upstream" "$broker_ep_cfg" "$has_portal_ca"

  local BROKER_ID="$bid"
  export BROKER_ID BROKER_GATEWAY_IMAGE
  if (( bootstrap )); then
    # Throwaway base64 placeholder strictly so render()'s envsubst check
    # succeeds before render_broker_gateway_bootstrap deletes webhook objects.
    BROKER_WEBHOOK_CA_B64="Cg==" render "k8s/broker/broker-gateway" BROKER_ID BROKER_GATEWAY_IMAGE BROKER_WEBHOOK_CA_B64 |
      render_broker_gateway_bootstrap |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$BROKER_CONTEXT"; else kubectl --context "$BROKER_CONTEXT" apply -f -; fi
  else
    resolve_broker_servicedns_webhook_ca_b64 "$BROKER_CONTEXT"
    export BROKER_WEBHOOK_CA_B64
    render "k8s/broker/broker-gateway" BROKER_ID BROKER_GATEWAY_IMAGE BROKER_WEBHOOK_CA_B64 |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$BROKER_CONTEXT"; else kubectl --context "$BROKER_CONTEXT" apply -f -; fi
    local bootstrap_jsonpath='{.spec.template.spec.containers[?(@.name=="broker-gateway")].env[?(@.name=="BROKER_BOOTSTRAP_MODE")].name}'
    local lingering_bootstrap=""
    if ! lingering_bootstrap="$(kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway get deployment/broker-gateway \
      -o "jsonpath=${bootstrap_jsonpath}")"; then
      die "failed to inspect deployment/broker-gateway for BROKER_BOOTSTRAP_MODE on ${BROKER_CONTEXT}"
    fi
    if [[ -n "$lingering_bootstrap" ]]; then
      kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway set env deployment/broker-gateway \
        -c broker-gateway BROKER_BOOTSTRAP_MODE- ||
        die "failed to remove BROKER_BOOTSTRAP_MODE from deployment/broker-gateway on ${BROKER_CONTEXT}"
      if ! lingering_bootstrap="$(kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway get deployment/broker-gateway \
        -o "jsonpath=${bootstrap_jsonpath}")"; then
        die "failed to re-check deployment/broker-gateway for BROKER_BOOTSTRAP_MODE on ${BROKER_CONTEXT}"
      fi
      [[ -z "$lingering_bootstrap" ]] ||
        die "BROKER_BOOTSTRAP_MODE is still set on deployment/broker-gateway in ${BROKER_CONTEXT} after unset"
    fi
  fi
  if [[ -n "$host_aliases_patch" ]]; then
    kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway patch deployment broker-gateway --type merge \
      --patch "$host_aliases_patch"
  fi
  if declare -F sync_registry_pull_secrets >/dev/null; then
    sync_registry_pull_secrets "$BROKER_CONTEXT"
  fi
  if (( bootstrap )); then
    kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway rollout restart deployment/broker-gateway
    kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway rollout status deployment/broker-gateway --timeout=120s
    log "broker-gateway bootstrap ready for ${bid} on ${BROKER_CONTEXT} (PG tunnels :5432/:5433 active)"
    return 0
  fi

  local broker_ep=""
  if [[ -n "${BROKER_ENDPOINT_URL:-}" ]]; then
    [[ "$BROKER_ENDPOINT_URL" == https://* ]] ||
      die "BROKER_ENDPOINT_URL must use https:// (got '${BROKER_ENDPOINT_URL}')"
    broker_ep="${BROKER_ENDPOINT_URL#https://}"
    broker_ep="${broker_ep%%/*}"
  elif (( colocated )); then
    broker_ep="broker-gateway.lots-broker-gateway.svc.cluster.local:443"
  else
    local node_ip=""
    if declare -F resolve_local_node_ip >/dev/null; then
      node_ip="$(resolve_local_node_ip "$BROKER_CONTEXT" || true)"
    fi
    if [[ -n "$node_ip" ]]; then
      if [[ "$node_ip" == *:* ]]; then
        broker_ep="[${node_ip}]:443"
      else
        broker_ep="${node_ip}:443"
      fi
    else
      broker_ep="${bid}.revtunnel.lots.internal:443"
    fi
  fi

  if [[ -z "$broker_ep_cfg" ]]; then
    broker_ep_cfg="https://${broker_ep}"
    apply_broker_gateway_config "$BROKER_CONTEXT" "$colocated" "$portal_upstream" "$broker_ep_cfg" "$has_portal_ca"
  fi

  maybe_patch_broker_gateway_otlp "$colocated"
  local applied_broker_otel=0
  if (( ! colocated )) && [[ -n "${PORTAL_UPSTREAM_URL:-}" ]]; then
    log "deploying broker-local otel-collector, internal-proxy, and node-drain-sentinel on ${BROKER_CONTEXT}"
    export BROKER_ID OTEL_COLLECTOR_IMAGE INTERNAL_PROXY_IMAGE LOTS_AGENT_IMAGE
    if declare -F has_colocated_cp_otel >/dev/null && has_colocated_cp_otel "$BROKER_CONTEXT"; then
      log "skipping broker otel-collector apply on ${BROKER_CONTEXT}: colocated cp-otel workload detected in otel-system/otel-logs"
    else
      render "k8s/broker/otel-collector" BROKER_ID OTEL_COLLECTOR_IMAGE |
        if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$BROKER_CONTEXT"; else kubectl --context "$BROKER_CONTEXT" apply -f -; fi
      applied_broker_otel=1
    fi
    if [[ -n "${INTERNAL_PROXY_IMAGE:-}" ]]; then
      kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway create configmap internal-proxy-settings \
        --from-literal="INTERNAL_ALLOWED_CIDRS=${INTERNAL_ALLOWED_CIDRS}" \
        --from-literal="INTERNAL_DENIED_CIDRS=${INTERNAL_DENIED_CIDRS}" \
        --from-literal="CLUSTER_POD_CIDR=${CLUSTER_POD_CIDR}" \
        --from-literal="CLUSTER_SERVICE_CIDR=${CLUSTER_SERVICE_CIDR}" \
        --dry-run=client -o yaml |
        if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$BROKER_CONTEXT"; else kubectl --context "$BROKER_CONTEXT" apply -f -; fi
      render "k8s/broker/internal-proxy" INTERNAL_PROXY_IMAGE |
        if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$BROKER_CONTEXT"; else kubectl --context "$BROKER_CONTEXT" apply -f -; fi
    fi
    if [[ -n "${LOTS_AGENT_IMAGE:-}" ]]; then
      render "k8s/broker/node-drain-sentinel" LOTS_AGENT_IMAGE |
        if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$BROKER_CONTEXT"; else kubectl --context "$BROKER_CONTEXT" apply -f -; fi
    fi
    if declare -F sync_registry_pull_secrets >/dev/null; then
      sync_registry_pull_secrets "$BROKER_CONTEXT"
    fi
    patch_broker_gateway_otlp "$BROKER_CONTEXT" "http://otel-collector.otel-system.svc.cluster.local:4318"
  fi
  kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway rollout restart deployment/broker-gateway
  kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway rollout status deployment/broker-gateway --timeout=120s
  if (( ! colocated )) && [[ -n "${PORTAL_UPSTREAM_URL:-}" ]]; then
    if (( applied_broker_otel )); then
      kubectl --context "$BROKER_CONTEXT" -n otel-system rollout status deployment/otel-collector --timeout=120s
    fi
    if [[ -n "${INTERNAL_PROXY_IMAGE:-}" ]]; then
      kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway rollout status deployment/internal-proxy --timeout=120s
    fi
    if [[ -n "${LOTS_AGENT_IMAGE:-}" ]]; then
      kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway rollout status daemonset/node-drain-sentinel --timeout=120s
    fi
  fi

  printf '%s\n' "$broker_ep" >"$bdir/address"
  write_broker_bundle "$bdir" "$bid" "$bdir/bundle.json"

  if (( no_register )); then
    log "sandbox broker ${bid} prepared (${broker_ep}); bundle at ${bdir}/bundle.json"
    return 0
  fi

  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (control-plane kubectl context) to enroll broker"
  if kubectl --context "$CP_CONTEXT" -n lots-cp get statefulset seaweedfs >/dev/null 2>&1; then
    wait_seaweedfs_ready
  fi
  log "provisioning databases and enrolling ${bid} (${broker_ep}) ES256 public key into broker_allowlist (${CP_CONTEXT})"
  provision_broker_db "$bid"
  enroll_broker_allowlist "$bid" "$(<"$bdir/public.jwk.json")"
  log "sandbox broker ${bid} is enrolled and ready (${broker_ep})"
}

cmd_uninstall_broker_gateway() {
  need_cmd kubectl
  local bid="${1:-}"
  [[ -n "$bid" ]] || die "usage: scripts/platform.sh uninstall-broker-gateway <broker-id>"
  local ctx
  ctx="$(resolve_broker_context "$bid")"
  [[ -n "$ctx" ]] || die "set BROKER_CONTEXT (or ensure $STATE_DIR/brokers/$bid/context exists)"
  log "deleting lots-broker-gateway namespace from ${ctx}"
  kubectl --context "$ctx" delete namespace lots-broker-gateway --ignore-not-found --wait=false
  delete_lots_owned_namespace "$ctx" broker-gateway --wait=false
}

cmd_install_broker() {
  local bid="${1:-}" no_register=0
  validate_broker_id "$bid" "install-broker"
  shift
  while (( $# > 0 )); do
    case "$1" in
      --no-register) no_register=1 ;;
      *) die "unknown flag for install-broker: $1" ;;
    esac
    shift || true
  done
  if (( ! no_register )); then
    [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (control-plane kubectl context)"
  fi
  [[ -n "$BROKER_CONTEXT" ]] || die "set BROKER_CONTEXT (sandbox-broker kubectl context)"
  ensure_state_dir
  load_images_env
  [[ -n "${BROKER_GATEWAY_IMAGE:-}" && -n "${TASKD_IMAGE:-}" && -n "${LOTS_RUNNER_VOLUME_IMAGE:-}" && -n "${LOTS_CRI_CRED_PROVIDER_IMAGE:-}" ]] ||
    die "run 'scripts/platform.sh build' first (or export BROKER_GATEWAY_IMAGE, TASKD_IMAGE, LOTS_RUNNER_VOLUME_IMAGE, LOTS_CRI_CRED_PROVIDER_IMAGE)"

  # ADR-019 / BUG-006: deploy broker-gateway in bootstrap mode first so :5433
  # serves ate-setup before Substrate's podcertificate-controller exists, then
  # roll out the full broker-gateway with podCertificate mounts afterwards.
  if (( no_register )); then
    if [[ ! -s "$STATE_DIR/brokers/$bid/signing.key" || ! -s "$STATE_DIR/brokers/$bid/public.jwk.json" ]]; then
      die "install-broker ${bid} --no-register requires a pre-enrolled signing identity (${STATE_DIR}/brokers/${bid}/signing.key and public.jwk.json) under ADR-019; run 'scripts/platform.sh install-broker-gateway ${bid} --bootstrap --no-register', then 'enroll-broker' or 'adopt-bundle' on the control plane, then 'scripts/platform.sh install-broker ${bid} --no-register'"
    fi
    cmd_install_broker_gateway "$bid" --bootstrap --no-register
    cmd_install_substrate "$bid" --remote
    cmd_install_taskd "$bid"
    cmd_install_broker_gateway "$bid" --no-register
  else
    ensure_broker_signing_identity "$bid"
    provision_broker_db "$bid"
    enroll_broker_allowlist "$bid" "$(<"$STATE_DIR/brokers/$bid/public.jwk.json")"
    cmd_install_broker_gateway "$bid" --bootstrap --no-register
    cmd_install_substrate "$bid"
    cmd_install_taskd "$bid"
    cmd_install_broker_gateway "$bid"
  fi
}

cmd_install_local() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      -h|--help) usage; return 0 ;;
    esac
  done
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT (e.g. lots-local)"
  log "single-machine combined install: control plane + co-located broker in ${CP_CONTEXT}"
  BROKER_CONTEXT="$CP_CONTEXT" cmd_install_control_plane "$@"
  patch_from_template "$CP_CONTEXT" lots-cp configmap/portal-settings merge \
    "$cp_patches/portal-settings-gateway.yaml.tmpl" \
    "MODEL_GATEWAY_URL=http://model-gateway.lots-cp.svc.cluster.local" \
    "SESSION_OTEL_ENDPOINT=http://model-gateway.lots-cp.svc.cluster.local/otlp"
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart deployment/portal
  kubectl --context "$CP_CONTEXT" -n lots-cp rollout status deployment/portal --timeout=120s
  BROKER_CONTEXT="$CP_CONTEXT" cmd_install_broker "local"
}

cmd_prepare_broker() {
  local bid="${1:-}" out_path="" enrolled=0
  validate_broker_id "$bid" "prepare-broker"
  shift
  while (( $# > 0 )); do
    case "$1" in
      --out)
        shift
        out_path="${1:-}"
        [[ -n "$out_path" ]] || die "prepare-broker --out requires a file path"
        ;;
      --enrolled) enrolled=1 ;;
      *) die "unknown flag for prepare-broker: $1" ;;
    esac
    shift || true
  done
  local bdir="$STATE_DIR/brokers/$bid"
  out_path="${out_path:-$bdir/bundle.json}"
  if (( enrolled )); then
    local already_full=0 bg_dep_json=""
    if [[ -n "${BROKER_CONTEXT:-}" ]]; then
      if bg_dep_json="$(kubectl --context "$BROKER_CONTEXT" -n lots-broker-gateway get deployment/broker-gateway -o json 2>/dev/null)"; then
        if python3 -c '
import json, sys
dep = json.loads(sys.stdin.read())
if not isinstance(dep, dict):
    sys.exit(1)
ready = (dep.get("status") or {}).get("readyReplicas") or 0
if isinstance(ready, bool) or not isinstance(ready, int) or ready < 1:
    sys.exit(1)
containers = ((dep.get("spec") or {}).get("template") or {}).get("spec", {}).get("containers") or []
bg = next((c for c in containers if isinstance(c, dict) and c.get("name") == "broker-gateway"), None)
if bg is None:
    sys.exit(1)
for env in bg.get("env") or []:
    if isinstance(env, dict) and env.get("name") == "BROKER_BOOTSTRAP_MODE":
        sys.exit(1)
' <<<"$bg_dep_json"; then
          already_full=1
        fi
      fi
    fi
    if (( already_full )); then
      if [[ ! -s "$bdir/signing.key" || ! -s "$bdir/public.jwk.json" ]]; then
        die "prepare-broker ${bid} --enrolled requires pre-enrolled signing identity (${bdir}/signing.key and public.jwk.json)"
      fi
      log "broker-gateway is already serving in full mode on ${BROKER_CONTEXT}; skipping --bootstrap re-entry"
      cmd_install_substrate "$bid" --remote
      cmd_install_taskd "$bid"
      cmd_install_broker_gateway "$bid" --no-register
    else
      cmd_install_broker "$bid" --no-register
    fi
    write_broker_bundle "$bdir" "$bid" "$out_path"
    log "wrote refreshed portable broker adopt bundle to ${out_path}"
    return 0
  fi
  cmd_install_broker_gateway "$bid" --bootstrap --no-register
  local broker_ep=""
  if [[ -n "${BROKER_ENDPOINT_URL:-}" ]]; then
    [[ "$BROKER_ENDPOINT_URL" == https://* ]] ||
      die "BROKER_ENDPOINT_URL must use https:// (got '${BROKER_ENDPOINT_URL}')"
    broker_ep="${BROKER_ENDPOINT_URL#https://}"
    broker_ep="${broker_ep%%/*}"
  elif [[ -n "${CP_CONTEXT:-}" && "$CP_CONTEXT" == "${BROKER_CONTEXT:-}" && "${PORTAL_UPSTREAM_URL:-}" != https://* ]]; then
    broker_ep="broker-gateway.lots-broker-gateway.svc.cluster.local:443"
  else
    local node_ip=""
    if declare -F resolve_local_node_ip >/dev/null; then
      node_ip="$(resolve_local_node_ip "$BROKER_CONTEXT" || true)"
    fi
    if [[ -n "$node_ip" ]]; then
      if [[ "$node_ip" == *:* ]]; then
        broker_ep="[${node_ip}]:443"
      else
        broker_ep="${node_ip}:443"
      fi
    else
      broker_ep="${bid}.revtunnel.lots.internal:443"
    fi
  fi
  printf '%s\n' "$broker_ep" >"$bdir/address"
  write_broker_bundle "$bdir" "$bid" "$out_path"
  log "wrote portable broker adopt bundle to ${out_path}"
  log "next step 1 (control plane): scripts/platform.sh adopt-bundle ${out_path}"
  log "next step 2 (this broker):   scripts/platform.sh prepare-broker ${bid} --enrolled"
}

cmd_adopt_bundle() {
  need_cmd kubectl
  need_cmd python3
  local bundle_path="${1:-}"
  [[ -n "$bundle_path" && -f "$bundle_path" ]] || die "usage: scripts/platform.sh adopt-bundle <bundle.json>"
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT"
  ensure_state_dir
  local bid
  bid="$(python3 "$py_brokers" import-bundle "$bundle_path" "$STATE_DIR/brokers")"
  validate_broker_id "$bid" "adopt-bundle"
  log "provisioning databases and enrolling adopted broker ${bid} into control plane broker_allowlist (${CP_CONTEXT})"
  provision_broker_db "$bid"
  enroll_broker_allowlist "$bid" "$(<"$STATE_DIR/brokers/$bid/public.jwk.json")"
  log "broker ${bid} enrolled and databases provisioned in ${CP_CONTEXT} (zero portal restart required)"
}

cmd_uninstall_broker() {
  need_cmd kubectl
  need_cmd python3
  local bid="${1:-}" force=0
  validate_broker_id "$bid" "uninstall-broker"
  shift
  while (( $# > 0 )); do
    case "$1" in
      --force) force=1 ;;
      *) die "unknown flag for uninstall-broker: $1" ;;
    esac
    shift || true
  done
  local bdir="$STATE_DIR/brokers/$bid"
  local ctx
  ctx="$(resolve_broker_context "$bid")"

  if [[ -n "$CP_CONTEXT" ]] && kubectl --context "$CP_CONTEXT" get ns lots-cp >/dev/null 2>&1; then
    log "unenrolling ${bid} from broker_allowlist, dropping broker DBs, and revoking its SeaweedFS S3 key on control plane (${CP_CONTEXT})"
    local pg_check_rc=0 pg_check_err=""
    pg_check_err="$(kubectl --context "$CP_CONTEXT" -n lots-cp get statefulset portal-postgres 2>&1 >/dev/null)" || pg_check_rc=$?
    if (( pg_check_rc == 0 )); then
      if ! kubectl --context "$CP_CONTEXT" -n lots-cp exec -i statefulset/portal-postgres -- \
        psql -U portal_app -d portal -v ON_ERROR_STOP=1 -v bid="$bid" <<'SQL' >/dev/null
DELETE FROM broker_allowlist WHERE broker_id = :'bid';
DELETE FROM brokers WHERE broker_id = :'bid';
SELECT pg_notify('lots_broker_events', json_build_object('event', 'broker_delete', 'brokerId', :'bid')::text);
SQL
      then
        if (( force )); then
          warn "failed to delete ${bid} from broker_allowlist/brokers on ${CP_CONTEXT}; continuing due to --force"
        else
          die "failed to delete ${bid} from broker_allowlist/brokers on ${CP_CONTEXT} (pass --force to continue anyway)"
        fi
      fi
    elif [[ "$pg_check_err" != *"(NotFound)"* && "$pg_check_err" != *'statefulsets.apps "portal-postgres" not found'* ]]; then
      if (( force )); then
        warn "could not verify statefulset/portal-postgres on ${CP_CONTEXT} (${pg_check_err:-empty stderr}); continuing due to --force"
      else
        die "could not verify statefulset/portal-postgres on ${CP_CONTEXT} (${pg_check_err:-empty stderr}; pass --force to continue anyway)"
      fi
    fi
    if ! (drop_broker_db "$bid"); then
      if (( force )); then
        warn "drop-broker-db failed for ${bid} on ${CP_CONTEXT}; continuing due to --force"
      else
        die "drop-broker-db failed for ${bid} on ${CP_CONTEXT} (pass --force to continue anyway)"
      fi
    fi
    if [[ -d "$bdir" ]]; then
      rm -rf "$bdir"
    fi
    sync_seaweedfs_config
    kubectl --context "$CP_CONTEXT" -n lots-cp rollout restart statefulset/seaweedfs >/dev/null 2>&1 || true
    wait_seaweedfs_ready >/dev/null 2>&1 || true
  elif [[ -d "$bdir" ]]; then
    rm -rf "$bdir"
  fi

  if [[ -n "$ctx" ]]; then
    log "deleting sandbox-broker namespaces from ${ctx}"
    kubectl --context "$ctx" delete namespace \
      lots-broker-gateway lots-taskd lots-sessions ate-system podcertificate-controller-system \
      --ignore-not-found --wait=false
    local legacy_ns=""
    for legacy_ns in broker-gateway taskd lots-tasks agent-sessions ax-system; do
      delete_lots_owned_namespace "$ctx" "$legacy_ns" --wait=false
    done
    kubectl --context "$ctx" delete clustertrustbundles -l podcert.ate.dev/canarying --ignore-not-found >/dev/null 2>&1 || true
  fi
  log "sandbox broker ${bid} uninstalled"
}

cmd_uninstall_control_plane() {
  need_cmd kubectl
  [[ -n "$CP_CONTEXT" ]] || die "set CP_CONTEXT"
  log "deleting control-plane namespaces lots-cp, lots-builders, grafana, otel-system, and otel-logs from ${CP_CONTEXT}"
  kubectl --context "$CP_CONTEXT" delete \
    validatingadmissionpolicybinding/lots-builders-pod-hardening-binding \
    validatingadmissionpolicy/lots-builders-pod-hardening \
    clusterrole/kube-gateway-impersonate-view clusterrolebinding/kube-gateway-impersonate-view \
    clusterrole/kube-gateway-impersonate-admin clusterrolebinding/kube-gateway-impersonate-admin \
    --ignore-not-found
  local ns_rc=0
  has_lots_agent_namespace "$CP_CONTEXT" || ns_rc=$?
  if (( ns_rc == 0 )); then
    # Colocated CP+Broker shares lots-k8s-readonly and lots-k8s-admin with lots-agent; preserve them.
    log "preserving lots-k8s-readonly and lots-k8s-admin RBAC on ${CP_CONTEXT} (shared with colocated lots-agent namespace)"
  elif (( ns_rc == 1 )); then
    kubectl --context "$CP_CONTEXT" delete --ignore-not-found \
      clusterrole/lots-k8s-readonly clusterrolebinding/lots-k8s-readonly \
      clusterrolebinding/lots-k8s-admin
  fi
  kubectl --context "$CP_CONTEXT" delete namespace lots-cp lots-builders --ignore-not-found
  local shared_ns=""
  for shared_ns in grafana otel-system otel-logs lots lots-logs; do
    delete_lots_owned_namespace "$CP_CONTEXT" "$shared_ns"
  done
  log "control plane uninstalled"
}

cmd_uninstall_all() {
  need_cmd kubectl
  local bdir bid
  if [[ -d "$STATE_DIR/brokers" ]]; then
    for bdir in "$STATE_DIR/brokers"/*; do
      [[ -d "$bdir" ]] || continue
      bid="$(basename "$bdir")"
      cmd_uninstall_broker "$bid"
    done
  fi
  if [[ -n "$CP_CONTEXT" ]]; then
    cmd_uninstall_control_plane
  fi
  rm -rf "$STATE_DIR"
  log "all platform workloads and local state (${STATE_DIR}) removed"
}

cmd_status() {
  need_cmd kubectl
  echo "Control plane context: ${CP_CONTEXT:-unset}"
  if [[ -n "$CP_CONTEXT" ]]; then
    kubectl --context "$CP_CONTEXT" -n lots-cp get pods,svc 2>/dev/null || echo "  (not installed)"
    local obs_ns
    for obs_ns in grafana otel-system otel-logs; do
      if kubectl --context "$CP_CONTEXT" get namespace "$obs_ns" >/dev/null 2>&1; then
        echo ""
        echo "Observability namespace (${obs_ns}):"
        kubectl --context "$CP_CONTEXT" -n "$obs_ns" get pods,svc 2>/dev/null || true
      fi
    done
  fi
  echo ""
  echo "Enrolled sandbox brokers (state dir):"
  if [[ -d "$STATE_DIR/brokers" ]]; then
    local bdir
    for bdir in "$STATE_DIR/brokers"/*; do
      [[ -d "$bdir" ]] || continue
      printf '  - %s (%s)\n' "$(basename "$bdir")" "$(cat "$bdir/address" 2>/dev/null || echo pending)"
    done
  else
    echo "  (none)"
  fi
}

_fetch_cp_zot_ca() {
  local ctx="$1" out_file="$2"
  local ctb_name="cp.podcert.lots.dev:identity:live"
  local pem_dash="-----"
  local pem_begin="${pem_dash}BEGIN CERTIFICATE${pem_dash}"
  local pem_end="${pem_dash}END CERTIFICATE${pem_dash}"
  if ! kubectl --context "$ctx" get clustertrustbundle "$ctb_name" -o jsonpath='{.spec.trustBundle}' >"$out_file" 2>/dev/null ||
    ! grep -qF -- "$pem_begin" "$out_file" ||
    ! grep -qF -- "$pem_end" "$out_file"; then
    die "failed to fetch ClusterTrustBundle/${ctb_name} from ${ctx}; ensure the control plane is installed"
  fi
}

_fetch_cp_zot_portal_pw() {
  local ctx="$1" out_file="$2" b64="" k_err="" k_rc=0
  local pw_src="$STATE_DIR/secrets/zot_portal_pw"
  [[ ! -L "$out_file" ]] || die "refusing symlink Zot portal temp credential file: ${out_file}"
  if [[ -n "$ctx" ]] && command -v kubectl >/dev/null 2>&1; then
    local k_err_file="${out_file}.kerr"
    b64="$(kubectl --context "$ctx" -n lots-cp get secret zot-portal-auth -o jsonpath='{.data.portal-password}' 2>"$k_err_file")" || k_rc=$?
    k_err="$(tr '\n\r' '  ' <"$k_err_file" 2>/dev/null || true)"
    rm -f "$k_err_file"
  fi
  if (( k_rc == 0 )) && [[ -n "${b64//[[:space:]]/}" ]]; then
    printf '%s' "$b64" | python3 -c '
import base64, os, sys
raw = base64.b64decode("".join(sys.stdin.read().split()).encode("ascii"), validate=True).strip()
if not raw or any(b in raw for b in (b"\r", b"\n", b"\x00")):
    sys.exit(1)
flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
fd = os.open(sys.argv[1], flags, 0o600)
try:
    os.fchmod(fd, 0o600)
    fh = os.fdopen(fd, "wb")
except Exception:
    os.close(fd)
    raise
with fh:
    fh.write(raw + b"\n")
' "$out_file" || die "failed to decode Zot portal password from Kubernetes secret"
    return 0
  fi
  if [[ -L "$pw_src" ]]; then
    die "refusing symlink Zot portal credential file: ${pw_src}"
  fi
  if [[ ! -L "$pw_src" && -f "$pw_src" && -s "$pw_src" ]]; then
    warn "could not read live Secret/zot-portal-auth from context '${ctx}' (${k_err:-empty secret}); falling back to local ${pw_src}"
    (umask 077 && cp "$pw_src" "$out_file")
    chmod 0600 "$out_file"
    return 0
  fi
  die "unable to resolve Zot portal password from Secret/zot-portal-auth on ${ctx} (${k_err:-empty}) or $STATE_DIR/secrets/zot_portal_pw"
}

_pick_free_local_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

_wait_local_tcp() {
  local port="$1" pid="$2" i
  for ((i = 0; i < 30; i++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    if python3 -c 'import socket, sys; s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), 0.5); s.close()' "$port" 2>/dev/null; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

_upsert_images_env_key() {
  local env_file="$1" key="$2" val="$3"
  ensure_state_dir
  [[ ! -L "$env_file" ]] || die "refusing symlink images.env: ${env_file}"
  if [[ ! -f "$env_file" ]]; then
    [[ ! -L "$ROOT/images.env" ]] || die "refusing symlink images.env: $ROOT/images.env"
    if [[ -f "$ROOT/images.env" ]]; then
      (umask 077 && cp "$ROOT/images.env" "$env_file")
      chmod 0600 "$env_file"
    fi
  fi
  python3 - "$env_file" "$key" "$val" <<'PY'
import os, sys, tempfile
path, key, val = sys.argv[1], sys.argv[2], sys.argv[3]
if os.path.islink(path):
    sys.exit(f"refusing symlink images.env: {path}")
lines = []
if os.path.isfile(path):
    with open(path, "r", encoding="utf-8") as fh:
        lines = fh.readlines()
prefix = key + "="
replaced = False
out = []
for ln in lines:
    if ln.startswith(prefix):
        if not replaced:
            out.append(f"{key}={val}\n")
            replaced = True
    else:
        out.append(ln)
if not replaced:
    if out and not out[-1].endswith("\n"):
        out[-1] += "\n"
    out.append(f"{key}={val}\n")
parent = os.path.dirname(path) or "."
fd, tmp = tempfile.mkstemp(prefix=".images.env.", dir=parent)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.writelines(out)
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

_validate_golden_repo() {
  local cmd_name="$1" repo="$2"
  local LC_ALL=C
  [[ "$repo" != *$'\n'* && "$repo" =~ ^golden/[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*$ ]] ||
    die "${cmd_name}: --repo '${repo}' must be a valid golden/* repository path"
}

_validate_oci_ref_token() {
  local cmd_name="$1" label="$2" val="$3"
  local LC_ALL=C
  [[ -n "$val" && "$val" != -* && "$val" != *[[:space:]]* && "$val" != *[[:cntrl:]]* && "$val" != *'#'* && "$val" =~ ^[A-Za-z0-9][A-Za-z0-9._:/@-]*$ ]] ||
    die "${cmd_name}: invalid ${label} '${val}' (must be a single OCI image reference token without whitespace or control characters)"
}

_validate_safe_arg_token() {
  local cmd_name="$1" label="$2" val="$3"
  local LC_ALL=C
  [[ -n "$val" && "$val" != -* && "$val" != *[[:cntrl:]]* ]] ||
    die "${cmd_name}: invalid ${label} '${val}': must not start with '-' or contain control characters"
}

_find_addons_dockerfile() {
  local cand=""
  for cand in "$ROOT/sandboxes/coding-agents/Dockerfile.addons" "$ROOT/docker/Dockerfile.addons"; do
    if [[ -L "$cand" ]]; then
      die "refusing symlink Dockerfile.addons: ${cand}"
    fi
    if [[ -f "$cand" && -r "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

_resolve_session_base_upstream_image() {
  local tag="$1" val=""
  if [[ -n "${SESSION_BASE_UPSTREAM_IMAGE:-}" ]]; then
    val="${SESSION_BASE_UPSTREAM_IMAGE}"
  elif declare -F config_value >/dev/null; then
    val="$(config_value SESSION_BASE_UPSTREAM_IMAGE)"
  fi
  if [[ -z "$val" ]]; then
    [[ ! -L "$STATE_DIR/images.env" ]] || die "refusing symlink images.env: $STATE_DIR/images.env"
    if [[ -f "$STATE_DIR/images.env" ]]; then
      val="$(_env_file_value "$STATE_DIR/images.env" SESSION_BASE_UPSTREAM_IMAGE)"
    fi
  fi
  if [[ -z "$val" ]]; then
    [[ ! -L "$ROOT/images.env" ]] || die "refusing symlink images.env: $ROOT/images.env"
    if [[ -f "$ROOT/images.env" ]]; then
      val="$(_env_file_value "$ROOT/images.env" SESSION_BASE_UPSTREAM_IMAGE)"
    fi
  fi
  if [[ -n "$val" ]]; then
    _validate_oci_ref_token "install-session-image" "SESSION_BASE_UPSTREAM_IMAGE" "$val"
    local no_digest="${val%%@*}"
    local last_seg="${no_digest##*/}"
    if [[ "$last_seg" == *":${tag}" ]] || { [[ "$last_seg" != *":"* ]] && [[ "$tag" == "${SESSION_IMAGE_TAG:-v10}" ]]; }; then
      if [[ "$val" != *@sha256:* ]]; then
        warn "SESSION_BASE_UPSTREAM_IMAGE '${val}' is not digest-pinned (@sha256:...)"
      fi
      printf '%s\n' "$val"
      return 0
    fi
    warn "SESSION_BASE_UPSTREAM_IMAGE '${val}' does not match requested --tag ${tag}; falling back to unpinned ${tag}"
  fi
  local reg=""
  if declare -F resolve_effective_image_registry >/dev/null; then
    reg="$(resolve_effective_image_registry)"
  else
    reg="${IMAGE_REGISTRY:-${DEFAULT_IMAGE_REGISTRY:-ghcr.io/kesokaj/lots-release}}"
  fi
  local fallback="${reg%/}/session-base:${tag}"
  warn "SESSION_BASE_UPSTREAM_IMAGE is not digest-pinned for ${tag}; mirroring mutable tag ${fallback}"
  printf '%s\n' "$fallback"
}

_zot_check_exists() {
  local local_port="$1" ca_file="$2" pw_file="$3" trepo="$4" tag="$5"
  local out="" rc=0
  out="$(python3 "$py_oci_push" \
    --check-exists \
    --host 127.0.0.1 \
    --port "$local_port" \
    --server-name zot.lots-cp.svc.cluster.local \
    --ca-file "$ca_file" \
    --repo "$trepo" \
    --tag "$tag" \
    --username portal \
    --cred-file "$pw_file")" || rc=$?
  if (( rc == 0 )); then
    printf '%s\n' "$out"
    return 0
  fi
  if (( rc == 2 )); then
    return 2
  fi
  die "failed checking existing Zot manifest ${trepo}:${tag} (exit ${rc})"
}

_prepare_session_oci_tar() {
  local mode="$1" tar_path="$2" tag="$3" image_arg="$4" no_build="$5" repo="$6"
  if [[ "$mode" == "base" ]]; then
    if [[ -n "$image_arg" ]]; then
      if [[ ! -L "$image_arg" && -f "$image_arg" ]]; then
        printf '%s\n' "$image_arg"
        return 0
      fi
      need_cmd docker
      if ! docker image inspect "$image_arg" >/dev/null 2>&1; then
        log "pulling ${image_arg}"
        docker pull "$image_arg" >&2
      fi
      log "exporting ${image_arg} to OCI archive"
      docker save -o "$tar_path" "$image_arg" >&2
      printf '%s\n' "$tar_path"
      return 0
    fi
    if (( no_build )); then
      need_cmd docker
      local local_ref="zot.lots-cp.svc.cluster.local:5000/${repo}:${tag}"
      if ! docker image inspect "$local_ref" >/dev/null 2>&1; then
        local_ref="session-base:${tag}"
        docker image inspect "$local_ref" >/dev/null 2>&1 ||
          die "install-session-image --no-build: local image not found (pass --image <ref-or-tar>)"
      fi
      log "exporting local ${local_ref}"
      docker save -o "$tar_path" "$local_ref" >&2
      printf '%s\n' "$tar_path"
      return 0
    fi
    [[ -f "$ROOT/sandboxes/coding-agents/Dockerfile" ]] ||
      die "sandboxes/coding-agents/Dockerfile not found in ${ROOT}; omit --build-base to mirror public GHCR session-base or pass --image <ref-or-tar>"
    need_cmd docker
    log "building ${repo}:${tag} OCI tarball (linux/amd64)"
    docker buildx build --platform linux/amd64 --provenance=false \
      --output "type=oci,dest=${tar_path}" "$ROOT/sandboxes/coding-agents" >&2
    printf '%s\n' "$tar_path"
    return 0
  fi

  (( ! no_build )) ||
    die "install-session-image: --no-build cannot be combined with --with-addons or --addons-only"
  local addons_df="" addons_ctx=""
  addons_df="$(_find_addons_dockerfile)" ||
    die "Dockerfile.addons not found under ${ROOT}/sandboxes/coding-agents or ${ROOT}/docker"
  addons_ctx="$(dirname "$addons_df")"
  need_cmd docker
  log "building addon target '${mode}' (${repo}:${tag}) OCI tarball (linux/amd64) from ${addons_df}"
  docker buildx build --platform linux/amd64 --provenance=false \
    --target "$mode" -f "$addons_df" \
    --output "type=oci,dest=${tar_path}" "$addons_ctx" >&2
  printf '%s\n' "$tar_path"
}

_patch_portal_session_images() {
  local ctx="$1" session_img="$2" chrome_img="$3" agents_img="$4"
  if [[ -z "$session_img" && -z "$chrome_img" && -z "$agents_img" ]]; then
    return 0
  fi
  local cur_cm="" already_synced=""
  cur_cm="$(kubectl --context "$ctx" -n lots-cp get configmap portal-settings -o json 2>/dev/null || true)"
  if [[ -n "$cur_cm" ]]; then
    already_synced="$(python3 -c '
import json, sys
s_img, c_img, a_img = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    data = (json.loads(sys.stdin.read()) or {}).get("data") or {}
except Exception:
    data = {}
checks = []
if s_img:
    checks.append(data.get("SESSION_IMAGE") == s_img)
if c_img:
    checks.append(data.get("SESSION_ADDON_CHROME_IMAGE") == c_img)
if a_img:
    checks.append(data.get("SESSION_ADDON_AGENTS_IMAGE") == a_img)
print("1" if checks and all(checks) else "0")
' "$session_img" "$chrome_img" "$agents_img" <<<"$cur_cm")"
  fi
  if [[ "$already_synced" == "1" ]]; then
    log "ConfigMap/portal-settings already matches installed session image(s); skipping Portal restart"
    return 0
  fi
  local cm_patch=""
  cm_patch="$(python3 - "$session_img" "$chrome_img" "$agents_img" <<'PY'
import json, sys
s_img, c_img, a_img = sys.argv[1], sys.argv[2], sys.argv[3]
data = {}
if s_img:
    data["SESSION_IMAGE"] = s_img
if c_img:
    data["SESSION_ADDON_CHROME_IMAGE"] = c_img
if a_img:
    data["SESSION_ADDON_AGENTS_IMAGE"] = a_img
print(json.dumps({"data": data}))
PY
)"
  log "patching ConfigMap/portal-settings in namespace lots-cp (${ctx})"
  kubectl --context "$ctx" -n lots-cp patch configmap portal-settings --type merge -p "$cm_patch"
  log "restarting Deployment/portal to pick up updated session image settings (${ctx})"
  kubectl --context "$ctx" -n lots-cp rollout restart deployment/portal
  log "waiting for Deployment/portal rollout (${ctx})"
  kubectl --context "$ctx" -n lots-cp rollout status deployment/portal --timeout=180s
}

_cleanup_install_session_image() {
  if [[ -n "${_zot_pf_pid:-}" ]]; then
    kill "$_zot_pf_pid" >/dev/null 2>&1 || true
    wait "$_zot_pf_pid" >/dev/null 2>&1 || true
    _zot_pf_pid=""
  fi
  if [[ -n "${_zot_work_dir:-}" ]]; then
    rm -rf "$_zot_work_dir"
    _zot_work_dir=""
  fi
}

cmd_install_session_image() {
  local tag="${SESSION_IMAGE_TAG:-v10}" with_addons_explicit=0 no_addons_explicit=0
  local addons_only=0 force_session_tag=0 build_base=0
  local image_arg="" repo="golden/session-base" ctx="${CP_CONTEXT:-}"
  local no_build=0 skip_if_exists=0 best_effort_addons=0 dry_run=0
  while (( $# > 0 )); do
    case "$1" in
      --tag)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "install-session-image: --tag requires a value"
        tag="$2"; shift 2 ;;
      --tag=*)
        tag="${1#--tag=}"
        [[ -n "$tag" ]] || die "install-session-image: --tag requires a value"
        shift ;;
      --force-session-tag) force_session_tag=1; shift ;;
      --with-addons) with_addons_explicit=1; shift ;;
      --no-addons) no_addons_explicit=1; shift ;;
      --addons-only) addons_only=1; shift ;;
      --build-base) build_base=1; shift ;;
      --image)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "install-session-image: --image requires a value"
        image_arg="$2"; shift 2 ;;
      --image=*)
        image_arg="${1#--image=}"
        [[ -n "$image_arg" ]] || die "install-session-image: --image requires a value"
        shift ;;
      --repo)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "install-session-image: --repo requires a value"
        repo="$2"; shift 2 ;;
      --repo=*)
        repo="${1#--repo=}"
        [[ -n "$repo" ]] || die "install-session-image: --repo requires a value"
        shift ;;
      --context)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "install-session-image: --context requires a value"
        ctx="$2"; shift 2 ;;
      --context=*)
        ctx="${1#--context=}"
        [[ -n "$ctx" ]] || die "install-session-image: --context requires a value"
        shift ;;
      --no-build) no_build=1; shift ;;
      --skip-if-exists) skip_if_exists=1; shift ;;
      --best-effort-addons) best_effort_addons=1; shift ;;
      --dry-run) dry_run=1; shift ;;
      -h|--help) usage; return 0 ;;
      *) die "install-session-image: unknown argument: $1" ;;
    esac
  done

  validate_session_image_tag "$tag"
  _validate_golden_repo "install-session-image" "$repo"
  if (( with_addons_explicit && no_addons_explicit )); then
    die "install-session-image: cannot combine --with-addons and --no-addons"
  fi
  if (( with_addons_explicit && addons_only )); then
    die "install-session-image: cannot combine --with-addons and --addons-only"
  fi
  if (( no_addons_explicit && addons_only )); then
    die "install-session-image: cannot combine --no-addons and --addons-only"
  fi
  if (( addons_only )) && [[ -n "$image_arg" ]]; then
    die "install-session-image: cannot combine --addons-only with --image"
  fi
  if (( addons_only && build_base )); then
    die "install-session-image: cannot combine --addons-only with --build-base"
  fi
  if (( build_base )) && [[ -n "$image_arg" ]]; then
    die "install-session-image: cannot combine --build-base with --image"
  fi
  if (( no_build && build_base )); then
    die "install-session-image: cannot combine --no-build with --build-base"
  fi
  if (( no_build )) && (( with_addons_explicit || addons_only )); then
    die "install-session-image: --no-build cannot be combined with --with-addons or --addons-only"
  fi
  if [[ -n "$image_arg" ]]; then
    _validate_safe_arg_token "install-session-image" "--image" "$image_arg"
    if [[ -e "$image_arg" || -L "$image_arg" || "$image_arg" == /* || "$image_arg" == ./* || "$image_arg" == ../* || "$image_arg" == *.tar || "$image_arg" == *.tgz || "$image_arg" == *.tar.gz ]]; then
      [[ ! -L "$image_arg" ]] || die "install-session-image: --image tar must not be a symlink: ${image_arg}"
      [[ -f "$image_arg" && -r "$image_arg" ]] || die "install-session-image: --image tar does not exist or is not readable: ${image_arg}"
    fi
  fi
  [[ -n "$ctx" ]] || die "set CP_CONTEXT or pass --context for install-session-image"
  _validate_safe_arg_token "install-session-image" "--context" "$ctx"

  local addons_cfg="${INSTALL_SESSION_ADDONS:-1}"
  case "$addons_cfg" in
    0|1) ;;
    *) die "install-session-image: invalid INSTALL_SESSION_ADDONS='${addons_cfg}' (must be 0 or 1)" ;;
  esac
  local include_addons=0
  if (( addons_only || with_addons_explicit )); then
    include_addons=1
  elif (( no_addons_explicit || no_build )); then
    include_addons=0
  elif [[ "$repo" != "golden/session-base" ]] || [[ "$addons_cfg" == "0" ]]; then
    include_addons=0
  else
    include_addons=1
  fi

  local upstream_ref=""
  if (( ! addons_only && ! build_base && ! no_build )) && [[ -z "$image_arg" ]]; then
    upstream_ref="$(_resolve_session_base_upstream_image "$tag")"
  fi

  local -a targets=()
  if (( ! addons_only )); then
    targets+=("base:${repo}:SESSION_IMAGE")
  fi
  if (( include_addons )); then
    targets+=("chrome:golden/session-addons-chrome:SESSION_ADDON_CHROME_IMAGE")
    targets+=("agents:golden/session-addons-agents:SESSION_ADDON_AGENTS_IMAGE")
  fi

  if (( dry_run )); then
    local spec mode trepo tkey addons_df_hint="docker/Dockerfile.addons"
    if addons_df_hint="$(_find_addons_dockerfile 2>/dev/null)"; then
      addons_df_hint="${addons_df_hint#"$ROOT/"}"
    else
      addons_df_hint="docker/Dockerfile.addons"
    fi
    log "[dry-run] install-session-image context=${ctx} tag=${tag} targets=${#targets[@]}"
    for spec in "${targets[@]}"; do
      IFS=':' read -r mode trepo tkey <<<"$spec"
      if [[ "$mode" == "base" ]]; then
        if [[ -n "$image_arg" ]]; then
          printf 'source=%s -> push zot.lots-cp.svc.cluster.local:5000/%s:%s (%s)\n' "$image_arg" "$trepo" "$tag" "$tkey"
        elif (( no_build )); then
          printf 'docker save local session-base:%s -> push zot.lots-cp.svc.cluster.local:5000/%s:%s (%s)\n' "$tag" "$trepo" "$tag" "$tkey"
        elif (( build_base )); then
          printf 'docker buildx build --platform linux/amd64 --provenance=false --output type=oci -> push zot.lots-cp.svc.cluster.local:5000/%s:%s (%s)\n' "$trepo" "$tag" "$tkey"
        else
          printf 'oci_push.py --from-registry %s -> mirror zot.lots-cp.svc.cluster.local:5000/%s:%s (%s)\n' "$upstream_ref" "$trepo" "$tag" "$tkey"
        fi
      else
        printf 'docker buildx build --platform linux/amd64 --provenance=false --target %s -f %s --output type=oci -> push zot.lots-cp.svc.cluster.local:5000/%s:%s (%s)\n' "$mode" "$addons_df_hint" "$trepo" "$tag" "$tkey"
      fi
    done
    printf 'kubectl --context %q -n lots-cp port-forward svc/zot <port>:5000 --address 127.0.0.1\n' "$ctx"
    printf 'update %q and patch ConfigMap/portal-settings + Deployment/portal on %q\n' "$STATE_DIR/images.env" "$ctx"
    return 0
  fi

  need_cmd kubectl
  need_cmd python3

  _zot_pf_pid=""
  _zot_work_dir="$(umask 077 && mktemp -d)" ||
    die "install-session-image: failed to create temp work dir"
  chmod 700 "$_zot_work_dir"
  trap '_cleanup_install_session_image' EXIT
  trap '_cleanup_install_session_image; exit 130' INT
  trap '_cleanup_install_session_image; exit 143' TERM
  trap '_cleanup_install_session_image; trap - EXIT INT TERM RETURN' RETURN

  local ca_file="${_zot_work_dir}/cp-ca.crt"
  local pw_file="${_zot_work_dir}/zot-portal.pw"
  local pf_log="${_zot_work_dir}/port-forward.log"
  _fetch_cp_zot_ca "$ctx" "$ca_file"
  _fetch_cp_zot_portal_pw "$ctx" "$pw_file"

  local local_port=""
  local_port="$(_pick_free_local_port)"
  kubectl --context "$ctx" -n lots-cp port-forward svc/zot "${local_port}:5000" --address 127.0.0.1 >/dev/null 2>"$pf_log" &
  _zot_pf_pid="$!"
  if ! _wait_local_tcp "$local_port" "$_zot_pf_pid"; then
    local pf_err=""
    pf_err="$(tr '\n\r' '  ' <"$pf_log" 2>/dev/null || true)"
    die "install-session-image: kubectl port-forward svc/zot failed on ${ctx}: ${pf_err:-timed out}"
  fi

  local session_pinned="" chrome_pinned="" agents_pinned=""
  local spec mode trepo tkey tar_in digest pinned existing_digest chk_rc
  local -a push_args=()
  for spec in "${targets[@]}"; do
    IFS=':' read -r mode trepo tkey <<<"$spec"
    digest=""

    if (( skip_if_exists )) && { [[ "$mode" != "base" ]] || [[ -z "$upstream_ref" ]]; }; then
      chk_rc=0
      existing_digest="$(_zot_check_exists "$local_port" "$ca_file" "$pw_file" "$trepo" "$tag")" || chk_rc=$?
      if (( chk_rc == 0 )); then
        [[ "$existing_digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
          die "install-session-image: unexpected existing Zot digest '${existing_digest}' for ${trepo}:${tag}"
        digest="$existing_digest"
        log "CP Zot already has ${trepo}:${tag}@${digest}; skipping (--skip-if-exists)"
      fi
    fi

    if [[ -z "$digest" ]]; then
      if [[ "$mode" == "base" && -n "$upstream_ref" ]]; then
        log "mirroring ${upstream_ref} -> CP Zot ${trepo}:${tag} (zero-Docker stdlib HTTPS)"
        push_args=(
          --from-registry "$upstream_ref"
          --host 127.0.0.1
          --port "$local_port"
          --server-name zot.lots-cp.svc.cluster.local
          --ca-file "$ca_file"
          --repo "$trepo"
          --tag "$tag"
          --username portal
          --cred-file "$pw_file"
        )
        if [[ -n "${OCI_ALLOWED_REALM_HOSTS:-}" ]]; then
          push_args+=(--allowed-realm-hosts "$OCI_ALLOWED_REALM_HOSTS")
        fi
        if [[ -n "${OCI_ALLOWED_BLOB_REDIRECT_HOSTS:-}" ]]; then
          push_args+=(--allowed-blob-redirect-hosts "$OCI_ALLOWED_BLOB_REDIRECT_HOSTS")
        fi
        if (( skip_if_exists )); then
          push_args+=(--skip-if-exists)
        elif (( ! force_session_tag )); then
          push_args+=(--no-overwrite)
        fi
        digest="$(python3 "$py_oci_push" "${push_args[@]}")"
      else
        if [[ "$mode" != "base" && "$best_effort_addons" == "1" ]]; then
          if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
            warn "Docker is not available on this host; skipped building local proprietary session addons (${trepo}:${tag})."
            if (( ! addons_only )); then
              warn "Golden base image is ready for OSS sessions."
            fi
            warn "To install Chrome, claude, and agy addons from a workstation with Docker, run:"
            warn "  make install-session-addons"
            break
          fi
          if ! _find_addons_dockerfile >/dev/null 2>&1; then
            warn "Dockerfile.addons not found; skipped building local proprietary session addons. Run 'make install-session-addons' from a checkout containing docker/Dockerfile.addons."
            break
          fi
        fi

        local use_remote_image=0
        if [[ "$mode" == "base" && -n "$image_arg" && ! -f "$image_arg" ]]; then
          if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
            use_remote_image=1
          fi
        fi

        if (( use_remote_image )); then
          log "mirroring ${image_arg} -> CP Zot ${trepo}:${tag} (zero-Docker stdlib HTTPS)"
          push_args=(
            --from-registry "$image_arg"
            --host 127.0.0.1
            --port "$local_port"
            --server-name zot.lots-cp.svc.cluster.local
            --ca-file "$ca_file"
            --repo "$trepo"
            --tag "$tag"
            --username portal
            --cred-file "$pw_file"
          )
          if [[ -n "${OCI_ALLOWED_REALM_HOSTS:-}" ]]; then
            push_args+=(--allowed-realm-hosts "$OCI_ALLOWED_REALM_HOSTS")
          fi
          if [[ -n "${OCI_ALLOWED_BLOB_REDIRECT_HOSTS:-}" ]]; then
            push_args+=(--allowed-blob-redirect-hosts "$OCI_ALLOWED_BLOB_REDIRECT_HOSTS")
          fi
        else
          tar_in="$(_prepare_session_oci_tar "$mode" "${_zot_work_dir}/${mode}.tar" "$tag" "$image_arg" "$no_build" "$trepo")"
          log "pushing ${trepo}:${tag} into CP Zot (verified TLS zot.lots-cp.svc.cluster.local)"
          push_args=(
            --tar "$tar_in"
            --host 127.0.0.1
            --port "$local_port"
            --server-name zot.lots-cp.svc.cluster.local
            --ca-file "$ca_file"
            --repo "$trepo"
            --tag "$tag"
            --username portal
            --cred-file "$pw_file"
          )
        fi
        if (( skip_if_exists )); then
          push_args+=(--skip-if-exists)
        elif (( ! force_session_tag )); then
          push_args+=(--no-overwrite)
        fi
        digest="$(python3 "$py_oci_push" "${push_args[@]}")"
      fi
    fi

    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
      die "install-session-image: unexpected digest '${digest}' pushing ${trepo}:${tag}"
    pinned="zot.lots-cp.svc.cluster.local:5000/${trepo}:${tag}@${digest}"
    log "ready ${pinned}"
    _upsert_images_env_key "$STATE_DIR/images.env" "$tkey" "$pinned"
    case "$tkey" in
      SESSION_IMAGE) session_pinned="$pinned" ;;
      SESSION_ADDON_CHROME_IMAGE) chrome_pinned="$pinned" ;;
      SESSION_ADDON_AGENTS_IMAGE) agents_pinned="$pinned" ;;
    esac
  done

  _cleanup_install_session_image
  if [[ -n "$session_pinned" || -n "$chrome_pinned" || -n "$agents_pinned" ]]; then
    _patch_portal_session_images "$ctx" "$session_pinned" "$chrome_pinned" "$agents_pinned"
    if kubectl --context "$ctx" get namespace lots-sessions >/dev/null 2>&1 && declare -F deploy_session_image_prepull >/dev/null; then
      (
        if [[ -n "$session_pinned" ]]; then SESSION_IMAGE="$session_pinned"; fi
        if [[ -n "$chrome_pinned" ]]; then SESSION_ADDON_CHROME_IMAGE="$chrome_pinned"; fi
        if [[ -n "$agents_pinned" ]]; then SESSION_ADDON_AGENTS_IMAGE="$agents_pinned"; fi
        deploy_session_image_prepull "$ctx"
      )
    fi
    log "installed session image(s) into CP Zot and updated $STATE_DIR/images.env + Deployment/portal"
  fi
}

cmd_build_golden_image() {
  local dockerfile="./Dockerfile" build_ctx="" repo="" tag="v1" plat="linux/amd64"
  local ctx="${CP_CONTEXT:-}" no_push=0 force_session_tag=0 dry_run=0
  while (( $# > 0 )); do
    case "$1" in
      --dockerfile)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build-golden-image: --dockerfile requires a value"
        dockerfile="$2"; shift 2 ;;
      --dockerfile=*)
        dockerfile="${1#--dockerfile=}"
        [[ -n "$dockerfile" ]] || die "build-golden-image: --dockerfile requires a value"
        shift ;;
      --context)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build-golden-image: --context requires a value"
        build_ctx="$2"; shift 2 ;;
      --context=*)
        build_ctx="${1#--context=}"
        [[ -n "$build_ctx" ]] || die "build-golden-image: --context requires a value"
        shift ;;
      --repo)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build-golden-image: --repo requires a value"
        repo="$2"; shift 2 ;;
      --repo=*)
        repo="${1#--repo=}"
        [[ -n "$repo" ]] || die "build-golden-image: --repo requires a value"
        shift ;;
      --tag)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build-golden-image: --tag requires a value"
        tag="$2"; shift 2 ;;
      --tag=*)
        tag="${1#--tag=}"
        [[ -n "$tag" ]] || die "build-golden-image: --tag requires a value"
        shift ;;
      --platform)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build-golden-image: --platform requires a value"
        plat="$2"; shift 2 ;;
      --platform=*)
        plat="${1#--platform=}"
        [[ -n "$plat" ]] || die "build-golden-image: --platform requires a value"
        shift ;;
      --kube-context)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "build-golden-image: --kube-context requires a value"
        ctx="$2"; shift 2 ;;
      --kube-context=*)
        ctx="${1#--kube-context=}"
        [[ -n "$ctx" ]] || die "build-golden-image: --kube-context requires a value"
        shift ;;
      --no-push) no_push=1; shift ;;
      --force-session-tag) force_session_tag=1; shift ;;
      --dry-run) dry_run=1; shift ;;
      -h|--help) usage; return 0 ;;
      *) die "build-golden-image: unknown argument: $1" ;;
    esac
  done

  [[ -n "$repo" ]] || die "build-golden-image: --repo golden/<name> is required"
  _validate_golden_repo "build-golden-image" "$repo"
  validate_session_image_tag "$tag"
  case "$plat" in
    linux/amd64|linux/arm64) ;;
    *) die "build-golden-image: unsupported --platform '${plat}' (must be linux/amd64 or linux/arm64)" ;;
  esac
  if [[ -z "$build_ctx" ]]; then
    build_ctx="$(dirname "$dockerfile")"
  fi
  _validate_safe_arg_token "build-golden-image" "--dockerfile" "$dockerfile"
  _validate_safe_arg_token "build-golden-image" "--context" "$build_ctx"
  [[ ! -L "$dockerfile" ]] || die "build-golden-image: --dockerfile must not be a symlink: ${dockerfile}"
  [[ -f "$dockerfile" && -r "$dockerfile" ]] || die "build-golden-image: --dockerfile does not exist or is not readable: ${dockerfile}"
  [[ ! -L "$build_ctx" ]] || die "build-golden-image: --context must not be a symlink: ${build_ctx}"
  [[ -d "$build_ctx" ]] || die "build-golden-image: --context directory does not exist: ${build_ctx}"
  if (( ! no_push )); then
    [[ -n "$ctx" ]] || die "set CP_CONTEXT or pass --kube-context for build-golden-image"
    _validate_safe_arg_token "build-golden-image" "--kube-context" "$ctx"
  fi

  if (( dry_run )); then
    log "[dry-run] build-golden-image repo=${repo} tag=${tag} platform=${plat} dockerfile=${dockerfile} context=${build_ctx}"
    if (( no_push )); then
      printf 'docker buildx build --platform %s --provenance=false -f %q --load -t %s:%s %q\n' "$plat" "$dockerfile" "$repo" "$tag" "$build_ctx"
    else
      printf 'docker buildx build --platform %s --provenance=false -f %q --output type=oci %q -> push zot.lots-cp.svc.cluster.local:5000/%s:%s\n' "$plat" "$dockerfile" "$build_ctx" "$repo" "$tag"
      printf 'kubectl --context %q -n lots-cp port-forward svc/zot <port>:5000 --address 127.0.0.1\n' "$ctx"
    fi
    return 0
  fi

  need_cmd docker
  if (( no_push )); then
    log "building local custom golden image ${repo}:${tag} (${plat}) from ${dockerfile}"
    docker buildx build --platform "$plat" --provenance=false -f "$dockerfile" --load -t "${repo}:${tag}" "$build_ctx" >&2
    printf '%s:%s\n' "$repo" "$tag"
    return 0
  fi

  need_cmd kubectl
  need_cmd python3

  _zot_pf_pid=""
  _zot_work_dir="$(umask 077 && mktemp -d)" ||
    die "build-golden-image: failed to create temp work dir"
  chmod 700 "$_zot_work_dir"
  trap '_cleanup_install_session_image' EXIT
  trap '_cleanup_install_session_image; exit 130' INT
  trap '_cleanup_install_session_image; exit 143' TERM
  trap '_cleanup_install_session_image; trap - EXIT INT TERM RETURN' RETURN

  local tar_path="${_zot_work_dir}/golden.tar"
  log "building custom golden image ${repo}:${tag} (${plat}) from ${dockerfile}"
  docker buildx build --platform "$plat" --provenance=false -f "$dockerfile" \
    --output "type=oci,dest=${tar_path}" "$build_ctx" >&2

  local ca_file="${_zot_work_dir}/cp-ca.crt"
  local pw_file="${_zot_work_dir}/zot-portal.pw"
  local pf_log="${_zot_work_dir}/port-forward.log"
  _fetch_cp_zot_ca "$ctx" "$ca_file"
  _fetch_cp_zot_portal_pw "$ctx" "$pw_file"

  local local_port=""
  local_port="$(_pick_free_local_port)"
  kubectl --context "$ctx" -n lots-cp port-forward svc/zot "${local_port}:5000" --address 127.0.0.1 >/dev/null 2>"$pf_log" &
  _zot_pf_pid="$!"
  if ! _wait_local_tcp "$local_port" "$_zot_pf_pid"; then
    local pf_err=""
    pf_err="$(tr '\n\r' '  ' <"$pf_log" 2>/dev/null || true)"
    die "build-golden-image: kubectl port-forward svc/zot failed on ${ctx}: ${pf_err:-timed out}"
  fi

  local -a push_args=(
    --tar "$tar_path"
    --host 127.0.0.1
    --port "$local_port"
    --server-name zot.lots-cp.svc.cluster.local
    --ca-file "$ca_file"
    --repo "$repo"
    --tag "$tag"
    --username portal
    --cred-file "$pw_file"
  )
  if (( ! force_session_tag )); then
    push_args+=(--no-overwrite)
  fi
  local digest="" pinned=""
  digest="$(python3 "$py_oci_push" "${push_args[@]}")"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
    die "build-golden-image: unexpected digest '${digest}' pushing ${repo}:${tag}"
  pinned="zot.lots-cp.svc.cluster.local:5000/${repo}:${tag}@${digest}"
  _cleanup_install_session_image
  log "pushed custom golden image: ${pinned}"
  note "Select or promote ${pinned} in Portal Admin -> Golden Images -> Runtime Registry."
  printf '%s\n' "$pinned"
}

cmd_publish_session_base() {
  local tag="${SESSION_IMAGE_TAG:-v10}" image_arg="" force_session_tag=0
  local no_push=0 skip_login=0 dry_run=0
  while (( $# > 0 )); do
    case "$1" in
      --tag)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "publish-session-base: --tag requires a value"
        tag="$2"; shift 2 ;;
      --tag=*)
        tag="${1#--tag=}"
        [[ -n "$tag" ]] || die "publish-session-base: --tag requires a value"
        shift ;;
      --image)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "publish-session-base: --image requires a value"
        image_arg="$2"; shift 2 ;;
      --image=*)
        image_arg="${1#--image=}"
        [[ -n "$image_arg" ]] || die "publish-session-base: --image requires a value"
        shift ;;
      --force-session-tag) force_session_tag=1; shift ;;
      --no-push) no_push=1; shift ;;
      --skip-login) skip_login=1; shift ;;
      --dry-run) dry_run=1; shift ;;
      -h|--help) usage; return 0 ;;
      *) die "publish-session-base: unknown argument: $1" ;;
    esac
  done

  validate_session_image_tag "$tag"
  if (( no_push )); then
    skip_login=1
  fi
  if [[ -n "$image_arg" ]]; then
    _validate_safe_arg_token "publish-session-base" "--image" "$image_arg"
    if [[ -e "$image_arg" || -L "$image_arg" || "$image_arg" == /* || "$image_arg" == ./* || "$image_arg" == ../* || "$image_arg" == *.tar || "$image_arg" == *.tgz || "$image_arg" == *.tar.gz ]]; then
      [[ ! -L "$image_arg" ]] || die "publish-session-base: --image tar must not be a symlink: ${image_arg}"
      [[ -f "$image_arg" && -r "$image_arg" ]] || die "publish-session-base: --image tar does not exist or is not readable: ${image_arg}"
    else
      _validate_oci_ref_token "publish-session-base" "--image" "$image_arg"
    fi
  fi

  IMAGE_REGISTRY="$(resolve_effective_image_registry)"
  IMAGE_REGISTRY="${IMAGE_REGISTRY%/}"
  local repo="${IMAGE_REGISTRY}/session-base"
  local ref="${repo}:${tag}"
  _build_registry="$IMAGE_REGISTRY"
  local oci_source_url=""
  oci_source_url="$(resolve_oci_source_url)"

  if (( dry_run )); then
    log "[dry-run] publish-session-base ref=${ref} source=${image_arg:-sandboxes/coding-agents/Dockerfile} oci_source_url=${oci_source_url:-none}"
    printf 'publish %s -> SESSION_BASE_UPSTREAM_IMAGE in %q\n' "$ref" "$STATE_DIR/images.env"
    return 0
  fi

  need_cmd docker
  ensure_state_dir

  _build_oci_hosts=()
  _build_forbidden_jwks_tmp=""
  _build_publish_images_tmp=""
  _build_relabel_dir=""
  _build_docker_config_tmp=""
  _build_isolated_docker_config=0
  _build_had_docker_config=0
  _build_prev_docker_config=""
  _build_no_push="$no_push"
  trap '_cleanup_cmd_build' EXIT
  trap '_cleanup_cmd_build; exit 130' INT
  trap '_cleanup_cmd_build; exit 143' TERM
  trap '_cleanup_cmd_build; trap - EXIT INT TERM RETURN' RETURN

  if (( ! skip_login )); then
    _setup_isolated_docker_config
    oci_login_registries "$IMAGE_REGISTRY"
  fi

  if [[ -n "$image_arg" ]]; then
    local src_ref="$image_arg"
    if [[ ! -L "$image_arg" && -f "$image_arg" ]]; then
      log "loading ${image_arg} into local Docker daemon"
      local load_out=""
      load_out="$(docker load -i "$image_arg")"
      src_ref="$(printf '%s\n' "$load_out" | awk '/^Loaded image( ID)?:/ { sub(/^Loaded image( ID)?:[[:space:]]*/, ""); print; exit }')"
      [[ -n "$src_ref" ]] || die "publish-session-base: failed to parse loaded image reference from docker load output"
    fi
    _validate_oci_ref_token "publish-session-base" "source image reference" "$src_ref"
    if ! docker image inspect "$src_ref" >/dev/null 2>&1; then
      log "pulling ${src_ref} (linux/amd64)"
      docker pull --platform linux/amd64 "$src_ref" >&2
    fi
    local cur_source_label=""
    cur_source_label="$(docker inspect --format='{{index .Config.Labels "org.opencontainers.image.source"}}' "$src_ref" 2>/dev/null || true)"
    if [[ -n "$oci_source_url" && "$cur_source_label" != "$oci_source_url" ]]; then
      local from_ref="$src_ref"
      if [[ "$from_ref" == sha256:* ]] || [[ "$from_ref" =~ ^[0-9a-f]{12,64}$ ]]; then
        from_ref="lots-session-base-src:${tag}"
        docker tag "$src_ref" "$from_ref"
      fi
      _build_relabel_dir="$(umask 077 && mktemp -d)" || die "publish-session-base: failed to create temp relabel dir"
      printf 'FROM %s\n' "$from_ref" >"${_build_relabel_dir}/Dockerfile"
      log "attaching org.opencontainers.image.source=${oci_source_url} metadata to ${ref} (zero new layers)"
      local relabel_rc=0
      docker buildx build --platform linux/amd64 --provenance=false \
        --label "org.opencontainers.image.source=${oci_source_url}" \
        --load -t "$ref" "$_build_relabel_dir" >&2 || relabel_rc=$?
      rm -rf "$_build_relabel_dir"
      _build_relabel_dir=""
      (( relabel_rc == 0 )) || die "publish-session-base: failed to attach OCI source label to ${ref}"
    else
      docker tag "$src_ref" "$ref"
    fi
  else
    [[ -f "$ROOT/sandboxes/coding-agents/Dockerfile" ]] ||
      die "sandboxes/coding-agents/Dockerfile not found in ${ROOT}; pass --image <ref-or-tar>"
    log "building ${ref} (linux/amd64) from $ROOT/sandboxes/coding-agents"
    local -a bargs=(buildx build --platform linux/amd64 --provenance=false --load -t "$ref")
    if [[ -n "$oci_source_url" ]]; then
      bargs+=(--label "org.opencontainers.image.source=${oci_source_url}")
    fi
    docker "${bargs[@]}" "$ROOT/sandboxes/coding-agents" >&2
  fi

  if (( no_push )); then
    log "--no-push set: locally tagged ${ref}"
    printf '%s\n' "$ref"
    return 0
  fi

  local remote_digest=""
  remote_digest="$(inspect_remote_manifest_digest "$ref")"
  if [[ -n "$remote_digest" ]]; then
    if local_image_has_digest "$ref" "$repo" "$remote_digest"; then
      log "remote ${ref} already matches local digest ${remote_digest}; skipping push"
      _upsert_images_env_key "$STATE_DIR/images.env" SESSION_BASE_UPSTREAM_IMAGE "${ref}@${remote_digest}"
      printf '%s@%s\n' "$ref" "$remote_digest"
      return 0
    fi
    if (( ! force_session_tag )); then
      die "refusing to overwrite existing ${ref} (remote ${remote_digest}): bump --tag or pass --force-session-tag"
    fi
    warn "overwriting existing ${ref} (remote ${remote_digest}) because --force-session-tag was set"
  fi

  log "pushing ${ref}"
  docker push "$ref" >&2
  local pushed_ref="" pinned=""
  pushed_ref="$(resolve_local_repo_digest "$ref" "$repo")"
  pinned="${ref}@${pushed_ref##*@}"
  _upsert_images_env_key "$STATE_DIR/images.env" SESSION_BASE_UPSTREAM_IMAGE "$pinned"
  log "published ${pinned} and recorded SESSION_BASE_UPSTREAM_IMAGE in $STATE_DIR/images.env"
  printf '%s\n' "$pinned"
}

main() {
  local cmd="${1:-help}"
  shift || true
  case "$cmd" in
    install-*|adopt-bundle|enroll-broker)
      if declare -F export_control_plane_url >/dev/null; then
        export_control_plane_url
      fi
      ;;
  esac
  case "$cmd" in
    build) cmd_build "$@" ;;
    publish-session-base) cmd_publish_session_base "$@" ;;
    install-session-image) cmd_install_session_image "$@" ;;
    build-golden-image) cmd_build_golden_image "$@" ;;
    install-seaweedfs) cmd_install_seaweedfs "$@" ;;
    uninstall-seaweedfs) cmd_uninstall_seaweedfs "$@" ;;
    install-portal) cmd_install_portal "$@" ;;
    uninstall-portal) cmd_uninstall_portal "$@" ;;
    install-observability) cmd_install_observability "$@" ;;
    uninstall-observability) cmd_uninstall_observability "$@" ;;
    install-ingress) cmd_install_ingress "$@" ;;
    uninstall-ingress) cmd_uninstall_ingress "$@" ;;
    install-cp|install-control-plane) cmd_install_control_plane "$@" ;;
    uninstall-control-plane) cmd_uninstall_control_plane "$@" ;;
    install-substrate) cmd_install_substrate "$@" ;;
    uninstall-substrate) cmd_uninstall_substrate "$@" ;;
    install-taskd) cmd_install_taskd "$@" ;;
    uninstall-taskd) cmd_uninstall_taskd "$@" ;;
    install-broker-gateway) cmd_install_broker_gateway "$@" ;;
    uninstall-broker-gateway) cmd_uninstall_broker_gateway "$@" ;;
    install-broker) cmd_install_broker "$@" ;;
    uninstall-broker) cmd_uninstall_broker "$@" ;;
    install-local) cmd_install_local "$@" ;;
    uninstall-all) cmd_uninstall_all "$@" ;;
    prepare-broker) cmd_prepare_broker "$@" ;;
    adopt-bundle) cmd_adopt_bundle "$@" ;;
    enroll-broker) cmd_enroll_broker "$@" ;;
    status) cmd_status "$@" ;;
    -h|--help|help) usage ;;
    *) die "unknown command: $cmd (run scripts/platform.sh help)" ;;
  esac
}

resolve_image_registry_host() {
  local reg=""
  reg="$(resolve_effective_image_registry)"
  if [[ -n "$reg" ]]; then
    printf '%s\n' "${reg%%/*}"
  fi
}

build_registry_auth_json() {
  local out_file="$1"
  local pull_user="$2" pull_pass="$3" pull_file="$4" reg_host="$5" atelet_pw_file="$6" include_zot="$7" extra_reg_host="${8:-}"
  PULL_USER="$pull_user" PULL_PASS="$pull_pass" PULL_FILE="$pull_file" \
  REG_HOST="$reg_host" EXTRA_REG_HOST="$extra_reg_host" ATELET_PW_FILE="$atelet_pw_file" OUT_FILE="$out_file" INCLUDE_ZOT="${include_zot:-0}" \
  python3 -c '
import base64, json, os
auths = {}
if os.environ.get("INCLUDE_ZOT") == "1" and os.environ.get("ATELET_PW_FILE"):
    with open(os.environ["ATELET_PW_FILE"], encoding="utf-8") as f:
        atelet_pw = f.read().strip()
    auths["zot.lots-cp.svc.cluster.local:5000"] = {
        "auth": base64.b64encode(f"atelet-pull:{atelet_pw}".encode("utf-8")).decode("utf-8")
    }
pull_user = os.environ.get("PULL_USER", "")
pull_pass = os.environ.get("PULL_PASS", "")
reg_hosts = [h for h in dict.fromkeys((os.environ.get("REG_HOST", ""), os.environ.get("EXTRA_REG_HOST", ""))) if h]
if pull_user and pull_pass and reg_hosts:
    encoded = base64.b64encode(f"{pull_user}:{pull_pass}".encode("utf-8")).decode("utf-8")
    for host in reg_hosts:
        auths[host] = {"auth": encoded}
base = {"auths": auths}
pull_file = os.path.expanduser(os.environ.get("PULL_FILE", ""))
if pull_file and os.path.isfile(pull_file):
    with open(pull_file, encoding="utf-8") as f:
        raw = f.read().strip()
    merged = False
    if raw:
        try:
            ext = json.loads(raw)
        except json.JSONDecodeError:
            ext = None
        if isinstance(ext, dict) and isinstance(ext.get("auths"), dict):
            base["auths"].update(ext["auths"])
            merged = True
        if not merged and pull_user and reg_hosts:
            encoded = base64.b64encode(f"{pull_user}:{raw}".encode("utf-8")).decode("utf-8")
            for host in reg_hosts:
                base["auths"][host] = {"auth": encoded}
with open(os.environ["OUT_FILE"], "w", encoding="utf-8") as f:
    json.dump(base, f)
os.chmod(os.environ["OUT_FILE"], 0o600)
'
}

validate_session_registry_ref() {
  local LC_ALL=C
  local ref="$1"
  if [[ "$ref" == *"://"* || "$ref" == *[[:space:]]* || "$ref" == *[[:cntrl:]]* || \
    "$ref" == *"@"* || "$ref" == *"?"* || "$ref" == *"#"* || "$ref" == *"\\"* || \
    "$ref" == -* ]]; then
    die "SESSION_IMAGE_REGISTRY must not contain a URL scheme, whitespace, control characters, userinfo, '?', '#', backslash, or leading '-'"
  fi
  local host="${ref%%/*}"
  local hname="${host%%:*}"
  if [[ -z "$host" || -z "$hname" ]]; then
    die "SESSION_IMAGE_REGISTRY host must not be empty"
  fi
  if [[ "$host" == *":"* ]]; then
    local port="${host#*:}"
    if [[ "$host" == *":"*":"* || ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( 10#${port} > 65535 )); then
      die "SESSION_IMAGE_REGISTRY host port must be 1..65535"
    fi
  fi
  printf '%s\n' "$host"
}

sync_registry_pull_secrets() {
  local LC_ALL=C
  local ctx="$1"
  local pull_user pull_pass pull_file reg_host ses_reg="" ses_host="" share_ses_host="" extra_reg_host=""
  pull_user="$(config_value IMAGE_PULL_USERNAME)"
  pull_pass="$(config_value IMAGE_PULL_PASSWORD)"
  pull_file="$(config_value IMAGE_PULL_SECRET_FILE)"
  reg_host="$(resolve_image_registry_host)"
  if declare -F resolve_session_image_registry >/dev/null; then
    ses_reg="$(resolve_session_image_registry)"
  elif [[ -n "${SESSION_IMAGE_REGISTRY:-}" ]]; then
    ses_reg="${SESSION_IMAGE_REGISTRY%/}"
  fi
  if [[ -n "$ses_reg" ]]; then
    ses_host="$(validate_session_registry_ref "$ses_reg")"
    share_ses_host="$(config_value IMAGE_PULL_SHARE_SESSION_HOST)"
    case "$share_ses_host" in
      ""|0|1) ;;
      *) die "IMAGE_PULL_SHARE_SESSION_HOST must be 0 or 1" ;;
    esac
    local ses_cmp="${ses_host,,}" reg_cmp="${reg_host,,}"
    ses_cmp="${ses_cmp%:443}"
    reg_cmp="${reg_cmp%:443}"
    if [[ -n "$reg_host" && "$ses_cmp" == "$reg_cmp" ]]; then
      extra_reg_host="$reg_host"
    elif [[ -n "$reg_host" && "$share_ses_host" == "1" ]]; then
      extra_reg_host="$ses_host"
    fi
  fi
  [[ -n "$pull_user" || -n "$pull_file" ]] || return 0
  (
  pull_tmp=""
  trap 'rm -f "${pull_tmp:-}"' EXIT
  trap 'rm -f "${pull_tmp:-}"; exit 130' INT
  trap 'rm -f "${pull_tmp:-}"; exit 143' TERM
  local ns sa sa_list
  pull_tmp="$(umask 077 && mktemp "$STATE_DIR/secrets/.pull-json.XXXXXX")"
  chmod 0600 "$pull_tmp"
  build_registry_auth_json "$pull_tmp" "$pull_user" "$pull_pass" "$pull_file" "$reg_host" "$STATE_DIR/secrets/zot_atelet_pw" 0 "$extra_reg_host"
  for ns in lots-cp lots-builders grafana otel-system otel-logs lots-agent lots-taskd lots-broker-gateway ate-system lots-sessions; do
    kubectl --context "$ctx" get ns "$ns" >/dev/null 2>&1 || continue
    kubectl --context "$ctx" -n "$ns" create secret generic lots-registry-pull \
      --from-file=.dockerconfigjson="$pull_tmp" \
      --type=kubernetes.io/dockerconfigjson \
      --dry-run=client -o yaml |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
    local seed_sas=""
    case "$ns" in
      lots-cp) seed_sas="portal lots-podcert-signer model-gateway ssh-gateway kube-gateway git-gateway build-gateway internal-proxy cred-provider lots-updater" ;;
      lots-agent) seed_sas="lots-agent" ;;
      lots-taskd) seed_sas="taskd" ;;
      lots-broker-gateway) seed_sas="broker-gateway internal-proxy" ;;
      lots-sessions) seed_sas="ateworker" ;;
    esac
    for sa in ${seed_sas}; do
      kubectl --context "$ctx" -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1 || \
        kubectl --context "$ctx" -n "$ns" create serviceaccount "$sa" >/dev/null 2>&1 || true
    done
    sa_list="$(kubectl --context "$ctx" -n "$ns" get serviceaccount -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
    for sa in default ${sa_list}; do
      kubectl --context "$ctx" -n "$ns" patch serviceaccount "$sa" \
        -p '{"imagePullSecrets": [{"name": "lots-registry-pull"}]}' >/dev/null 2>&1 || true
    done
  done
  rm -f "$pull_tmp"
  pull_tmp=""
  )
}

# _extract_gcp_sa_json MODE SOURCE_FILE OUT_FILE validates a GCP service account
# JSON key (object with "type": "service_account"). MODE is raw-file, b64-file,
# raw-fd3, or b64-fd3. When OUT_FILE is non-empty, writes the raw JSON bytes
# with mode 0600. Never prints secret material to stdout or stderr.
_extract_gcp_sa_json() {
  local mode="$1" src_file="$2" out_file="$3"
  python3 - "$mode" "$src_file" "$out_file" <<'PY'
import base64, json, os, stat, sys

mode, src_file, out_file = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    if mode in ("raw-file", "b64-file"):
        rflags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
        rfd = os.open(src_file, rflags)
        try:
            if not stat.S_ISREG(os.fstat(rfd).st_mode):
                raise ValueError("not a regular file")
            f = os.fdopen(rfd, "rb")
        except Exception:
            os.close(rfd)
            raise
        with f:
            raw = f.read()
    else:
        with os.fdopen(3, "rb") as f:
            raw = f.read()
    raw = raw.strip()
    if not raw:
        sys.exit(1)
    if mode in ("b64-file", "b64-fd3"):
        raw = base64.b64decode(b"".join(raw.split()), validate=True).strip()
    data = json.loads(raw.decode("utf-8"))
except Exception:
    sys.exit(1)

if not isinstance(data, dict) or data.get("type") != "service_account":
    sys.exit(1)

if out_file:
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(out_file, flags, 0o600)
    try:
        os.fchmod(fd, 0o600)
        out = os.fdopen(fd, "wb")
    except Exception:
        os.close(fd)
        raise
    with out:
        out.write(raw)
        if not raw.endswith(b"\n"):
            out.write(b"\n")
PY
}

apply_substrate_otlp_reset_patch() {
  local ctx="$1"
  local patch_file="${broker_substrate_dir}/ate-otlp-reset-patch.yaml"
  [[ -f "$patch_file" ]] || die "missing ${patch_file}"
  local tmp_dir=""
  tmp_dir="$(mktemp -d)"
  python3 "$py_k8s" split-yaml-docs "$patch_file" "$tmp_dir"
  if kubectl --context "$ctx" -n ate-system get deployment/ate-api-server >/dev/null 2>&1; then
    kubectl --context "$ctx" -n ate-system patch deployment ate-api-server \
      --type=strategic --patch-file "$tmp_dir/patch-0.yaml"
  fi
  if kubectl --context "$ctx" -n ate-system get deployment/ate-controller >/dev/null 2>&1; then
    kubectl --context "$ctx" -n ate-system patch deployment ate-controller \
      --type=strategic --patch-file "$tmp_dir/patch-1.yaml"
  fi
  rm -rf "$tmp_dir"
}

ensure_atelet_registry_auth() {
  local ctx="$1"
  kubectl --context "$ctx" get ns ate-system >/dev/null 2>&1 || return 0
  (
  auth_tmp=""
  cri_tmp=""
  addon_tmp=""
  zot_ca_tmp=""
  init_hosts_tmp=""
  trap 'rm -f "${auth_tmp:-}" "${cri_tmp:-}" "${addon_tmp:-}" "${zot_ca_tmp:-}" "${init_hosts_tmp:-}"' EXIT
  trap 'rm -f "${auth_tmp:-}" "${cri_tmp:-}" "${addon_tmp:-}" "${zot_ca_tmp:-}" "${init_hosts_tmp:-}"; exit 130' INT
  trap 'rm -f "${auth_tmp:-}" "${cri_tmp:-}" "${addon_tmp:-}" "${zot_ca_tmp:-}" "${init_hosts_tmp:-}"; exit 143' TERM
  local pull_user pull_pass pull_file reg_host
  pull_user="$(config_value IMAGE_PULL_USERNAME)"
  pull_pass="$(config_value IMAGE_PULL_PASSWORD)"
  pull_file="$(config_value IMAGE_PULL_SECRET_FILE)"
  reg_host="$(resolve_image_registry_host)"

  local sys_ca=""
  if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    sys_ca="/etc/ssl/certs/ca-certificates.crt"
  elif [[ -f /etc/pki/tls/certs/ca-bundle.crt ]]; then
    sys_ca="/etc/pki/tls/certs/ca-bundle.crt"
  elif [[ -f /etc/ssl/cert.pem ]]; then
    sys_ca="/etc/ssl/cert.pem"
  fi
  if [[ -z "$sys_ca" ]]; then
    die "no system CA bundle found for atelet-combined-ca"
  fi
  mkdir -p "$STATE_DIR/tls"
  # ADR-028: colocated clusters (zot_ca_ctx == ctx) pull directly from CP
  # lots-cp/Service/zot backed by cp.podcert.lots.dev/identity
  # (ClusterTrustBundle/cp.podcert.lots.dev:identity:live) and fail closed when
  # absent; remote brokers pull Zot images via CP HTTPS /v2/zot/* and only
  # append optional $STATE_DIR/tls/portal-ca.crt (when present) to sys_ca.
  local zot_ca_ctx="${CP_CONTEXT:-$ctx}"
  if [[ "$zot_ca_ctx" == "$ctx" ]]; then
    zot_ca_tmp="$(mktemp "$STATE_DIR/tls/.zot-ca.XXXXXX")"
    local ctb_name="cp.podcert.lots.dev:identity:live"
    local pem_dash="-----"
    local pem_begin="${pem_dash}BEGIN CERTIFICATE${pem_dash}"
    local pem_end="${pem_dash}END CERTIFICATE${pem_dash}"
    if ! kubectl --context "$zot_ca_ctx" get clustertrustbundle "$ctb_name" -o jsonpath='{.spec.trustBundle}' >"$zot_ca_tmp" 2>/dev/null ||
      ! grep -qF -- "$pem_begin" "$zot_ca_tmp" ||
      ! grep -qF -- "$pem_end" "$zot_ca_tmp"; then
      rm -f "$zot_ca_tmp"
      die "failed to fetch ClusterTrustBundle/${ctb_name} from ${zot_ca_ctx}; refusing to fall back to system CA only"
    fi
    { cat "$sys_ca"; printf '\n'; cat "$zot_ca_tmp"; } >"$STATE_DIR/tls/combined-ca.crt"
    rm -f "$zot_ca_tmp"
  else
    local portal_ca="$STATE_DIR/tls/portal-ca.crt"
    if [[ -e "$portal_ca" || -L "$portal_ca" ]]; then
      [[ ! -L "$portal_ca" && -f "$portal_ca" && -r "$portal_ca" && -s "$portal_ca" ]] ||
        die "portal CA file is empty, symlink, non-regular, or unreadable: ${portal_ca}"
      { cat "$sys_ca"; printf '\n'; cat "$portal_ca"; } >"$STATE_DIR/tls/combined-ca.crt"
    else
      cat "$sys_ca" >"$STATE_DIR/tls/combined-ca.crt"
    fi
  fi
  local prev_ca_rv="" new_ca_rv=""
  prev_ca_rv="$(kubectl --context "$ctx" -n ate-system get configmap atelet-combined-ca -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true)"
  kubectl --context "$ctx" -n ate-system create configmap atelet-combined-ca \
    --from-file=ca-certificates.crt="$STATE_DIR/tls/combined-ca.crt" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  new_ca_rv="$(kubectl --context "$ctx" -n ate-system get configmap atelet-combined-ca -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true)"
  if [[ -n "$new_ca_rv" && "$new_ca_rv" != "$prev_ca_rv" ]]; then
    if kubectl --context "$ctx" -n ate-system get daemonset/atelet >/dev/null 2>&1; then
      kubectl --context "$ctx" -n ate-system rollout restart daemonset/atelet
    fi
  fi

  local zot_pw_file="" include_zot=0
  if [[ "$zot_ca_ctx" == "$ctx" && -f "$STATE_DIR/secrets/zot_atelet_pw" ]]; then
    zot_pw_file="$STATE_DIR/secrets/zot_atelet_pw"
    include_zot=1
  fi
  mkdir -p "$STATE_DIR/secrets"
  auth_tmp="$(umask 077 && mktemp "$STATE_DIR/secrets/.auth-json.XXXXXX")"
  chmod 0600 "$auth_tmp"
  build_registry_auth_json "$auth_tmp" "$pull_user" "$pull_pass" "$pull_file" "$reg_host" "$zot_pw_file" "$include_zot"

  cri_tmp="$(mktemp "$STATE_DIR/.cri-auth.XXXXXX")"
  python3 "$py_k8s" render-template "$ROOT/k8s/prereqs/cri-auth-config.yaml.tmpl" \
    "IMAGE_REGISTRY_HOST=${reg_host}" >"$cri_tmp"
  if [[ "$zot_ca_ctx" != "$ctx" ]]; then
    python3 - "$cri_tmp" <<'PY'
import sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    lines = fh.readlines()
out = []
for ln in lines:
    s = ln.strip()
    if s.startswith("-") and s[1:].strip().strip("\"'") in ("zot.lots-cp.svc.cluster.local:5000", "zot.lots.svc.cluster.local:5000"):
        continue
    out.append(ln)
rendered = "".join(out)
for ln in out:
    code_part = ln.split("#", 1)[0].lower()
    if "zot.lots-cp.svc" in code_part or "zot.lots.svc" in code_part:
        sys.stderr.write("error: forbidden internal zot entry remained in remote cri-auth-config\n")
        sys.exit(1)
with open(path, "w", encoding="utf-8") as fh:
    fh.write(rendered)
PY
  fi
  local LC_ALL=C
  local addon_ns="" addon_b64="" ses_reg="" ses_host="" portal_host="" init_host=""
  if declare -F resolve_session_image_registry >/dev/null; then
    ses_reg="$(resolve_session_image_registry)"
  elif [[ -n "${SESSION_IMAGE_REGISTRY:-}" ]]; then
    ses_reg="${SESSION_IMAGE_REGISTRY%/}"
  fi
  if [[ -n "$ses_reg" ]]; then
    ses_host="$(validate_session_registry_ref "$ses_reg")"
    ses_host="${ses_host,,}"
    ses_host="${ses_host%:443}"
    if [[ -z "$ses_host" || "$ses_host" == *"://"* || "$ses_host" == *: || "$ses_host" == :* ]]; then
      die "SESSION_IMAGE_REGISTRY host contains invalid scheme residue"
    fi
  fi
  if [[ -n "${PORTAL_DOMAIN:-}" ]]; then
    portal_host="${PORTAL_DOMAIN,,}"
    if [[ "$portal_host" == https://* ]]; then
      portal_host="${portal_host#https://}"
    elif [[ "$portal_host" == http://* ]]; then
      portal_host="${portal_host#http://}"
    fi
    portal_host="${portal_host%%[/?#]*}"
    portal_host="${portal_host%:443}"
    if [[ -z "$portal_host" || "$portal_host" == *"://"* || "$portal_host" == "https:" || "$portal_host" == "http:" || "$portal_host" == *: || "$portal_host" == :* ]]; then
      die "PORTAL_DOMAIN must resolve to a valid hostname without scheme residue"
    fi
    if [[ "$portal_host" == *":"* ]]; then
      local _pport="${portal_host#*:}"
      if [[ "$portal_host" == *":"*":"* || ! "$_pport" =~ ^[1-9][0-9]{0,4}$ ]] || (( 10#${_pport} > 65535 )); then
        die "PORTAL_DOMAIN port must be 1..65535"
      fi
    fi
  fi
  local merge_args=(--colocated "$include_zot")
  if [[ -n "$reg_host" ]]; then
    merge_args+=(--reserved-host "$reg_host")
  fi
  if [[ -n "$ses_host" ]]; then
    merge_args+=(--reserved-host "$ses_host")
  fi
  if [[ -n "$portal_host" ]]; then
    merge_args+=(--reserved-host "$portal_host")
  fi
  init_hosts_tmp="$(umask 077 && mktemp "$STATE_DIR/secrets/.init-hosts.XXXXXX")"
  chmod 0600 "$init_hosts_tmp"
  if ! python3 -c '
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    doc = json.load(fh)
auths = doc.get("auths") if isinstance(doc, dict) else None
if not isinstance(auths, dict):
    sys.exit(1)
for k in auths:
    if isinstance(k, str) and k:
        sys.stdout.write(k + "\0")
' "$auth_tmp" >"$init_hosts_tmp"; then
    die "failed to inspect initial registry auth hosts"
  fi
  while IFS= read -r -d '' init_host; do
    if [[ -n "$init_host" ]]; then
      merge_args+=(--reserved-host "$init_host")
    fi
  done <"$init_hosts_tmp"
  rm -f "$init_hosts_tmp"
  init_hosts_tmp=""
  for addon_ns in ate-system lots-agent; do
    addon_b64=""
    if ! addon_b64="$(kubectl --context "$ctx" -n "$addon_ns" get secret lots-broker-addon-registry-auth \
      --ignore-not-found -o 'jsonpath={.data.\.dockerconfigjson}')"; then
      rm -f "$auth_tmp" "$cri_tmp"
      die "failed to inspect ${addon_ns}/Secret/lots-broker-addon-registry-auth on ${ctx}"
    fi
    if [[ -z "${addon_b64//[[:space:]]/}" ]]; then
      if ! addon_b64="$(kubectl --context "$ctx" -n "$addon_ns" get secret lots-broker-addon-registry-auth \
        --ignore-not-found -o 'jsonpath={.data.auth\.json}')"; then
        rm -f "$auth_tmp" "$cri_tmp"
        die "failed to inspect ${addon_ns}/Secret/lots-broker-addon-registry-auth on ${ctx}"
      fi
    fi
    if [[ -n "${addon_b64//[[:space:]]/}" ]]; then
      addon_tmp="$(umask 077 && mktemp "$STATE_DIR/secrets/.addon-auth.XXXXXX")"
      chmod 0600 "$addon_tmp"
      if ! printf '%s' "$addon_b64" | python3 -c 'import base64, sys; sys.stdout.buffer.write(base64.b64decode("".join(sys.stdin.read().split()).encode("ascii"), validate=True))' >"$addon_tmp" 2>/dev/null; then
        rm -f "$auth_tmp" "$cri_tmp" "$addon_tmp"
        die "invalid base64 in ${addon_ns}/Secret/lots-broker-addon-registry-auth on ${ctx}"
      fi
      if ! python3 "$py_k8s" merge-addon-registry-auth "$auth_tmp" "$cri_tmp" "$addon_tmp" "${merge_args[@]}"; then
        rm -f "$auth_tmp" "$cri_tmp" "$addon_tmp"
        die "failed to merge ${addon_ns}/Secret/lots-broker-addon-registry-auth on ${ctx}"
      fi
      rm -f "$addon_tmp"
      addon_tmp=""
    fi
  done
  if ! kubectl --context "$ctx" -n ate-system create secret generic lots-registry-auth \
    --from-file=auth.json="$auth_tmp" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi; then
    exit 1
  fi
  rm -f "$auth_tmp"
  auth_tmp=""
  if ! kubectl --context "$ctx" -n ate-system create configmap lots-cri-auth-config \
    --from-file=config.yaml="$cri_tmp" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi; then
    exit 1
  fi
  rm -f "$cri_tmp"
  cri_tmp=""
  )
}

ensure_registry_credentials() {
  local ctx="$1"

  if declare -F apply_k8s_annotated >/dev/null; then
    apply_k8s_annotated "$ctx" <"$ROOT/k8s/control-plane/namespace.yaml"
  else
    kubectl --context "$ctx" apply -f "$ROOT/k8s/control-plane/namespace.yaml"
  fi
  ensure_secret_file "$STATE_DIR/secrets/s3_zot_access_key" 12
  ensure_secret_file "$STATE_DIR/secrets/s3_zot_secret_key" 24
  ensure_secret_file "$STATE_DIR/secrets/build_gateway_auth_token" 32

  apply_secret_from_files "$ctx" lots-cp zot-s3-creds \
    "access_key=$STATE_DIR/secrets/s3_zot_access_key" \
    "secret_key=$STATE_DIR/secrets/s3_zot_secret_key"

  ensure_k8s_hex_secret "$ctx" lots-cp build-gateway-auth-token token "$STATE_DIR/secrets/build_gateway_auth_token" 32

  # ADR-028: CP Zot gets its leaf cert from cp.podcert.lots.dev/identity
  # PodCert (no static 10-year zot-ca/zot-tls generation). Remove any legacy
  # Secret/zot-ca-key left from pre-ADR-028 installs.
  if ! kubectl --context "$ctx" -n lots-cp delete secret zot-ca-key --ignore-not-found >/dev/null; then
    die "failed to delete legacy secret/zot-ca-key in namespace lots-cp on ${ctx}"
  fi

  if [[ ! -f "$STATE_DIR/secrets/zot_htpasswd" ]]; then
    ensure_secret_file "$STATE_DIR/secrets/zot_portal_pw" 16
    ensure_secret_file "$STATE_DIR/secrets/zot_build_pw" 16
    ensure_secret_file "$STATE_DIR/secrets/zot_atelet_pw" 16
    if command -v htpasswd >/dev/null 2>&1; then
      : >"$STATE_DIR/secrets/zot_htpasswd"
      chmod 0600 "$STATE_DIR/secrets/zot_htpasswd"
      local -a ht_flags=(-nBi)
      local ht_entry ht_user ht_file
      for ht_entry in "portal:zot_portal_pw" "build-gateway:zot_build_pw" "atelet-pull:zot_atelet_pw"; do
        IFS=':' read -r ht_user ht_file <<<"$ht_entry"
        htpasswd "${ht_flags[@]}" "$ht_user" <"$STATE_DIR/secrets/$ht_file"
      done >>"$STATE_DIR/secrets/zot_htpasswd"
    else
      SECRETS_DIR="$STATE_DIR/secrets" python3 -c '
import bcrypt, os
sdir = os.environ["SECRETS_DIR"]
entries = [
    ("portal", os.path.join(sdir, "zot_portal_pw")),
    ("build-gateway", os.path.join(sdir, "zot_build_pw")),
    ("atelet-pull", os.path.join(sdir, "zot_atelet_pw")),
]
out = os.path.join(sdir, "zot_htpasswd")
with open(out, "w", encoding="utf-8") as f:
    for user, path in entries:
        with open(path, encoding="utf-8") as pf:
            pw = pf.read().strip()
        h = bcrypt.hashpw(pw.encode("utf-8"), bcrypt.gensalt()).decode("utf-8")
        f.write(f"{user}:{h}\n")
os.chmod(out, 0o600)
' || die "failed to generate zot htpasswd (install apache2-utils or python3-bcrypt)"
    fi
  fi
  kubectl --context "$ctx" -n lots-cp create secret generic zot-auth \
    --from-file=htpasswd="$STATE_DIR/secrets/zot_htpasswd" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  kubectl --context "$ctx" -n lots-cp create secret generic zot-portal-auth \
    --from-file=portal-password="$STATE_DIR/secrets/zot_portal_pw" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  kubectl --context "$ctx" -n lots-cp create secret generic zot-build-gateway-auth \
    --from-file=build-gateway-password="$STATE_DIR/secrets/zot_build_pw" \
    --dry-run=client -o yaml |
    if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  if [[ -f "$STATE_DIR/secrets/zot_atelet_pw" ]]; then
    kubectl --context "$ctx" -n lots-cp create secret generic zot-atelet-auth \
      --from-file=atelet-password="$STATE_DIR/secrets/zot_atelet_pw" \
      --dry-run=client -o yaml |
      if declare -F apply_k8s_annotated >/dev/null; then apply_k8s_annotated "$ctx"; else kubectl --context "$ctx" apply -f -; fi
  fi

  ensure_atelet_registry_auth "$ctx"
  sync_registry_pull_secrets "$ctx"
}

main "$@"
