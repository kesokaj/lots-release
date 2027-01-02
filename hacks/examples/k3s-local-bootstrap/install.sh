#!/usr/bin/env bash
# Reference example ONLY (not part of the ADR-020 scripts/ installer).
# Bootstraps a lean single-node baremetal K3s v1.37+ cluster with Cilium eBPF
# (kubeProxyReplacement=true, no Hubble), built-in metrics-server, hardened
# local-path-provisioner, non-sudo local-user kubectl, and checkpoint/resume.
# Leaves /dev/kvm untouched (default 0660) so lots-agent handles Substrate
# host-prep automatically on adoption (ADR-041).
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${LOTS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../../.." && pwd)}"

readonly STATE_DIR="/var/lib/lots-k3s-bootstrap"
readonly CHECKPOINT_FILE="${STATE_DIR}/checkpoint"
readonly LOG_DIR="/var/log/lots-k3s-bootstrap"
readonly KUBECTL_WRAPPER="/usr/local/bin/kubectl"
readonly KUBECTL_WRAPPER_MARKER="lots-k3s-local-bootstrap-wrapper"
readonly PROFILE_KUBECONFIG="/etc/profile.d/lots-kubeconfig.sh"
readonly STEPS=(
  "01_preflight"
  "02_system"
  "03_k3s_binary"
  "04_k3s_service"
  "05_kubeconfig"
  "06_cilium"
  "07_storage_and_verify"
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

Bootstrap a lean single-node baremetal K3s v1.37+ cluster ready for Lots.

Options:
  --status             Print cluster health summary and exit
  --from-step <STEP>   Resume starting at STEP (01_preflight .. 07_storage_and_verify)
  --reset-checkpoints  Clear saved checkpoints before running
  -h, --help           Show this help message

Environment overrides:
  NODE_IP              Non-loopback IPv4 node address (auto-detected by default)
  NODE_NAME            RFC 1123 node name (default: lowercased hostname -f)
  TARGET_USER          Non-root local user for ~/.kube/config (default: SUDO_USER)
  K3S_VERSION          Override K3s version (default: <KUBERNETES_VERSION>+k3s1)
  K3S_SHA256           Required 64-hex SHA-256 when K3S_VERSION is overridden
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
  LOCAL_PATH_PROVISIONER_IMAGE="$(read_pin LOCAL_PATH_PROVISIONER_IMAGE "${versions_file}")"
  LOCAL_PATH_HELPER_IMAGE="$(read_pin LOCAL_PATH_HELPER_IMAGE "${versions_file}")"
  CLUSTER_POD_CIDR="$(read_pin CLUSTER_POD_CIDR "${stack_file}")"
  CLUSTER_SERVICE_CIDR="$(read_pin CLUSTER_SERVICE_CIDR "${stack_file}")"

  K3S_VERSION="${K3S_VERSION:-${KUBERNETES_VERSION}+k3s1}"
  if [[ "${K3S_VERSION}" == "v1.37.4+k3s1" ]]; then
    if [[ "${ARCH}" == "amd64" ]]; then
      K3S_SHA256="${K3S_SHA256:-ad6b0a993104a25431e33689048daa021c446e0dbe084da22ab3efe4cea65107}"
    else
      K3S_SHA256="${K3S_SHA256:-01b36617b995c4f796072a711c52eb82631cb7340e0de07884b80ff6125118f0}"
    fi
  fi
  : "${K3S_SHA256:?set K3S_SHA256 (64-hex SHA-256) for K3S_VERSION=${K3S_VERSION} (${ARCH})}"

  NODE_IP="${NODE_IP:-$(detect_node_ip)}"
  NODE_NAME="${NODE_NAME:-$(detect_node_name)}"
  resolve_target_user

  validate_regex "KUBERNETES_VERSION" "${KUBERNETES_VERSION}" '^v[0-9]+\.[0-9]+\.[0-9]+$'
  validate_regex "K3S_VERSION" "${K3S_VERSION}" '^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$'
  validate_regex "K3S_SHA256" "${K3S_SHA256}" '^[0-9a-f]{64}$'
  validate_regex "CILIUM_VERSION" "${CILIUM_VERSION}" '^v[0-9]+\.[0-9]+\.[0-9]+$'
  validate_regex "CILIUM_CLI_VERSION" "${CILIUM_CLI_VERSION}" '^v[0-9]+\.[0-9]+\.[0-9]+$'
  validate_regex "CILIUM_CLI_SHA256" "${CILIUM_CLI_SHA256}" '^[0-9a-f]{64}$'
  validate_regex "LOCAL_PATH_PROVISIONER_IMAGE" "${LOCAL_PATH_PROVISIONER_IMAGE}" '^[a-zA-Z0-9._:/-]+:[^[:space:]@]+@sha256:[0-9a-f]{64}$'
  validate_regex "LOCAL_PATH_HELPER_IMAGE" "${LOCAL_PATH_HELPER_IMAGE}" '^[a-zA-Z0-9._:/-]+:[^[:space:]@]+@sha256:[0-9a-f]{64}$'
  validate_cidr "CLUSTER_POD_CIDR" "${CLUSTER_POD_CIDR}"
  validate_cidr "CLUSTER_SERVICE_CIDR" "${CLUSTER_SERVICE_CIDR}"
  validate_ipv4 "NODE_IP" "${NODE_IP}" 0
  validate_regex "NODE_NAME" "${NODE_NAME}" '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$'
  (( ${#NODE_NAME} <= 253 )) || die "NODE_NAME exceeds 253 characters: ${NODE_NAME}"
}

show_status() {
  local state
  if [[ -z "${KUBECONFIG:-}" ]]; then
    if [[ -r /etc/rancher/k3s/k3s.yaml ]]; then
      export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
    elif [[ -r "${HOME}/.kube/config" ]]; then
      export KUBECONFIG="${HOME}/.kube/config"
    fi
  fi
  state="$(systemctl is-active k3s 2>/dev/null || true)"
  log_info "K3s service: ${state:-inactive}"
  kubectl get nodes -o wide || true
  kubectl top nodes 2>/dev/null || log_warn "kubectl top nodes not ready yet"
  kubectl get storageclass || true
  if command -v cilium >/dev/null 2>&1; then
    cilium status --brief || true
  fi
  kubectl api-resources --api-group=certificates.k8s.io || true
}

step_01_preflight() {
  log_info "[1/7] Running pre-flight checks..."
  [[ "$(uname -s)" == "Linux" ]] || die "this bootstrap example supports Linux only"
  for cmd in curl sha256sum tar systemctl ip envsubst awk runuser; do
    command -v "${cmd}" >/dev/null 2>&1 || die "missing required command: ${cmd} (install gettext-base for envsubst)"
  done
  if systemctl is-active --quiet kubelet 2>/dev/null; then
    die "kubelet.service is active (existing kubeadm cluster detected); uninstall it first"
  fi
  for req_file in \
    "${SCRIPT_DIR}/config.yaml.tmpl" \
    "${SCRIPT_DIR}/k3s.service" \
    "${REPO_ROOT}/k8s/prereqs/modules-k8s.conf" \
    "${REPO_ROOT}/k8s/prereqs/sysctl-k8s.conf" \
    "${REPO_ROOT}/k8s/prereqs/local-path-provisioner.yaml.tmpl"; do
    [[ -f "${req_file}" ]] || die "missing required file: ${req_file}"
  done

  check_kernel_version "$(uname -r)"
  log_ok "pre-flight passed (arch=${ARCH}, node=${NODE_NAME}, ip=${NODE_IP}, k3s=${K3S_VERSION})"
}

step_02_system() {
  log_info "[2/7] Configuring kernel modules and sysctl (leaving /dev/kvm untouched)..."
  install -d -m 0755 /etc/modules-load.d /etc/sysctl.d
  install -m 0644 "${REPO_ROOT}/k8s/prereqs/modules-k8s.conf" /etc/modules-load.d/k8s.conf
  install -m 0644 "${REPO_ROOT}/k8s/prereqs/sysctl-k8s.conf" /etc/sysctl.d/99-k8s.conf
  modprobe overlay
  modprobe br_netfilter
  sysctl --system >/dev/null
  log_ok "kernel modules and sysctl configured (/dev/kvm left at default for lots-agent ADR-041 prep)"
}

install_kubectl_wrapper() {
  if [[ -e "${KUBECTL_WRAPPER}" || -L "${KUBECTL_WRAPPER}" ]]; then
    if [[ ! -f "${KUBECTL_WRAPPER}" || -L "${KUBECTL_WRAPPER}" ]] || ! grep -qF "${KUBECTL_WRAPPER_MARKER}" "${KUBECTL_WRAPPER}" 2>/dev/null; then
      log_warn "${KUBECTL_WRAPPER} already exists and is not managed by this script; leaving untouched"
      return 0
    fi
  fi
  cat >"${KUBECTL_WRAPPER}" <<EOF
#!/usr/bin/env bash
# ${KUBECTL_WRAPPER_MARKER}
set -euo pipefail
if [[ -z "\${KUBECONFIG:-}" && -r "\${HOME}/.kube/config" ]]; then
  export KUBECONFIG="\${HOME}/.kube/config"
fi
exec /usr/local/bin/k3s kubectl "\$@"
EOF
  chmod 0755 "${KUBECTL_WRAPPER}"
}

step_03_k3s_binary() {
  log_info "[3/7] Installing SHA-256 verified K3s ${K3S_VERSION} (${ARCH})..."
  local need_download=1 bin_name="k3s" k3s_ver_url tmp_dir
  if [[ -x /usr/local/bin/k3s ]]; then
    if printf '%s  %s\n' "${K3S_SHA256}" "/usr/local/bin/k3s" | sha256sum -c - >/dev/null 2>&1; then
      log_info "/usr/local/bin/k3s already matches expected SHA-256"
      need_download=0
    fi
  fi
  if (( need_download == 1 )); then
    [[ "${ARCH}" == "arm64" ]] && bin_name="k3s-arm64"
    k3s_ver_url="${K3S_VERSION//+/%2B}"
    tmp_dir="$(mktemp -d)"
    (
      trap 'rm -rf "${tmp_dir}"' EXIT
      retry 3 5 curl --proto '=https' --tlsv1.2 -fsSLo "${tmp_dir}/k3s" \
        "https://github.com/k3s-io/k3s/releases/download/${k3s_ver_url}/${bin_name}"
      printf '%s  %s\n' "${K3S_SHA256}" "${tmp_dir}/k3s" | sha256sum -c -
      install -m 0755 "${tmp_dir}/k3s" /usr/local/bin/k3s
    )
  fi

  install_kubectl_wrapper
  local link target
  for link in crictl ctr; do
    target="/usr/local/bin/${link}"
    if [[ ! -e "${target}" && ! -L "${target}" ]]; then
      ln -s /usr/local/bin/k3s "${target}"
    elif [[ -L "${target}" && "$(readlink "${target}")" == "/usr/local/bin/k3s" ]]; then
      :
    else
      log_info "preserving existing ${target}"
    fi
  done
  log_ok "K3s binary and non-sudo kubectl wrapper installed"
}

step_04_k3s_service() {
  log_info "[4/7] Rendering K3s config and starting k3s.service..."
  install -d -o 0 -g 0 -m 0700 /etc/rancher/k3s
  local was_active=0
  if systemctl is-active --quiet k3s 2>/dev/null; then
    was_active=1
  fi
  (
    umask 077
    # shellcheck disable=SC2016
    NODE_NAME="${NODE_NAME}" \
    NODE_IP="${NODE_IP}" \
    CLUSTER_POD_CIDR="${CLUSTER_POD_CIDR}" \
    CLUSTER_SERVICE_CIDR="${CLUSTER_SERVICE_CIDR}" \
      envsubst '${NODE_NAME} ${NODE_IP} ${CLUSTER_POD_CIDR} ${CLUSTER_SERVICE_CIDR}' \
      <"${SCRIPT_DIR}/config.yaml.tmpl" >/etc/rancher/k3s/config.yaml
  )

  install -m 0644 "${SCRIPT_DIR}/k3s.service" /etc/systemd/system/k3s.service
  systemctl daemon-reload
  if (( was_active == 1 )); then
    systemctl restart k3s
  else
    systemctl enable --now k3s
  fi

  local i
  for i in $(seq 1 60); do
    if [[ -f /etc/rancher/k3s/k3s.yaml ]] && /usr/local/bin/k3s kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml get --raw=/readyz >/dev/null 2>&1; then
      log_ok "k3s.service is active and API server is ready"
      return 0
    fi
    sleep 2
  done
  systemctl status k3s --no-pager || true
  die "timed out waiting for K3s API server readiness"
}

step_05_kubeconfig() {
  log_info "[5/7] Configuring 0600 kubeconfig and login profile..."
  [[ ! -L /root/.kube && ! -L /root/.kube/config ]] || die "refusing symlink under /root/.kube"
  install -d -o 0 -g 0 -m 0700 /root/.kube
  install -o 0 -g 0 -m 0600 /etc/rancher/k3s/k3s.yaml /root/.kube/config

  if [[ -n "${TARGET_USER}" ]]; then
    [[ ! -L "${TARGET_HOME}/.kube" && ! -L "${TARGET_HOME}/.kube/config" ]] \
      || die "refusing symlink at ${TARGET_HOME}/.kube or ${TARGET_HOME}/.kube/config"
    # Drop root privileges via runuser before touching the user-owned home directory (CWE-59 safe).
    # shellcheck disable=SC2016
    runuser -u "${TARGET_USER}" -- sh -c \
      'umask 077 && mkdir -p "$1" && chmod 0700 "$1" && rm -f "$1/config" && cat > "$1/config" && chmod 0600 "$1/config"' \
      _ "${TARGET_HOME}/.kube" </etc/rancher/k3s/k3s.yaml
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
  elif [[ -r /etc/rancher/k3s/k3s.yaml ]]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  else
    die "kubeconfig not found at /root/.kube/config or /etc/rancher/k3s/k3s.yaml"
  fi
}

step_06_cilium() {
  log_info "[6/7] Installing Cilium ${CILIUM_VERSION} (eBPF kubeProxyReplacement, no Hubble)..."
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

  if ! /usr/local/bin/k3s kubectl -n kube-system get daemonset cilium >/dev/null 2>&1; then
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

step_07_storage_and_verify() {
  log_info "[7/7] Installing hardened local-path-provisioner and verifying cluster..."
  resolve_root_kubeconfig
  install -d -o 0 -g 0 -m 0700 /opt/local-path-provisioner
  # shellcheck disable=SC2016
  LOCAL_PATH_PROVISIONER_IMAGE="${LOCAL_PATH_PROVISIONER_IMAGE}" \
  LOCAL_PATH_HELPER_IMAGE="${LOCAL_PATH_HELPER_IMAGE}" \
    envsubst '${LOCAL_PATH_PROVISIONER_IMAGE} ${LOCAL_PATH_HELPER_IMAGE}' \
    <"${REPO_ROOT}/k8s/prereqs/local-path-provisioner.yaml.tmpl" |
    /usr/local/bin/k3s kubectl apply -f -

  /usr/local/bin/k3s kubectl -n local-path-storage rollout status deploy/local-path-provisioner --timeout=180s
  /usr/local/bin/k3s kubectl -n kube-system rollout status deploy/metrics-server --timeout=180s
  /usr/local/bin/k3s kubectl wait --for=condition=Ready "node/${NODE_NAME}" --timeout=180s

  local cert_res
  cert_res="$(/usr/local/bin/k3s kubectl api-resources --api-group=certificates.k8s.io -o name)"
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
  log_ok "K3s ${K3S_VERSION} + Cilium ${CILIUM_VERSION} bootstrap complete."
  log_info "Node: ${NODE_NAME} (${NODE_IP}) | Log: ${LOG_FILE}"
  log_info "Verify: kubectl get nodes && kubectl top nodes && cilium status && kubectl get sc"
}

main "$@"
