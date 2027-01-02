#!/usr/bin/env bash
# Reference example ONLY (not part of the ADR-020 scripts/ installer).
# Bootstraps a lean single-node baremetal kubeadm v1.37+ cluster with host
# containerd (CRI + SystemdCgroup=true, coexisting safely with docker.service),
# Cilium eBPF (kubeProxyReplacement=true, no Hubble), SHA-256 verified
# metrics-server, hardened local-path-provisioner, non-sudo local-user kubectl,
# and checkpoint/resume. Leaves /dev/kvm untouched (default 0660) so lots-agent
# handles Substrate host-prep automatically on adoption (ADR-041).
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${LOTS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../../.." && pwd)}"

readonly STATE_DIR="/var/lib/lots-kubeadm-bootstrap"
readonly CHECKPOINT_FILE="${STATE_DIR}/checkpoint"
readonly LOG_DIR="/var/log/lots-kubeadm-bootstrap"
readonly PROFILE_KUBECONFIG="/etc/profile.d/lots-kubeconfig.sh"
readonly STEPS=(
  "01_preflight"
  "02_prereqs"
  "03_system"
  "04_containerd"
  "05_kubernetes"
  "06_kubeadm_init"
  "07_kubeconfig"
  "08_cilium"
  "09_metrics_server"
  "10_storage_and_verify"
)

STATUS_ONLY=0
RESET_CHECKPOINTS=0
FROM_STEP=""
LOG_FILE=""

log_info() { printf '[INFO] %s %s\n' "$(date '+%H:%M:%S')" "$*"; }
log_ok()   { printf '[OK]   %s %s\n' "$(date '+%H:%M:%S')" "$*"; }
log_warn() { printf '[WARN] %s %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
log_err()  { printf '[ERR]  %s %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die() {
  log_err "$*"
  if [[ -n "${LOG_FILE}" ]]; then
    log_err "log file: ${LOG_FILE}"
    log_info "re-run 'sudo $0' to resume from the last completed checkpoint"
  fi
  exit 1
}

show_usage() {
  cat <<'EOF'
Usage: sudo ./install.sh [OPTIONS]

Bootstrap a lean single-node baremetal kubeadm v1.37+ cluster ready for Lots
(Debian 12+ / Ubuntu 22.04+ with 1:1 parity against k3s-local-bootstrap).

Options:
  --status             Print cluster health summary and exit
  --from-step <STEP>   Resume starting at STEP (01_preflight .. 10_storage_and_verify)
  --reset-checkpoints  Clear saved checkpoints before running
  -h, --help           Show this help message

Environment overrides:
  NODE_IP              Non-loopback IPv4 node address (auto-detected by default)
  NODE_NAME            RFC 1123 node name (default: lowercased hostname -f)
  TARGET_USER          Non-root local user for ~/.kube/config (default: SUDO_USER)
  DISABLE_SWAP         1 to run swapoff -a without editing /etc/fstab (default: 1)
  SKIP_RESOURCE_CHECK  1 to skip minimum 2 CPU / 1800 MB RAM check (default: 0)
  LOTS_REPO_ROOT       Override Lots repository root for versions.env / stack.env / k8s/prereqs
EOF
}

step_index() {
  local target="$1" i
  for i in "${!STEPS[@]}"; do
    if [[ "${STEPS[$i]}" == "${target}" ]]; then
      printf '%s' "${i}"
      return 0
    fi
  done
  return 1
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --status)
        STATUS_ONLY=1
        shift
        ;;
      --reset-checkpoints)
        RESET_CHECKPOINTS=1
        shift
        ;;
      --from-step)
        [[ $# -ge 2 ]] || die "--from-step requires a step name"
        FROM_STEP="$2"
        step_index "${FROM_STEP}" >/dev/null || die "unknown step '${FROM_STEP}' (valid: ${STEPS[*]})"
        shift 2
        ;;
      -h|--help)
        show_usage
        exit 0
        ;;
      *)
        log_err "unknown option: $1"
        show_usage >&2
        exit 2
        ;;
    esac
  done
}

validate_regex() {
  local label="$1" value="$2" pattern="$3"
  if [[ ! "${value}" =~ ${pattern} ]]; then
    die "invalid ${label}: ${value}"
  fi
}

validate_ipv4() {
  local label="$1" ip="$2" allow_special="${3:-0}" o1 o2 o3 o4
  validate_regex "${label}" "${ip}" '^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$'
  o1=$((10#${BASH_REMATCH[1]}))
  o2=$((10#${BASH_REMATCH[2]}))
  o3=$((10#${BASH_REMATCH[3]}))
  o4=$((10#${BASH_REMATCH[4]}))
  if (( o1 > 255 || o2 > 255 || o3 > 255 || o4 > 255 )); then
    die "invalid ${label} (octet > 255): ${ip}"
  fi
  if (( allow_special == 0 )); then
    if (( o1 == 0 || o1 == 127 || o1 >= 224 || (o1 == 169 && o2 == 254) )); then
      die "${label} must be a non-loopback, non-link-local unicast IPv4 address (got ${ip})"
    fi
  fi
}

validate_cidr() {
  local label="$1" cidr="$2" ip prefix
  validate_regex "${label}" "${cidr}" '^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})/([0-9]{1,2})$'
  ip="${BASH_REMATCH[1]}"
  prefix=$((10#${BASH_REMATCH[2]}))
  validate_ipv4 "${label}" "${ip}" 1
  if (( prefix < 8 || prefix > 30 )); then
    die "invalid ${label} prefix length (expected /8../30): ${cidr}"
  fi
}

read_pin() {
  local key="$1" file="$2" val
  [[ -f "${file}" && -r "${file}" ]] || die "required file not readable: ${file}"
  val="$(awk -F= -v k="${key}" '$1==k {sub(/^[^=]*=/, ""); sub(/\r$/, ""); print; exit}' "${file}")"
  [[ -n "${val}" ]] || die "missing ${key} in ${file}"
  printf '%s' "${val}"
}

check_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "this script must be run as root (use sudo)"
  fi
}

init_state_and_logging() {
  [[ ! -L "${STATE_DIR}" ]] || die "refusing symlink state dir: ${STATE_DIR}"
  [[ ! -L "${LOG_DIR}" ]] || die "refusing symlink log dir: ${LOG_DIR}"
  install -d -o 0 -g 0 -m 0700 "${STATE_DIR}" "${LOG_DIR}"
  LOG_FILE="${LOG_DIR}/install-$(date +%Y%m%d-%H%M%S).log"
  install -o 0 -g 0 -m 0600 /dev/null "${LOG_FILE}"
  exec > >(tee -a "${LOG_FILE}") 2>&1
}

on_error() {
  local exit_code="$1" line_no="$2"
  trap - ERR
  log_err "failed at line ${line_no} (exit ${exit_code})"
  if [[ -n "${LOG_FILE}" ]]; then
    log_err "log file: ${LOG_FILE}"
  fi
  log_info "re-run 'sudo $0' to resume from the last completed checkpoint"
  exit "${exit_code}"
}

save_checkpoint() {
  local step="$1"
  [[ ! -L "${CHECKPOINT_FILE}" ]] || die "refusing symlink checkpoint file: ${CHECKPOINT_FILE}"
  (
    umask 077
    printf '%s\n' "${step}" >"${CHECKPOINT_FILE}"
  )
  log_info "checkpoint saved: ${step}"
}

get_last_checkpoint() {
  if [[ -f "${CHECKPOINT_FILE}" && ! -L "${CHECKPOINT_FILE}" ]]; then
    tr -d '\r\n' <"${CHECKPOINT_FILE}"
  fi
}

clear_checkpoint() {
  rm -f "${CHECKPOINT_FILE}"
}

retry() {
  local max_attempts="$1" delay="$2" attempt=1
  shift 2
  while (( attempt <= max_attempts )); do
    if "$@"; then
      return 0
    fi
    log_warn "attempt ${attempt}/${max_attempts} failed; retrying in ${delay}s..."
    sleep "${delay}"
    (( attempt++ ))
  done
  log_err "command failed after ${max_attempts} attempts: $*"
  return 1
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  printf 'amd64' ;;
    aarch64|arm64) printf 'arm64' ;;
    *) die "unsupported CPU architecture: $(uname -m) (supported: amd64, arm64)" ;;
  esac
}

detect_node_ip() {
  local ip=""
  if command -v ip >/dev/null 2>&1; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}' || true)"
  fi
  if [[ -z "${ip}" ]] && command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  [[ -n "${ip}" ]] || die "failed to auto-detect NODE_IP; set NODE_IP=<ipv4> explicitly"
  printf '%s' "${ip}"
}

detect_node_name() {
  local raw
  raw="$(hostname -f 2>/dev/null || hostname)"
  printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]'
}

resolve_target_user() {
  local candidate="${TARGET_USER:-${SUDO_USER:-}}" entry
  TARGET_USER=""
  TARGET_HOME=""
  TARGET_UID=""
  TARGET_GID=""
  if [[ -z "${candidate}" || "${candidate}" == "root" ]]; then
    return 0
  fi
  validate_regex "TARGET_USER" "${candidate}" '^[a-z_][a-z0-9_-]*[$]?$'
  entry="$(getent passwd -- "${candidate}" || true)"
  [[ -n "${entry}" ]] || die "TARGET_USER ${candidate} does not exist"
  TARGET_USER="${candidate}"
  TARGET_UID="$(printf '%s' "${entry}" | cut -d: -f3)"
  TARGET_GID="$(printf '%s' "${entry}" | cut -d: -f4)"
  TARGET_HOME="$(printf '%s' "${entry}" | cut -d: -f6)"
  validate_regex "TARGET_UID" "${TARGET_UID}" '^[0-9]+$'
  validate_regex "TARGET_GID" "${TARGET_GID}" '^[0-9]+$'
  [[ -n "${TARGET_HOME}" && "${TARGET_HOME}" != "/" && -d "${TARGET_HOME}" && ! -L "${TARGET_HOME}" ]] \
    || die "home directory for ${TARGET_USER} is invalid or a symlink: ${TARGET_HOME}"
}

check_kernel_version() {
  local kver="$1" kmaj kmin
  if [[ "${kver}" =~ ^([0-9]+)\.([0-9]+) ]]; then
    kmaj=$((10#${BASH_REMATCH[1]}))
    kmin=$((10#${BASH_REMATCH[2]}))
    if (( kmaj < 6 || (kmaj == 6 && kmin < 8) )); then
      log_warn "kernel ${kver} is older than 6.8 (Lots Agent Substrate microVMs require Linux >= 6.8)"
    fi
  else
    log_warn "could not parse kernel version '${kver}'; Lots microVMs require Linux >= 6.8"
  fi
}

patch_containerd_config_file() {
  local cfg_path="$1"
  python3 - "${cfg_path}" <<'PY'
import re
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    text = fh.read()

CRI_PLUGINS = {
    "cri",
    "io.containerd.grpc.v1.cri",
    "io.containerd.cri.v1.runtime",
}

def scrub_disabled(match):
    items = [item.strip() for item in match.group(1).split(",") if item.strip()]
    kept = [item for item in items if item.strip("\"'") not in CRI_PLUGINS]
    return f"disabled_plugins = [{', '.join(kept)}]"

text = re.sub(r"(?m)^\s*disabled_plugins\s*=\s*\[([^\]]*)\]", scrub_disabled, text)

if re.search(r"(?m)^\s*SystemdCgroup\s*=\s*(?:true|false)(?:\s*#.*)?$", text):
    text = re.sub(
        r"(?m)^(\s*SystemdCgroup\s*=\s*)false(\s*(?:#.*)?)$",
        r"\1true\2",
        text,
    )
else:
    raise SystemExit("error: SystemdCgroup key not found in /etc/containerd/config.toml; inspect containerd config")

with open(path, "w", encoding="utf-8") as fh:
    fh.write(text)
PY
}

patch_metrics_server_manifest() {
  local src_path="$1" dst_path="$2"
  python3 - "${src_path}" "${dst_path}" <<'PY'
import re
import sys

src, dst = sys.argv[1], sys.argv[2]
with open(src, "r", encoding="utf-8") as fh:
    text = fh.read()

# Idempotently normalize metrics-server Deployment args before a single kubectl apply,
# avoiding an intermediate broken ReplicaSet on re-runs.
preferred_re = re.compile(r"(?m)^([ \t]*-[ \t]*)--kubelet-preferred-address-types=.*$")
if not preferred_re.search(text):
    raise SystemExit("error: --kubelet-preferred-address-types flag not found in metrics-server components.yaml")

text = preferred_re.sub(r"\1--kubelet-preferred-address-types=InternalIP", text, count=1)

if "--kubelet-insecure-tls" not in text:
    text = re.sub(
        r"(?m)^([ \t]*-[ \t]*--kubelet-preferred-address-types=InternalIP\n)",
        lambda m: m.group(1) + re.match(r"^[ \t]*-[ \t]*", m.group(1)).group(0) + "--kubelet-insecure-tls\n",
        text,
        count=1,
    )

with open(dst, "w", encoding="utf-8") as fh:
    fh.write(text)
PY
}

load_pins_and_defaults() {
  local versions_file="${REPO_ROOT}/versions.env"
  local stack_file="${REPO_ROOT}/stack.env"

  ARCH="$(detect_arch)"
  KUBERNETES_VERSION="$(read_pin KUBERNETES_VERSION "${versions_file}")"
  CILIUM_VERSION="$(read_pin CILIUM_VERSION "${versions_file}")"
  CILIUM_CLI_VERSION="$(read_pin CILIUM_CLI_VERSION "${versions_file}")"
  if [[ "${ARCH}" == "amd64" ]]; then
    CILIUM_CLI_SHA256="$(read_pin CILIUM_CLI_LINUX_AMD64_SHA256 "${versions_file}")"
  else
    CILIUM_CLI_SHA256="$(read_pin CILIUM_CLI_LINUX_ARM64_SHA256 "${versions_file}")"
  fi
  METRICS_SERVER_VERSION="$(read_pin METRICS_SERVER_VERSION "${versions_file}")"
  METRICS_SERVER_COMPONENTS_SHA256="$(read_pin METRICS_SERVER_COMPONENTS_SHA256 "${versions_file}")"
  LOCAL_PATH_PROVISIONER_IMAGE="$(read_pin LOCAL_PATH_PROVISIONER_IMAGE "${versions_file}")"
  LOCAL_PATH_HELPER_IMAGE="$(read_pin LOCAL_PATH_HELPER_IMAGE "${versions_file}")"
  CLUSTER_POD_CIDR="$(read_pin CLUSTER_POD_CIDR "${stack_file}")"
  CLUSTER_SERVICE_CIDR="$(read_pin CLUSTER_SERVICE_CIDR "${stack_file}")"

  NODE_IP="${NODE_IP:-$(detect_node_ip)}"
  NODE_NAME="${NODE_NAME:-$(detect_node_name)}"
  DISABLE_SWAP="${DISABLE_SWAP:-1}"
  SKIP_RESOURCE_CHECK="${SKIP_RESOURCE_CHECK:-0}"
  resolve_target_user

  validate_regex "KUBERNETES_VERSION" "${KUBERNETES_VERSION}" '^v[0-9]+\.[0-9]+\.[0-9]+$'
  validate_regex "CILIUM_VERSION" "${CILIUM_VERSION}" '^v[0-9]+\.[0-9]+\.[0-9]+$'
  validate_regex "CILIUM_CLI_VERSION" "${CILIUM_CLI_VERSION}" '^v[0-9]+\.[0-9]+\.[0-9]+$'
  validate_regex "CILIUM_CLI_SHA256" "${CILIUM_CLI_SHA256}" '^[0-9a-f]{64}$'
  validate_regex "METRICS_SERVER_VERSION" "${METRICS_SERVER_VERSION}" '^v[0-9]+\.[0-9]+\.[0-9]+$'
  validate_regex "METRICS_SERVER_COMPONENTS_SHA256" "${METRICS_SERVER_COMPONENTS_SHA256}" '^[0-9a-f]{64}$'
  validate_regex "LOCAL_PATH_PROVISIONER_IMAGE" "${LOCAL_PATH_PROVISIONER_IMAGE}" '^[a-zA-Z0-9._:/-]+:[^[:space:]@]+@sha256:[0-9a-f]{64}$'
  validate_regex "LOCAL_PATH_HELPER_IMAGE" "${LOCAL_PATH_HELPER_IMAGE}" '^[a-zA-Z0-9._:/-]+:[^[:space:]@]+@sha256:[0-9a-f]{64}$'
  validate_cidr "CLUSTER_POD_CIDR" "${CLUSTER_POD_CIDR}"
  validate_cidr "CLUSTER_SERVICE_CIDR" "${CLUSTER_SERVICE_CIDR}"
  validate_ipv4 "NODE_IP" "${NODE_IP}" 0
  validate_regex "NODE_NAME" "${NODE_NAME}" '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$'
  (( ${#NODE_NAME} <= 253 )) || die "NODE_NAME exceeds 253 characters: ${NODE_NAME}"

  K8S_VER_NO_V="${KUBERNETES_VERSION#v}"
  K8S_MINOR="v${K8S_VER_NO_V%.*}"
}

show_status() {
  local kubelet_state containerd_state
  if [[ -z "${KUBECONFIG:-}" ]]; then
    if [[ -r /etc/kubernetes/admin.conf ]]; then
      export KUBECONFIG="/etc/kubernetes/admin.conf"
    elif [[ -r "${HOME}/.kube/config" ]]; then
      export KUBECONFIG="${HOME}/.kube/config"
    fi
  fi
  kubelet_state="$(systemctl is-active kubelet 2>/dev/null || true)"
  containerd_state="$(systemctl is-active containerd 2>/dev/null || true)"
  log_info "kubelet: ${kubelet_state:-inactive} | containerd: ${containerd_state:-inactive}"
  kubectl get nodes -o wide || true
  kubectl top nodes 2>/dev/null || log_warn "kubectl top nodes not ready yet"
  kubectl get storageclass || true
  if command -v cilium >/dev/null 2>&1; then
    cilium status --brief || true
  fi
  kubectl api-resources --api-group=certificates.k8s.io || true
}

step_01_preflight() {
  log_info "[1/10] Running pre-flight checks..."
  [[ "$(uname -s)" == "Linux" ]] || die "this bootstrap example supports Linux only"
  command -v apt-get >/dev/null 2>&1 || die "this kubeadm example supports Debian/Ubuntu (apt-get required)"
  if systemctl is-active --quiet k3s 2>/dev/null; then
    die "k3s.service is active (existing K3s cluster detected); uninstall it first"
  fi
  for req_file in \
    "${SCRIPT_DIR}/kubeadm-config.yaml.tmpl" \
    "${REPO_ROOT}/k8s/prereqs/modules-k8s.conf" \
    "${REPO_ROOT}/k8s/prereqs/sysctl-k8s.conf" \
    "${REPO_ROOT}/k8s/prereqs/local-path-provisioner.yaml.tmpl"; do
    [[ -f "${req_file}" ]] || die "missing required file: ${req_file}"
  done

  if [[ "${SKIP_RESOURCE_CHECK}" != "1" ]]; then
    local total_mem cpu_count
    if command -v free >/dev/null 2>&1; then
      total_mem="$(free -m | awk '/^Mem:/{print $2}')"
      if [[ ! "${total_mem}" =~ ^[0-9]+$ ]] || (( total_mem < 1800 )); then
        die "minimum 1800 MB RAM required (found ${total_mem:-unknown} MB; set SKIP_RESOURCE_CHECK=1 to override)"
      fi
    fi
    cpu_count="$(nproc)"
    (( cpu_count >= 2 )) || die "minimum 2 CPUs required (found ${cpu_count}; set SKIP_RESOURCE_CHECK=1 to override)"
  fi

  check_kernel_version "$(uname -r)"
  log_ok "pre-flight passed (arch=${ARCH}, node=${NODE_NAME}, ip=${NODE_IP}, k8s=${KUBERNETES_VERSION})"
}

step_02_prereqs() {
  log_info "[2/10] Installing minimal OS prerequisites..."
  export DEBIAN_FRONTEND=noninteractive
  retry 3 5 apt-get update -qq
  retry 3 5 apt-get install -y -qq \
    apt-transport-https \
    ca-certificates \
    curl \
    gettext-base \
    gnupg \
    ipset \
    iptables \
    python3 \
    socat \
    conntrack
  log_ok "OS prerequisites installed"
}

step_03_system() {
  log_info "[3/10] Configuring kernel modules, sysctl, and swap (leaving /dev/kvm untouched)..."
  if [[ "${DISABLE_SWAP}" == "1" ]]; then
    swapoff -a || log_warn "swapoff -a returned non-zero (kubelet failSwapOn=false remains active)"
  fi
  install -d -m 0755 /etc/modules-load.d /etc/sysctl.d
  install -m 0644 "${REPO_ROOT}/k8s/prereqs/modules-k8s.conf" /etc/modules-load.d/k8s.conf
  install -m 0644 "${REPO_ROOT}/k8s/prereqs/sysctl-k8s.conf" /etc/sysctl.d/99-k8s.conf
  modprobe overlay
  modprobe br_netfilter
  sysctl --system >/dev/null
  log_ok "kernel modules and sysctl configured (/dev/kvm left at default for lots-agent ADR-041 prep)"
}

step_04_containerd() {
  log_info "[4/10] Configuring host containerd (CRI enabled, SystemdCgroup=true, docker.service safe)..."
  if ! command -v containerd >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    retry 3 5 apt-get install -y -qq containerd
  else
    log_info "using existing host containerd ($(containerd --version 2>/dev/null || echo detected))"
  fi

  install -d -m 0755 /etc/containerd
  local orig_mode="0644"
  if [[ -f /etc/containerd/config.toml && ! -L /etc/containerd/config.toml ]]; then
    orig_mode="$(stat -c '%a' /etc/containerd/config.toml 2>/dev/null || echo 0644)"
  fi
  if [[ ! -f "${STATE_DIR}/containerd.config.toml.bak" && ! -f "${STATE_DIR}/containerd.config.created" ]]; then
    if [[ -f /etc/containerd/config.toml && ! -L /etc/containerd/config.toml ]]; then
      cp -p /etc/containerd/config.toml "${STATE_DIR}/containerd.config.toml.bak"
    else
      : >"${STATE_DIR}/containerd.config.created"
    fi
  fi

  local tmp_cfg
  tmp_cfg="$(mktemp /etc/containerd/.config.toml.XXXXXX)"
  (
    trap 'rm -f "${tmp_cfg}"' EXIT
    if [[ ! -s /etc/containerd/config.toml ]] || ! grep -q '^\[plugins' /etc/containerd/config.toml; then
      containerd config default >"${tmp_cfg}"
    else
      cp /etc/containerd/config.toml "${tmp_cfg}"
    fi
    patch_containerd_config_file "${tmp_cfg}"
    chmod "${orig_mode}" "${tmp_cfg}"
    mv -f "${tmp_cfg}" /etc/containerd/config.toml
  )

  systemctl enable containerd
  systemctl restart containerd
  local i
  for i in $(seq 1 15); do
    if systemctl is-active --quiet containerd && [[ -S /run/containerd/containerd.sock ]]; then
      break
    fi
    sleep 1
  done
  systemctl is-active --quiet containerd || die "containerd failed to start"
  [[ -S /run/containerd/containerd.sock ]] || die "/run/containerd/containerd.sock not found"
  log_ok "containerd configured with CRI + SystemdCgroup=true (docker.service untouched)"
}

step_05_kubernetes() {
  log_info "[5/10] Installing Kubernetes ${KUBERNETES_VERSION} packages (kubelet, kubeadm, kubectl)..."
  install -d -m 0755 /etc/apt/keyrings
  local tmp_dir pkg_ver
  tmp_dir="$(mktemp -d)"
  (
    trap 'rm -rf "${tmp_dir}"' EXIT
    retry 3 5 curl --proto '=https' --tlsv1.2 -fsSLo "${tmp_dir}/Release.key" \
      "https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/Release.key"
    gpg --dearmor --yes -o "${tmp_dir}/kubernetes-apt-keyring.gpg" "${tmp_dir}/Release.key"
    install -m 0644 "${tmp_dir}/kubernetes-apt-keyring.gpg" /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  )

  cat >/etc/apt/sources.list.d/kubernetes.list <<EOF
deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/ /
EOF
  chmod 0644 /etc/apt/sources.list.d/kubernetes.list

  export DEBIAN_FRONTEND=noninteractive
  retry 3 5 apt-get update -qq
  apt-mark unhold kubelet kubeadm kubectl >/dev/null 2>&1 || true

  pkg_ver="$(apt-cache madison kubeadm | awk -v v="${K8S_VER_NO_V}-" 'index($3, v) == 1 {print $3; exit}')"
  if [[ -n "${pkg_ver}" ]]; then
    retry 3 5 apt-get install -y -qq --allow-downgrades \
      "kubelet=${pkg_ver}" "kubeadm=${pkg_ver}" "kubectl=${pkg_ver}"
  else
    die "exact apt package for Kubernetes ${K8S_VER_NO_V} not found in pkgs.k8s.io ${K8S_MINOR} repo"
  fi
  apt-mark hold kubelet kubeadm kubectl >/dev/null
  systemctl enable kubelet
  log_ok "installed pinned kubelet, kubeadm, kubectl (${pkg_ver})"
}

step_06_kubeadm_init() {
  log_info "[6/10] Initializing single-node kubeadm cluster (${KUBERNETES_VERSION})..."
  if [[ -f /etc/kubernetes/admin.conf ]] && kubectl --kubeconfig /etc/kubernetes/admin.conf get --raw=/readyz >/dev/null 2>&1; then
    log_info "cluster already initialized and API server is ready; skipping kubeadm init"
  else
    local cfg_path="${STATE_DIR}/kubeadm-config.yaml"
    (
      umask 077
      # shellcheck disable=SC2016
      NODE_NAME="${NODE_NAME}" \
      NODE_IP="${NODE_IP}" \
      KUBERNETES_VERSION="${KUBERNETES_VERSION}" \
      CLUSTER_POD_CIDR="${CLUSTER_POD_CIDR}" \
      CLUSTER_SERVICE_CIDR="${CLUSTER_SERVICE_CIDR}" \
        envsubst '${NODE_NAME} ${NODE_IP} ${KUBERNETES_VERSION} ${CLUSTER_POD_CIDR} ${CLUSTER_SERVICE_CIDR}' \
        <"${SCRIPT_DIR}/kubeadm-config.yaml.tmpl" >"${cfg_path}"
    )

    kubeadm init --config "${cfg_path}" --ignore-preflight-errors=Swap

    # Expire unused 24h join bootstrap tokens on single-node clusters so retained logs hold no live join secret.
    local tok
    while IFS= read -r tok; do
      [[ -n "${tok}" ]] || continue
      kubeadm token delete "${tok}" >/dev/null 2>&1 || true
    done < <(kubeadm token list 2>/dev/null | awk 'NR>1 && $1 ~ /^[a-z0-9]{6}\.[a-z0-9]{16}$/ {print $1}')
  fi

  export KUBECONFIG="/etc/kubernetes/admin.conf"
  local taints
  taints="$(kubectl get node "${NODE_NAME}" -o jsonpath='{.spec.taints[*].key}' 2>/dev/null || true)"
  if grep -qF 'node-role.kubernetes.io/control-plane' <<<"${taints}"; then
    kubectl taint nodes "${NODE_NAME}" node-role.kubernetes.io/control-plane-
  fi
  log_ok "kubeadm control plane initialized and untainted for single-node scheduling"
}

step_07_kubeconfig() {
  log_info "[7/10] Configuring 0600 kubeconfig and login profile..."
  [[ ! -L /root/.kube && ! -L /root/.kube/config ]] || die "refusing symlink under /root/.kube"
  install -d -o 0 -g 0 -m 0700 /root/.kube
  install -o 0 -g 0 -m 0600 /etc/kubernetes/admin.conf /root/.kube/config

  if [[ -n "${TARGET_USER}" ]]; then
    [[ ! -L "${TARGET_HOME}/.kube" && ! -L "${TARGET_HOME}/.kube/config" ]] \
      || die "refusing symlink at ${TARGET_HOME}/.kube or ${TARGET_HOME}/.kube/config"
    # Drop root privileges via runuser before touching the user-owned home directory (CWE-59 safe).
    # shellcheck disable=SC2016
    runuser -u "${TARGET_USER}" -- sh -c \
      'umask 077 && mkdir -p "$1" && chmod 0700 "$1" && rm -f "$1/config" && cat > "$1/config" && chmod 0600 "$1/config"' \
      _ "${TARGET_HOME}/.kube" </etc/kubernetes/admin.conf
    log_ok "configured ${TARGET_HOME}/.kube/config for ${TARGET_USER}"
  fi

  cat >"${PROFILE_KUBECONFIG}" <<'EOF'
# Managed by Lots baremetal local bootstrap reference example.
if [ -z "${KUBECONFIG:-}" ] && [ -r "${HOME}/.kube/config" ]; then
  export KUBECONFIG="${HOME}/.kube/config"
fi
EOF
  chmod 0644 "${PROFILE_KUBECONFIG}"
  export KUBECONFIG="/root/.kube/config"
  log_ok "kubeconfig and ${PROFILE_KUBECONFIG} configured"
}

resolve_root_kubeconfig() {
  if [[ -r /root/.kube/config ]]; then
    export KUBECONFIG="/root/.kube/config"
  elif [[ -r /etc/kubernetes/admin.conf ]]; then
    export KUBECONFIG="/etc/kubernetes/admin.conf"
  else
    die "kubeconfig not found at /root/.kube/config or /etc/kubernetes/admin.conf"
  fi
}

step_08_cilium() {
  log_info "[8/10] Installing Cilium ${CILIUM_VERSION} (eBPF kubeProxyReplacement, no Hubble)..."
  resolve_root_kubeconfig
  if ! command -v cilium >/dev/null 2>&1; then
    local tmp_dir tarball
    tarball="cilium-linux-${ARCH}.tar.gz"
    tmp_dir="$(mktemp -d)"
    (
      trap 'rm -rf "${tmp_dir}"' EXIT
      retry 3 5 curl --proto '=https' --tlsv1.2 -fsSLo "${tmp_dir}/${tarball}" \
        "https://github.com/cilium/cilium-cli/releases/download/${CILIUM_CLI_VERSION}/${tarball}"
      printf '%s  %s\n' "${CILIUM_CLI_SHA256}" "${tmp_dir}/${tarball}" | sha256sum -c -
      tar --no-same-owner --no-same-permissions -xzf "${tmp_dir}/${tarball}" -C "${tmp_dir}" cilium
      install -m 0755 "${tmp_dir}/cilium" /usr/local/bin/cilium
    )
    : >"${STATE_DIR}/managed-cilium"
  fi

  if ! kubectl -n kube-system get daemonset cilium >/dev/null 2>&1; then
    cilium install \
      --version "${CILIUM_VERSION}" \
      --set kubeProxyReplacement=true \
      --set k8sServiceHost="${NODE_IP}" \
      --set k8sServicePort=6443 \
      --set externalIPs.enabled=true \
      --set loadBalancer.serviceTopology=true \
      --set hubble.enabled=false \
      --set operator.replicas=1 \
      --set ipam.operator.clusterPoolIPv4PodCIDRList="${CLUSTER_POD_CIDR}"
  else
    log_info "Cilium daemonset already present; skipping cilium install"
  fi
  cilium status --wait --wait-duration=5m
  log_ok "Cilium ${CILIUM_VERSION} is healthy"
}

step_09_metrics_server() {
  log_info "[9/10] Installing SHA-256 verified metrics-server ${METRICS_SERVER_VERSION}..."
  resolve_root_kubeconfig
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  (
    trap 'rm -rf "${tmp_dir}"' EXIT
    retry 3 5 curl --proto '=https' --tlsv1.2 -fsSLo "${tmp_dir}/components.yaml" \
      "https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml"
    printf '%s  %s\n' "${METRICS_SERVER_COMPONENTS_SHA256}" "${tmp_dir}/components.yaml" | sha256sum -c -
    patch_metrics_server_manifest "${tmp_dir}/components.yaml" "${tmp_dir}/components-patched.yaml"
    kubectl apply -f "${tmp_dir}/components-patched.yaml"
  )

  kubectl -n kube-system rollout status deploy/metrics-server --timeout=180s
  log_ok "metrics-server ${METRICS_SERVER_VERSION} is ready"
}

step_10_storage_and_verify() {
  log_info "[10/10] Installing hardened local-path-provisioner and verifying cluster..."
  resolve_root_kubeconfig
  install -d -o 0 -g 0 -m 0700 /opt/local-path-provisioner
  # shellcheck disable=SC2016
  LOCAL_PATH_PROVISIONER_IMAGE="${LOCAL_PATH_PROVISIONER_IMAGE}" \
  LOCAL_PATH_HELPER_IMAGE="${LOCAL_PATH_HELPER_IMAGE}" \
    envsubst '${LOCAL_PATH_PROVISIONER_IMAGE} ${LOCAL_PATH_HELPER_IMAGE}' \
    <"${REPO_ROOT}/k8s/prereqs/local-path-provisioner.yaml.tmpl" |
    kubectl apply -f -

  kubectl -n local-path-storage rollout status deploy/local-path-provisioner --timeout=180s
  kubectl wait --for=condition=Ready "node/${NODE_NAME}" --timeout=180s

  local cert_res
  cert_res="$(kubectl api-resources --api-group=certificates.k8s.io -o name)"
  grep -qx 'podcertificaterequests.certificates.k8s.io' <<<"${cert_res}" || die "PodCertificateRequest v1 API missing"
  grep -qx 'clustertrustbundles.certificates.k8s.io' <<<"${cert_res}" || die "ClusterTrustBundle v1 API missing"

  log_ok "cluster verified (node Ready, Cilium healthy, metrics-server & local-path ready, certificates.k8s.io/v1 GA present)"
}

main() {
  parse_args "$@"
  if (( STATUS_ONLY == 1 )); then
    show_status
    exit 0
  fi

  check_root
  init_state_and_logging
  trap 'on_error $? $LINENO' ERR

  load_pins_and_defaults

  if (( RESET_CHECKPOINTS == 1 )); then
    clear_checkpoint
  fi

  local start_idx=0 last_cp last_idx i step
  if [[ -n "${FROM_STEP}" ]]; then
    start_idx="$(step_index "${FROM_STEP}")"
    log_info "starting from requested step: ${FROM_STEP}"
  else
    last_cp="$(get_last_checkpoint)"
    if [[ -n "${last_cp}" ]]; then
      if last_idx="$(step_index "${last_cp}")"; then
        start_idx=$(( last_idx + 1 ))
        log_warn "resuming after checkpoint: ${last_cp}"
      else
        log_warn "ignoring unrecognized checkpoint '${last_cp}'; starting from beginning"
      fi
    fi
  fi

  for i in "${!STEPS[@]}"; do
    step="${STEPS[$i]}"
    if (( i < start_idx )); then
      log_info "skipping completed step: ${step}"
      continue
    fi
    "step_${step}"
    save_checkpoint "${step}"
  done

  clear_checkpoint
  log_ok "kubeadm ${KUBERNETES_VERSION} + Cilium ${CILIUM_VERSION} bootstrap complete."
  log_info "Node: ${NODE_NAME} (${NODE_IP}) | Log: ${LOG_FILE}"
  log_info "Verify: kubectl get nodes && kubectl top nodes && cilium status && kubectl get sc"
}

main "$@"
