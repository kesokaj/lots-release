#!/usr/bin/env bash
# Reference example ONLY (not part of the ADR-020 scripts/ installer).
# Provisions 3 baremetal-style CP VMs (--no-address --no-service-account --no-scopes)
# and attaches each VM to its zonal unmanaged instance group behind the NLB.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=hacks/gcp-cp-k3s/common.sh
source "${SCRIPT_DIR}/common.sh"

init_gcp_cp_env

create_vm() {
  local name="$1" zone="$2"
  if gcloud compute instances describe "${name}" --zone="${zone}" "${GCLOUD_FLAGS[@]}" >/dev/null 2>&1; then
    echo "VM ${name} already exists in ${zone}"
    return 0
  fi
  local net_flags=(--subnet="${SUBNET_NAME}")
  if [[ "${SUBNET_NAME}" != projects/* ]]; then
    net_flags+=(--network="${VPC_NAME}")
  fi
  gcloud compute instances create "${name}" \
    --zone="${zone}" \
    --machine-type="${MACHINE_TYPE}" \
    --image-family=ubuntu-2404-lts-amd64 \
    --image-project=ubuntu-os-cloud \
    --boot-disk-size="${BOOT_DISK_GB}GB" \
    --boot-disk-type=pd-ssd \
    --boot-disk-auto-delete \
    --no-address \
    --no-service-account \
    --no-scopes \
    --no-enable-nested-virtualization \
    "${net_flags[@]}" \
    --tags=lots-cp,lots-vm-ingress \
    --shielded-secure-boot \
    --shielded-vtpm \
    --shielded-integrity-monitoring \
    "${GCLOUD_FLAGS[@]}"
}

attach_ig() {
  local name="$1" zone="$2" ig="$3" existing
  existing="$(gcloud compute instance-groups unmanaged list-instances "${ig}" \
    --zone="${zone}" "${GCLOUD_FLAGS[@]}" --format='value(instance.basename())')"
  if grep -qxF "${name}" <<<"${existing}"; then
    return 0
  fi
  gcloud compute instance-groups unmanaged add-instances "${ig}" \
    --zone="${zone}" --instances="${name}" "${GCLOUD_FLAGS[@]}"
}

pids=()
for pair in "lots-cp-1:${ZONE_A}:lots-cp-ig-a" "lots-cp-2:${ZONE_B}:lots-cp-ig-b" "lots-cp-3:${ZONE_C}:lots-cp-ig-c"; do
  IFS=: read -r name zone _ig <<<"${pair}"
  create_vm "${name}" "${zone}" &
  pids+=("$!")
done
wait_pids "${pids[@]}"

for pair in "lots-cp-1:${ZONE_A}:lots-cp-ig-a" "lots-cp-2:${ZONE_B}:lots-cp-ig-b" "lots-cp-3:${ZONE_C}:lots-cp-ig-c"; do
  IFS=: read -r name zone ig <<<"${pair}"
  attach_ig "${name}" "${zone}" "${ig}"
done

gcloud compute instances list --filter='name~^lots-cp-' "${GCLOUD_FLAGS[@]}" \
  --format='table(name,zone.basename(),status,networkInterfaces[0].networkIP,networkInterfaces[0].accessConfigs[0].natIP,serviceAccounts[0].email,tags.items.list())'
