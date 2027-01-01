#!/usr/bin/env bash
# Reference example ONLY (not part of the ADR-020 scripts/ installer).
# Provisions GCP networking (optional), firewall rules, Regional External
# Passthrough NLB, and optional off-VM Vertex AI model-gateway SA (zero GAR).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=hacks/gcp-cp-k3s/common.sh
source "${SCRIPT_DIR}/common.sh"

init_gcp_cp_env

enable_apis() {
  local apis=(
    compute.googleapis.com
    iam.googleapis.com
    iap.googleapis.com
  )
  if [[ "${CREATE_MODEL_GATEWAY_KEY}" == "1" ]]; then
    apis+=(aiplatform.googleapis.com)
  fi
  gcloud services enable "${apis[@]}" "${GCLOUD_FLAGS[@]}"
}

ensure_network() {
  if [[ "${CREATE_NETWORK}" == "1" ]]; then
    gcloud compute networks describe "${VPC_NAME}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
      gcloud compute networks create "${VPC_NAME}" --subnet-mode=custom "${GCLOUD_FLAGS[@]}"

    gcloud compute networks subnets describe "${SUBNET_NAME}" --region="${REGION}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
      gcloud compute networks subnets create "${SUBNET_NAME}" \
        --network="${VPC_NAME}" --region="${REGION}" \
        --range="${SUBNET_CIDR}" --enable-private-ip-google-access "${GCLOUD_FLAGS[@]}"

    gcloud compute routers describe "${ROUTER_NAME}" --region="${REGION}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
      gcloud compute routers create "${ROUTER_NAME}" --network="${VPC_NAME}" --region="${REGION}" "${GCLOUD_FLAGS[@]}"

    gcloud compute routers nats describe "${NAT_NAME}" --router="${ROUTER_NAME}" --region="${REGION}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
      gcloud compute routers nats create "${NAT_NAME}" \
        --router="${ROUTER_NAME}" --region="${REGION}" \
        --auto-allocate-nat-external-ips --nat-all-subnet-ip-ranges "${GCLOUD_FLAGS[@]}"
  fi

  if [[ "${CREATE_FIREWALL_RULES}" == "1" ]]; then
    gcloud compute firewall-rules describe lots-allow-iap-ssh "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
      gcloud compute firewall-rules create lots-allow-iap-ssh \
        --network="${VPC_NAME}" --direction=INGRESS --action=ALLOW \
        --source-ranges=35.235.240.0/20 --rules=tcp:22 --target-tags=lots-cp "${GCLOUD_FLAGS[@]}"

    # Restrict control-plane peer ports strictly to VMs tagged lots-cp (never full subnet CIDR).
    gcloud compute firewall-rules describe lots-allow-cp-internal "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
      gcloud compute firewall-rules create lots-allow-cp-internal \
        --network="${VPC_NAME}" --direction=INGRESS --action=ALLOW \
        --source-tags=lots-cp \
        --rules=tcp:2379-2380,tcp:6443,tcp:4240,tcp:4244-4245,tcp:10250,udp:8472,udp:51871,icmp \
        --target-tags=lots-cp "${GCLOUD_FLAGS[@]}"

    gcloud compute firewall-rules describe lots-allow-nlb-healthcheck "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
      gcloud compute firewall-rules create lots-allow-nlb-healthcheck \
        --network="${VPC_NAME}" --direction=INGRESS --action=ALLOW \
        --source-ranges=35.191.0.0/16,130.211.0.0/22,209.85.152.0/22,209.85.204.0/22 \
        --rules=tcp:30000-32767 --target-tags=lots-vm-ingress "${GCLOUD_FLAGS[@]}"
  fi

  gcloud compute firewall-rules describe lots-allow-http-https "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
    gcloud compute firewall-rules create lots-allow-http-https \
      --network="${VPC_NAME}" --direction=INGRESS --action=ALLOW \
      --source-ranges=0.0.0.0/0 --rules=tcp:80,tcp:443 --target-tags=lots-vm-ingress "${GCLOUD_FLAGS[@]}"

  gcloud compute firewall-rules describe lots-allow-ssh-gateway "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
    gcloud compute firewall-rules create lots-allow-ssh-gateway \
      --network="${VPC_NAME}" --direction=INGRESS --action=ALLOW \
      --source-ranges=0.0.0.0/0 --rules=tcp:2222 --target-tags=lots-vm-ingress "${GCLOUD_FLAGS[@]}"

  gcloud compute firewall-rules describe lots-allow-seaweedfs-broker-s3 "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
    gcloud compute firewall-rules create lots-allow-seaweedfs-broker-s3 \
      --network="${VPC_NAME}" --direction=INGRESS --action=ALLOW \
      --source-ranges=0.0.0.0/0 --rules=tcp:9443 --target-tags=lots-vm-ingress "${GCLOUD_FLAGS[@]}"
}

ensure_passthrough_nlb() {
  gcloud compute addresses describe "${NLB_IP_NAME}" --region="${REGION}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
    gcloud compute addresses create "${NLB_IP_NAME}" --region="${REGION}" --network-tier=PREMIUM "${GCLOUD_FLAGS[@]}"

  # Placeholder port 30000; update to svc/caddy spec.healthCheckNodePort after install-cp.
  gcloud compute health-checks describe "${NLB_HC_NAME}" --region="${REGION}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
    gcloud compute health-checks create http "${NLB_HC_NAME}" \
      --region="${REGION}" --port=30000 --request-path=/healthz "${GCLOUD_FLAGS[@]}"

  gcloud compute backend-services describe "${NLB_BACKEND_NAME}" --region="${REGION}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
    gcloud compute backend-services create "${NLB_BACKEND_NAME}" \
      --region="${REGION}" --load-balancing-scheme=EXTERNAL --protocol=TCP \
      --health-checks="${NLB_HC_NAME}" --health-checks-region="${REGION}" "${GCLOUD_FLAGS[@]}"

  local existing_backends pair ig zone
  existing_backends="$(gcloud compute backend-services describe "${NLB_BACKEND_NAME}" \
    --region="${REGION}" "${GCLOUD_FLAGS[@]}" --format='value(backends[].group)')"

  for pair in "lots-cp-ig-a:${ZONE_A}" "lots-cp-ig-b:${ZONE_B}" "lots-cp-ig-c:${ZONE_C}"; do
    IFS=: read -r ig zone <<<"${pair}"
    gcloud compute instance-groups unmanaged describe "${ig}" --zone="${zone}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
      gcloud compute instance-groups unmanaged create "${ig}" --zone="${zone}" "${GCLOUD_FLAGS[@]}"
    if [[ "${existing_backends}" != *"/zones/${zone}/instanceGroups/${ig}"* ]]; then
      gcloud compute backend-services add-backend "${NLB_BACKEND_NAME}" \
        --region="${REGION}" --instance-group="${ig}" --instance-group-zone="${zone}" \
        "${GCLOUD_FLAGS[@]}"
    fi
  done

  gcloud compute forwarding-rules describe "${NLB_FWD_NAME}" --region="${REGION}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
    gcloud compute forwarding-rules create "${NLB_FWD_NAME}" \
      --region="${REGION}" --load-balancing-scheme=EXTERNAL --ip-protocol=TCP \
      --address="${NLB_IP_NAME}" --ports=80,443,2222,9443 \
      --backend-service="${NLB_BACKEND_NAME}" --backend-service-region="${REGION}" "${GCLOUD_FLAGS[@]}"
}

guard_key_output_dir() {
  local abs_repo check_path parent base abs_out
  abs_repo="$(cd "${REPO_ROOT}" && pwd -P)"
  check_path="${KEY_OUTPUT_DIR}"
  if [[ -d "${check_path}" ]]; then
    abs_out="$(cd "${check_path}" && pwd -P)"
  else
    parent="$(dirname "${check_path}")"
    base="$(basename "${check_path}")"
    if [[ -d "${parent}" ]]; then
      abs_out="$(cd "${parent}" && pwd -P)/${base}"
    else
      abs_out="${check_path}"
    fi
  fi
  if [[ "${abs_out}" == "${abs_repo}" || "${abs_out}" == "${abs_repo}/"* ]]; then
    echo "refusing to write SA private keys inside Git repository (${abs_out}); set KEY_OUTPUT_DIR outside the repo" >&2
    return 1
  fi
  install -d -m 0700 "${KEY_OUTPUT_DIR}"
  chmod 0700 "${KEY_OUTPUT_DIR}"
}

ensure_optional_vertex_sa() {
  if [[ "${CREATE_MODEL_GATEWAY_KEY}" != "1" ]]; then
    return 0
  fi
  guard_key_output_dir

  local mg_sa="lots-model-gateway@${PROJECT_ID}.iam.gserviceaccount.com"
  gcloud iam service-accounts describe "${mg_sa}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1 ||
    gcloud iam service-accounts create lots-model-gateway \
      --display-name="Lots off-VM Model Gateway Vertex AI ADC" "${GCLOUD_FLAGS[@]}"

  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${mg_sa}" --role="roles/aiplatform.user" \
    --condition=None --billing-project="${BILLING_PROJECT}" --quiet >/dev/null

  if [[ ! -f "${KEY_OUTPUT_DIR}/model-gateway-key.json" ]]; then
    (
      umask 077
      gcloud iam service-accounts keys create "${KEY_OUTPUT_DIR}/model-gateway-key.json" \
        --iam-account="${mg_sa}" "${GCLOUD_FLAGS[@]}"
    )
    chmod 0600 "${KEY_OUTPUT_DIR}/model-gateway-key.json"
  fi
}

enable_apis
ensure_network
ensure_passthrough_nlb
ensure_optional_vertex_sa

NLB_IP="$(gcloud compute addresses describe "${NLB_IP_NAME}" --region="${REGION}" "${GCLOUD_FLAGS[@]}" --format='value(address)')"
echo "Provisioned network, Passthrough NLB (${NLB_IP}), and optional off-VM Vertex AI key under ${KEY_OUTPUT_DIR}."
