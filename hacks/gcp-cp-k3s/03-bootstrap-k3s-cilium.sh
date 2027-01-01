#!/usr/bin/env bash
# Reference example ONLY (not part of the ADR-020 scripts/ installer).
# Bootstraps 3-node K3s v1.37+ HA (SHA-256 verified binary, direct static
# systemd unit — zero unverified remote install script), Cilium (WireGuard +
# kubeProxyReplacement + externalIPs), hardened local-path-provisioner, and
# FQDN node labels over IAP SSH.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=hacks/gcp-cp-k3s/common.sh
source "${SCRIPT_DIR}/common.sh"

init_gcp_cp_env

for cmd in gcloud envsubst; do
  command -v "${cmd}" >/dev/null 2>&1 || { echo "missing required command: ${cmd}" >&2; exit 1; }
done

K8S_VER="$(read_pin KUBERNETES_VERSION "${REPO_ROOT}/versions.env")"
K3S_VER="${K3S_VERSION:-${K8S_VER}+k3s1}"
if [[ "${K3S_VER}" == "v1.37.4+k3s1" ]]; then
  K3S_AMD64_SHA256="${K3S_AMD64_SHA256:-ad6b0a993104a25431e33689048daa021c446e0dbe084da22ab3efe4cea65107}"
fi
: "${K3S_AMD64_SHA256:?set K3S_AMD64_SHA256 (64-hex SHA-256) for K3S_VER=${K3S_VER}}"
K3S_VER_URL="${K3S_VER//+/%2B}"

CILIUM_VER="$(read_pin CILIUM_VERSION "${REPO_ROOT}/versions.env")"
CILIUM_CLI_VER="$(read_pin CILIUM_CLI_VERSION "${REPO_ROOT}/versions.env")"
CILIUM_CLI_SHA256="$(read_pin CILIUM_CLI_LINUX_AMD64_SHA256 "${REPO_ROOT}/versions.env")"
LPP_IMAGE="$(read_pin LOCAL_PATH_PROVISIONER_IMAGE "${REPO_ROOT}/versions.env")"
LPP_HELPER_IMAGE="$(read_pin LOCAL_PATH_HELPER_IMAGE "${REPO_ROOT}/versions.env")"
POD_CIDR="$(read_pin CLUSTER_POD_CIDR "${REPO_ROOT}/stack.env")"
SVC_CIDR="$(read_pin CLUSTER_SERVICE_CIDR "${REPO_ROOT}/stack.env")"

validate_regex "K3S_VER" "${K3S_VER}" '^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$'
validate_regex "K3S_AMD64_SHA256" "${K3S_AMD64_SHA256}" '^[0-9a-f]{64}$'
validate_regex "CILIUM_VER" "${CILIUM_VER}" '^v[0-9]+\.[0-9]+\.[0-9]+$'
validate_regex "CILIUM_CLI_VER" "${CILIUM_CLI_VER}" '^v[0-9]+\.[0-9]+\.[0-9]+$'
validate_regex "CILIUM_CLI_SHA256" "${CILIUM_CLI_SHA256}" '^[0-9a-f]{64}$'
validate_regex "POD_CIDR" "${POD_CIDR}" '^[0-9./]+$'
validate_regex "SVC_CIDR" "${SVC_CIDR}" '^[0-9./]+$'

get_internal_ip() {
  local name="$1" zone="$2" ip
  ip="$(gcloud compute instances describe "${name}" --zone="${zone}" \
    "${GCLOUD_FLAGS[@]}" --format='value(networkInterfaces[0].networkIP)')"
  validate_regex "${name} internal IP" "${ip}" '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
  printf '%s' "${ip}"
}

prep_vm() {
  local name="$1" zone="$2" ready=0
  for _ in $(seq 1 20); do
    if ssh_vm "${name}" "${zone}" --command="true" 2>/dev/null; then
      ready=1
      break
    fi
    sleep 3
  done
  (( ready == 1 )) || { echo "timed out waiting for IAP SSH on ${name}" >&2; return 1; }

  ssh_vm "${name}" "${zone}" --command="sudo tee /etc/modules-load.d/k8s.conf >/dev/null" \
    <"${REPO_ROOT}/k8s/prereqs/modules-k8s.conf"
  ssh_vm "${name}" "${zone}" --command="sudo tee /etc/sysctl.d/99-k8s.conf >/dev/null" \
    <"${REPO_ROOT}/k8s/prereqs/sysctl-k8s.conf"

  ssh_vm "${name}" "${zone}" --command="bash -s -- '${K3S_VER_URL}' '${K3S_AMD64_SHA256}'" <<'EOF'
set -euo pipefail
ver_url="$1"
want_sha="$2"
sudo modprobe overlay
sudo modprobe br_netfilter
sudo sysctl --system >/dev/null
tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT
curl -fsSLo "${tmp_dir}/k3s" "https://github.com/k3s-io/k3s/releases/download/${ver_url}/k3s"
printf '%s  %s\n' "${want_sha}" "${tmp_dir}/k3s" | sha256sum -c -
sudo install -m 0755 "${tmp_dir}/k3s" /usr/local/bin/k3s
for link in kubectl crictl ctr; do
  sudo ln -sf /usr/local/bin/k3s "/usr/local/bin/${link}"
done
EOF
}

install_k3s_service() {
  local name="$1" zone="$2" node_ip="$3" mode="$4" server_url="${5:-}"
  ssh_vm "${name}" "${zone}" --command="bash -s -- '${node_ip}' '${POD_CIDR}' '${SVC_CIDR}' '${mode}' '${server_url}'" <<'EOF'
set -euo pipefail
node_ip="$1"
pod_cidr="$2"
svc_cidr="$3"
mode="$4"
server_url="$5"
if systemctl is-active --quiet k3s; then
  exit 0
fi
node_fqdn="$(hostname -f)"
extra_flags="--cluster-init"
if [[ "${mode}" == "join" ]]; then
  extra_flags="--server=${server_url} --token-file=/etc/rancher/k3s/join-token"
fi
sudo tee /etc/systemd/system/k3s.service >/dev/null <<UNIT
[Unit]
Description=Lightweight Kubernetes
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
Delegate=yes
KillMode=process
Restart=always
RestartSec=5s
LimitNOFILE=1048576
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
ExecStart=/usr/local/bin/k3s server ${extra_flags} --node-name=${node_fqdn} --node-ip=${node_ip} --flannel-backend=none --disable-network-policy --disable-kube-proxy --disable=traefik --disable=servicelb --disable=local-storage --cluster-cidr=${pod_cidr} --service-cidr=${svc_cidr}

[Install]
WantedBy=multi-user.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable --now k3s
EOF
}

pids=()
for pair in "lots-cp-1:${ZONE_A}" "lots-cp-2:${ZONE_B}" "lots-cp-3:${ZONE_C}"; do
  IFS=: read -r name zone <<<"${pair}"
  prep_vm "${name}" "${zone}" &
  pids+=("$!")
done
wait_pids "${pids[@]}"

CP1_INTERNAL_IP="$(get_internal_ip lots-cp-1 "${ZONE_A}")"
CP2_INTERNAL_IP="$(get_internal_ip lots-cp-2 "${ZONE_B}")"
CP3_INTERNAL_IP="$(get_internal_ip lots-cp-3 "${ZONE_C}")"

install_k3s_service lots-cp-1 "${ZONE_A}" "${CP1_INTERNAL_IP}" init
# shellcheck disable=SC2016
ssh_vm lots-cp-1 "${ZONE_A}" --command='install -d -m 0700 ~/.kube && sudo install -m 0600 -o "$(id -u)" -g "$(id -g)" /etc/rancher/k3s/k3s.yaml ~/.kube/config'

K3S_TOKEN="$(ssh_vm lots-cp-1 "${ZONE_A}" --command="sudo cat /var/lib/rancher/k3s/server/node-token")"
[[ -n "${K3S_TOKEN}" ]] || { echo "failed to read non-empty K3s node-token from lots-cp-1" >&2; exit 1; }

stage_join_token() {
  local name="$1" zone="$2"
  printf '%s' "${K3S_TOKEN}" | ssh_vm "${name}" "${zone}" \
    --command="sudo bash -c 'umask 077 && install -d -m 0700 /etc/rancher/k3s && rm -f /etc/rancher/k3s/join-token && cat >/etc/rancher/k3s/join-token'"
}

stage_join_token lots-cp-2 "${ZONE_B}"
install_k3s_service lots-cp-2 "${ZONE_B}" "${CP2_INTERNAL_IP}" join "https://${CP1_INTERNAL_IP}:6443"

stage_join_token lots-cp-3 "${ZONE_C}"
install_k3s_service lots-cp-3 "${ZONE_C}" "${CP3_INTERNAL_IP}" join "https://${CP1_INTERNAL_IP}:6443"

unset K3S_TOKEN

CP1_FQDN="$(ssh_vm lots-cp-1 "${ZONE_A}" --command="hostname -f" | tr -d '\r\n')"
CP2_FQDN="$(ssh_vm lots-cp-2 "${ZONE_B}" --command="hostname -f" | tr -d '\r\n')"
CP3_FQDN="$(ssh_vm lots-cp-3 "${ZONE_C}" --command="hostname -f" | tr -d '\r\n')"
for fqdn in "${CP1_FQDN}" "${CP2_FQDN}" "${CP3_FQDN}"; do
  validate_regex "node FQDN" "${fqdn}" '^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$'
done

ssh_vm lots-cp-1 "${ZONE_A}" --command="bash -s -- '${CILIUM_CLI_VER}' '${CILIUM_CLI_SHA256}' '${CILIUM_VER}' '${POD_CIDR}' '${CP1_FQDN}' '${CP2_FQDN}' '${CP3_FQDN}'" <<'EOF'
set -euo pipefail
cli_ver="$1"
cli_sha="$2"
cilium_ver="$3"
pod_cidr="$4"
cp1_fqdn="$5"
cp2_fqdn="$6"
cp3_fqdn="$7"

if ! command -v cilium >/dev/null 2>&1; then
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "${tmp_dir}"' EXIT
  curl -fsSLo "${tmp_dir}/cilium-linux-amd64.tar.gz" \
    "https://github.com/cilium/cilium-cli/releases/download/${cli_ver}/cilium-linux-amd64.tar.gz"
  printf '%s  %s\n' "${cli_sha}" "${tmp_dir}/cilium-linux-amd64.tar.gz" | sha256sum -c -
  sudo tar -xzf "${tmp_dir}/cilium-linux-amd64.tar.gz" -C /usr/local/bin cilium
fi

export KUBECONFIG=~/.kube/config
if ! kubectl -n kube-system get daemonset cilium >/dev/null 2>&1; then
  cilium install \
    --version "${cilium_ver}" \
    --set kubeProxyReplacement=true \
    --set k8sServiceHost=127.0.0.1 \
    --set k8sServicePort=6444 \
    --set externalIPs.enabled=true \
    --set loadBalancer.serviceTopology=true \
    --set encryption.enabled=true \
    --set encryption.type=wireguard \
    --set encryption.nodeEncryption=true \
    --set ipam.operator.clusterPoolIPv4PodCIDRList="${pod_cidr}"
fi
cilium status --wait --wait-duration=5m
kubectl label node "${cp1_fqdn}" lots.dev/ingress=true --overwrite
kubectl label node "${cp2_fqdn}" lots.dev/cp-role=core --overwrite
kubectl label node "${cp3_fqdn}" lots.dev/cp-role=observability --overwrite
EOF

# shellcheck disable=SC2016
LOCAL_PATH_PROVISIONER_IMAGE="${LPP_IMAGE}" \
LOCAL_PATH_HELPER_IMAGE="${LPP_HELPER_IMAGE}" \
  envsubst '${LOCAL_PATH_PROVISIONER_IMAGE} ${LOCAL_PATH_HELPER_IMAGE}' \
  <"${REPO_ROOT}/k8s/prereqs/local-path-provisioner.yaml.tmpl" |
  ssh_vm lots-cp-1 "${ZONE_A}" --command="KUBECONFIG=~/.kube/config kubectl apply -f - && KUBECONFIG=~/.kube/config kubectl -n local-path-storage rollout status deploy/local-path-provisioner --timeout=120s"

ssh_vm lots-cp-1 "${ZONE_A}" --command="KUBECONFIG=~/.kube/config kubectl get nodes -o wide && KUBECONFIG=~/.kube/config kubectl api-resources --api-group=certificates.k8s.io"
echo "Cluster bootstrap complete. Next: stage off-VM keys, build/push images, run make k8s-install-cp --ingress-external-ip <NLB_IP>, then update ${NLB_HC_NAME} to svc/caddy spec.healthCheckNodePort."
