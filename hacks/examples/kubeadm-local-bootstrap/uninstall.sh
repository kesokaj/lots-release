#!/usr/bin/env bash
# Reference example ONLY (not part of the ADR-020 scripts/ installer).
# Completely removes the single-node kubeadm + Cilium + metrics-server +
# local-path cluster created by install.sh, resets /dev/kvm to 0660, restores
# any backed-up containerd config, and preserves host docker.service and
# /usr/bin/kubectl.
set -euo pipefail

readonly STATE_DIR="/var/lib/lots-kubeadm-bootstrap"
readonly PROFILE_KUBECONFIG="/etc/profile.d/lots-kubeconfig.sh"
readonly MOUNTS_FILE="${LOTS_MOUNTS_FILE:-/proc/mounts}"

ASSUME_YES=0

log_info() { printf '[INFO] %s %s\n' "$(date '+%H:%M:%S')" "$*"; }
log_ok()   { printf '[OK]   %s %s\n' "$(date '+%H:%M:%S')" "$*"; }
log_warn() { printf '[WARN] %s %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
log_err()  { printf '[ERR]  %s %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die()      { log_err "$*"; exit 1; }

show_usage() {
  cat <<'EOF'
Usage: sudo ./uninstall.sh [--yes]

Remove the single-node kubeadm + Cilium + metrics-server + local-path cluster
installed by install.sh. Preserves host docker.service and /usr/bin/kubectl.
Resets /dev/kvm to 0660.

Options:
  -y, --yes   Confirm destructive removal without interactive prompt
  -h, --help  Show this help message

Environment overrides:
  TARGET_USER Non-root local user whose ~/.kube/config should also be removed (default: SUDO_USER)
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -y|--yes)
        ASSUME_YES=1
        shift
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

confirm_uninstall() {
  if (( ASSUME_YES == 1 )); then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    die "refusing non-interactive uninstall without --yes"
  fi
  local reply=""
  printf "This will permanently delete the local kubeadm cluster and /opt/local-path-provisioner. Type 'yes' to continue: "
  read -r reply
  [[ "${reply}" == "yes" ]] || die "uninstall aborted"
}

check_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "this script must be run as root (use sudo)"
  fi
}

find_pids_by_exe() {
  local name="$1" proc_dir pid exe base
  for proc_dir in /proc/[0-9]*; do
    [[ -d "${proc_dir}" ]] || continue
    pid="${proc_dir#/proc/}"
    [[ "${pid}" != "$$" && "${pid}" != "${PPID}" ]] || continue
    exe="$(readlink "${proc_dir}/exe" 2>/dev/null || true)"
    [[ -n "${exe}" ]] || continue
    exe="${exe% (deleted)}"
    base="${exe##*/}"
    if [[ "${base}" == "${name}" ]]; then
      printf '%s\n' "${pid}"
    fi
  done
}

kill_exact_proc() {
  local name="$1" pids pid
  # Match by /proc/<pid>/exe basename so 16+ char names like cloud-hypervisor
  # are not missed by Linux's 15-char /proc/<pid>/comm truncation.
  pids="$(find_pids_by_exe "${name}")"
  if [[ -z "${pids}" ]]; then
    return 0
  fi
  for pid in ${pids}; do
    kill -TERM "${pid}" 2>/dev/null || true
  done
  sleep 1
  pids="$(find_pids_by_exe "${name}")"
  for pid in ${pids}; do
    kill -KILL "${pid}" 2>/dev/null || true
  done
}

list_mounts_matching() {
  local mode="$1" target="$2" raw_lines raw_mp decoded
  if [[ "${MOUNTS_FILE}" == "/proc/mounts" ]] && command -v findmnt >/dev/null 2>&1; then
    raw_lines="$(findmnt -rn -o TARGET)" || die "failed to inspect active mounts via findmnt"
    while IFS= read -r decoded; do
      [[ -n "${decoded}" ]] || continue
      if [[ "${mode}" == "dir" ]]; then
        if [[ "${decoded}" == "${target}" || "${decoded}" == "${target}/"* ]]; then
          printf '%s\n' "${decoded}"
        fi
      else
        if [[ "${decoded}" == "${target}"* ]]; then
          printf '%s\n' "${decoded}"
        fi
      fi
    done < <(printf '%s\n' "${raw_lines}" | sort -r)
    return 0
  fi

  [[ -r "${MOUNTS_FILE}" ]] || die "mount table not readable: ${MOUNTS_FILE}"
  raw_lines="$(awk '{print $2}' "${MOUNTS_FILE}")" || die "failed to read mount table: ${MOUNTS_FILE}"
  while IFS= read -r raw_mp; do
    [[ -n "${raw_mp}" ]] || continue
    printf -v decoded '%b' "${raw_mp}"
    if [[ "${mode}" == "dir" ]]; then
      if [[ "${decoded}" == "${target}" || "${decoded}" == "${target}/"* ]]; then
        printf '%s\n' "${decoded}"
      fi
    else
      if [[ "${decoded}" == "${target}"* ]]; then
        printf '%s\n' "${decoded}"
      fi
    fi
  done < <(printf '%s\n' "${raw_lines}" | sort -r)
}

unmount_under() {
  local dir="$1" mp
  while IFS= read -r mp; do
    [[ -n "${mp}" ]] || continue
    umount "${mp}" 2>/dev/null || umount -lf "${mp}" 2>/dev/null || true
  done < <(list_mounts_matching dir "${dir}")
}

unmount_prefix() {
  local prefix="$1" mp
  while IFS= read -r mp; do
    [[ -n "${mp}" ]] || continue
    umount "${mp}" 2>/dev/null || umount -lf "${mp}" 2>/dev/null || true
  done < <(list_mounts_matching prefix "${prefix}")
}

assert_no_active_mounts() {
  local dir="$1" remaining
  remaining="$(list_mounts_matching dir "${dir}")"
  if [[ -n "${remaining}" ]]; then
    die "refusing rm -rf: active mountpoints remain under ${dir}: ${remaining}"
  fi
}

remove_user_kubeconfig() {
  local candidate="${TARGET_USER:-${SUDO_USER:-}}" entry user_home
  if [[ ! -L /root/.kube && -f /root/.kube/config && ! -L /root/.kube/config ]]; then
    rm -f /root/.kube/config
  fi
  if [[ -n "${candidate}" && "${candidate}" != "root" && "${candidate}" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]]; then
    entry="$(getent passwd -- "${candidate}" || true)"
    if [[ -n "${entry}" ]]; then
      user_home="$(printf '%s' "${entry}" | cut -d: -f6)"
      if [[ -n "${user_home}" && "${user_home}" != "/" && ! -L "${user_home}" && ! -L "${user_home}/.kube" && -f "${user_home}/.kube/config" && ! -L "${user_home}/.kube/config" ]]; then
        if command -v runuser >/dev/null 2>&1; then
          runuser -u "${candidate}" -- rm -f "${user_home}/.kube/config" || true
        else
          rm -f "${user_home}/.kube/config"
        fi
      fi
    fi
  fi
}

main() {
  parse_args "$@"
  confirm_uninstall
  check_root

  log_info "Resetting kubeadm cluster..."
  if command -v kubeadm >/dev/null 2>&1; then
    kubeadm reset -f --cri-socket unix:///run/containerd/containerd.sock || kubeadm reset -f || log_warn "kubeadm reset returned non-zero; continuing cleanup"
  fi

  log_info "Stopping kubelet (preserving host docker.service and containerd)..."
  systemctl disable --now kubelet 2>/dev/null || true
  systemctl reset-failed kubelet 2>/dev/null || true

  log_info "Stopping lingering Cilium and microVM processes..."
  kill_exact_proc cilium-envoy
  kill_exact_proc cloud-hypervisor
  kill_exact_proc virtiofsd
  kill_exact_proc atelet

  log_info "Unmounting Cilium and kubelet mountpoints..."
  unmount_under /run/cilium/cgroupv2
  unmount_under /var/lib/kubelet
  unmount_prefix /run/netns/cni-

  assert_no_active_mounts /var/lib/kubelet

  log_info "Removing Cilium interfaces and BPF state..."
  if command -v ip >/dev/null 2>&1; then
    local iface
    for iface in cilium_net cilium_host cilium_vxlan kube-ipvs0; do
      ip link delete "${iface}" 2>/dev/null || true
    done
    while IFS= read -r iface; do
      [[ -n "${iface}" ]] || continue
      ip link delete "${iface}" 2>/dev/null || true
    done < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -E '^(lxc[0-9a-f]{5,}|lxc_health|ate[0-9]+|ate-)' || true)
  fi
  rm -rf /sys/fs/bpf/tc/globals/cilium_* /sys/fs/bpf/cilium

  log_info "Removing kubeadm, CNI, storage, and Lots host-prep files..."
  rm -rf \
    /etc/kubernetes \
    /var/lib/kubelet \
    /var/lib/etcd \
    /etc/cni/net.d \
    /opt/cni \
    /run/cilium \
    /var/run/cilium \
    /opt/local-path-provisioner \
    /etc/modules-load.d/k8s.conf \
    /etc/sysctl.d/99-k8s.conf \
    /etc/sysctl.d/99-lots-k8s.conf \
    /etc/udev/rules.d/99-lots-kvm.rules \
    /etc/srv/kubernetes/cri_auth_config.yaml \
    "${PROFILE_KUBECONFIG}"

  if [[ -f "${STATE_DIR}/containerd.config.toml.bak" && ! -L "${STATE_DIR}/containerd.config.toml.bak" ]]; then
    cp -p "${STATE_DIR}/containerd.config.toml.bak" /etc/containerd/config.toml
    if systemctl is-active --quiet containerd 2>/dev/null; then
      systemctl restart containerd || true
    fi
    log_ok "restored original /etc/containerd/config.toml (mode preserved)"
  elif [[ -f "${STATE_DIR}/containerd.config.created" && ! -L "${STATE_DIR}/containerd.config.created" ]]; then
    rm -f /etc/containerd/config.toml
    if systemctl is-active --quiet containerd 2>/dev/null; then
      systemctl restart containerd || true
    fi
    log_ok "removed bootstrap-generated /etc/containerd/config.toml"
  fi

  if [[ -f "${STATE_DIR}/managed-cilium" && ! -L "${STATE_DIR}/managed-cilium" ]]; then
    rm -f /usr/local/bin/cilium
  fi
  rm -rf "${STATE_DIR}"

  remove_user_kubeconfig

  if [[ -c /dev/kvm && ! -L /dev/kvm ]]; then
    chmod 0660 /dev/kvm
    log_ok "reset /dev/kvm permissions to 0660"
  fi
  if command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules 2>/dev/null || true
  fi
  sysctl --system >/dev/null 2>&1 || true

  log_ok "kubeadm local bootstrap uninstalled (host docker.service and /usr/bin/kubectl left untouched)."
}

main "$@"
