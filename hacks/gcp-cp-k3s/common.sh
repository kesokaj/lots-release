# shellcheck shell=bash
# Shared helpers and defaults for hacks/gcp-cp-k3s/*.sh (non-installer reference examples).

load_env_file_defaults() {
  local file="$1" line key val
  [[ -f "${file}" && -r "${file}" ]] || { echo "ENV_FILE not readable: ${file}" >&2; return 1; }
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ "${line}" =~ ^[[:space:]]*($|#) ]] && continue
    [[ "${line}" =~ ^[[:space:]]*([A-Z][A-Z0-9_]*)=(.*)$ ]] || {
      echo "ENV_FILE invalid line (expected KEY=VALUE): ${line}" >&2
      return 1
    }
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    # Strip matching surrounding single or double quotes without shell evaluation.
    if [[ "${val}" =~ ^\"(.*)\"$ ]]; then
      val="${BASH_REMATCH[1]}"
    elif [[ "${val}" =~ ^\'(.*)\'$ ]]; then
      val="${BASH_REMATCH[1]}"
    fi
    # Expand literal ${HOME} prefix safely for path defaults.
    val="${val//\$\{HOME\}/${HOME}}"
    # Preserve caller CLI environment variables (CLI > ENV_FILE > script defaults).
    if [[ -z "${!key+x}" ]]; then
      printf -v "${key}" '%s' "${val}"
    fi
  done <"${file}"
}

init_gcp_cp_env() {
  if [[ -n "${ENV_FILE:-}" ]]; then
    load_env_file_defaults "${ENV_FILE}"
  fi
  : "${PROJECT_ID:?set PROJECT_ID}"
  BILLING_PROJECT="${BILLING_PROJECT:-${PROJECT_ID}}"
  REGION="${REGION:-europe-north2}"
  ZONE_A="${ZONE_A:-${REGION}-a}"
  ZONE_B="${ZONE_B:-${REGION}-b}"
  ZONE_C="${ZONE_C:-${REGION}-c}"
  CREATE_NETWORK="${CREATE_NETWORK:-1}"
  CREATE_FIREWALL_RULES="${CREATE_FIREWALL_RULES:-1}"
  VPC_NAME="${VPC_NAME:-lots-vpc}"
  SUBNET_NAME="${SUBNET_NAME:-lots-${REGION}}"
  SUBNET_CIDR="${SUBNET_CIDR:-10.68.32.0/21}"
  ROUTER_NAME="${ROUTER_NAME:-lots-router-en2}"
  NAT_NAME="${NAT_NAME:-lots-nat-en2}"
  NLB_IP_NAME="${NLB_IP_NAME:-lots-cp-ip-en2}"
  NLB_HC_NAME="${NLB_HC_NAME:-lots-cp-caddy-hc}"
  NLB_BACKEND_NAME="${NLB_BACKEND_NAME:-lots-cp-nlb-backend}"
  NLB_FWD_NAME="${NLB_FWD_NAME:-lots-cp-nlb-fwd}"
  MACHINE_TYPE="${MACHINE_TYPE:-e2-standard-4}"
  BOOT_DISK_GB="${BOOT_DISK_GB:-300}"
  KEY_OUTPUT_DIR="${KEY_OUTPUT_DIR:-${HOME}/.lots}"
  CREATE_MODEL_GATEWAY_KEY="${CREATE_MODEL_GATEWAY_KEY:-1}"

  # shellcheck disable=SC2034
  GCLOUD_FLAGS=(--project="${PROJECT_ID}" --billing-project="${BILLING_PROJECT}" --quiet)
}

validate_regex() {
  local label="$1" value="$2" pattern="$3"
  if [[ ! "${value}" =~ ${pattern} ]]; then
    echo "invalid ${label}: ${value}" >&2
    return 1
  fi
}

wait_pids() {
  local rc=0 pid
  for pid in "$@"; do
    wait "${pid}" || rc=1
  done
  return "${rc}"
}

read_pin() {
  local key="$1" file="$2" val
  val="$(awk -F= -v k="${key}" '$1==k {sub(/^[^=]*=/, ""); print; exit}' "${file}")"
  [[ -n "${val}" ]] || { echo "missing ${key} in ${file}" >&2; return 1; }
  printf '%s' "${val}"
}

ssh_vm() {
  local name="$1" zone="$2"
  shift 2
  gcloud compute ssh "${name}" --zone="${zone}" \
    --project="${PROJECT_ID}" --billing-project="${BILLING_PROJECT}" \
    --tunnel-through-iap --quiet \
    --ssh-flag="-o StrictHostKeyChecking=accept-new" \
    --ssh-flag="-o ConnectTimeout=15" \
    "$@"
}
