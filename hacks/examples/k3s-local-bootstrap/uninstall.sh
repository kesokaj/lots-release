#!/usr/bin/env bash
# Reference example ONLY (not part of the ADR-020 scripts/ installer).
# Completely removes the single-node K3s + Cilium + local-path cluster created
# by install.sh, resets /dev/kvm to 0660, and preserves host docker.service
# and /usr/bin/kubectl.
set -euo pipefail

readonly STATE_DIR="/var/lib/lots-k3s-bootstrap"
readonly KUBECTL_WRAPPER="/usr/local/bin/kubectl"
readonly KUBECTL_WRAPPER_MARKER="lots-k3s-local-bootstrap-wrapper"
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

Remove the single-node K3s + Cilium + local-path cluster installed by install.sh.
Preserves host docker.service and /usr/bin/kubectl. Resets /dev/kvm to 0660.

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
  printf "This will permanently delete the local K3s cluster and /opt/local-path-provisioner. Type 'yes' to continue: "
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

kill_k3s_shims() {
  local pid cmdline
  for pid in /proc/[0-9]*; do
    pid="${pid#/proc/}"
    [[ "${pid}" != "$$" && "${pid}" != "${PPID}" ]] || continue
    [[ -r "/proc/${pid}/cmdline" ]] || continue
    cmdline="$(tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null || true)"
    if [[ "${cmdline}" == *containerd-shim* && ( "${cmdline}" == */run/k3s* || "${cmdline}" == */var/lib/rancher/k3s* ) ]]; then
      kill -TERM "${pid}" 2>/dev/null || true
    fi
  done
  sleep 1
  for pid in /proc/[0-9]*; do
    pid="${pid#/proc/}"
    [[ "${pid}" != "$$" && "${pid}" != "${PPID}" ]] || continue
    [[ -r "/proc/${pid}/cmdline" ]] || continue
    cmdline="$(tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null || true)"
    if [[ "${cmdline}" == *containerd-shim* && ( "${cmdline}" == */run/k3s* || "${cmdline}" == */var/lib/rancher/k3s* ) ]]; then
      kill -KILL "${pid}" 2>/dev/null || true
    fi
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
    # Decode /proc/mounts octal escapes (such as \040 for space).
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

  log_info "Stopping k3s.service..."
  systemctl disable --now k3s 2>/dev/null || true
  rm -f /etc/systemd/system/k3s.service
  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed k3s 2>/dev/null || true

  log_info "Stopping lingering K3s, Cilium, and microVM processes (preserving docker.service)..."
  kill_exact_proc k3s
  kill_k3s_shims
  kill_exact_proc cilium-envoy
  kill_exact_proc cloud-hypervisor
  kill_exact_proc virtiofsd
  kill_exact_proc atelet

  log_info "Unmounting Cilium, K3s, and kubelet mountpoints..."
  unmount_under /run/cilium/cgroupv2
  unmount_under /run/k3s
  unmount_under /var/lib/kubelet
  unmount_under /var/lib/rancher/k3s
  unmount_prefix /run/netns/cni-

  assert_no_active_mounts /run/k3s
  assert_no_active_mounts /var/lib/kubelet
  assert_no_active_mounts /var/lib/rancher/k3s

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

  log_info "Removing K3s, CNI, storage, and Lots host-prep files..."
  rm -rf \
    /etc/rancher/k3s \
    /var/lib/rancher/k3s \
    /var/lib/kubelet \
    /etc/cni/net.d \
    /opt/cni \
    /run/cilium \
    /var/run/cilium \
    /run/k3s \
    /opt/local-path-provisioner \
    /etc/modules-load.d/k8s.conf \
    /etc/sysctl.d/99-k8s.conf \
    /etc/sysctl.d/99-lots-k8s.conf \
    /etc/udev/rules.d/99-lots-kvm.rules \
    /etc/srv/kubernetes/cri_auth_config.yaml \
    "${PROFILE_KUBECONFIG}"

  if [[ -f "${STATE_DIR}/managed-cilium" && ! -L "${STATE_DIR}/managed-cilium" ]]; then
    rm -f /usr/local/bin/cilium
  fi
  if [[ -f /usr/local/bin/k3s && ! -L /usr/local/bin/k3s ]]; then
    rm -f /usr/local/bin/k3s
  fi
  rm -rf "${STATE_DIR}"

  if [[ -f "${KUBECTL_WRAPPER}" && ! -L "${KUBECTL_WRAPPER}" ]] && grep -qF "${KUBECTL_WRAPPER_MARKER}" "${KUBECTL_WRAPPER}" 2>/dev/null; then
    rm -f "${KUBECTL_WRAPPER}"
  fi
  local link
  for link in crictl ctr; do
    if [[ -L "/usr/local/bin/${link}" && "$(readlink "/usr/local/bin/${link}")" == "/usr/local/bin/k3s" ]]; then
      rm -f "/usr/local/bin/${link}"
    fi
  done

  remove_user_kubeconfig

  if [[ -c /dev/kvm && ! -L /dev/kvm ]]; then
    chmod 0660 /dev/kvm
    log_ok "reset /dev/kvm permissions to 0660"
  fi
  if command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules 2>/dev/null || true
  fi
  sysctl --system >/dev/null 2>&1 || true

  log_ok "K3s local bootstrap uninstalled (host docker.service and /usr/bin/kubectl left untouched)."
}

main "$@"
