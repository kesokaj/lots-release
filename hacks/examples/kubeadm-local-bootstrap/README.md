# Single-Node `kubeadm` Baremetal Reference Bootstrap

> [!WARNING]
> This directory is an **unmanaged reference example only**. It is not part of the Kubernetes-agnostic Lots installer under `scripts/` (`ADR-020`) and is never invoked by `Makefile` or `scripts/platform.sh`.

Bootstrap a lean single-node baremetal Kubernetes `v1.37+` cluster with `kubeadm`, host `containerd`, Cilium eBPF, SHA-256 verified `metrics-server`, and hardened `local-path-provisioner` — with 1:1 stack parity against [`../k3s-local-bootstrap/`](../k3s-local-bootstrap/README.md).

## Installed Stack

| Component | Source / Configuration |
|---|---|
| Kubernetes | `kubeadm` / `kubelet` / `kubectl` `${KUBERNETES_VERSION}` (`v1.37.4`, pinned apt packages from `pkgs.k8s.io`, `versions.env`; GA `PodCertificateRequest` + `ClusterTrustBundle`; `skipPhases: [addon/kube-proxy]`, `failSwapOn: false`) |
| Container runtime | Host `containerd` with CRI enabled and `SystemdCgroup = true` (backs up `/etc/containerd/config.toml` and coexists safely with host `docker.service`) |
| CNI | Cilium `v1.20.6` (`kubeProxyReplacement=true`, `externalIPs.enabled=true`, `loadBalancer.serviceTopology=true`, `hubble.enabled=false`, `operator.replicas=1`, `CLUSTER_POD_CIDR` from `stack.env`) |
| Metrics | SHA-256 verified `metrics-server` `v0.9.2` (`versions.env`, `kubectl top` and Lots `ADR-029` actual-RAM rebalancer) |
| Storage | Hardened `local-path-provisioner` (`v0.0.39`) rendered from `k8s/prereqs/local-path-provisioner.yaml.tmpl` (non-root PVC safe default `StorageClass`) |
| Local `kubectl` | `0600 ~/.kube/config` for root and `SUDO_USER`/`TARGET_USER`, `/etc/profile.d/lots-kubeconfig.sh` |
| `/dev/kvm` | Intentionally left at default `0660` so `lots-agent` handles autonomous `bootID` host-prep on adoption (`ADR-041`) |

Explicitly excluded: Cilium Gateway API, Hubble UI/Relay, Headlamp, and `k9s`.

## Prerequisites

- Debian 12+ or Ubuntu 22.04+/24.04+ Linux host (`amd64` or `arm64`, minimum 2 CPUs and 1800 MB RAM, kernel `>= 6.8` recommended for Lots microVMs)
- Root privileges (`sudo`)

## Quick Start

```shell
sudo hacks/examples/kubeadm-local-bootstrap/install.sh
```

Override defaults when needed:

```shell
sudo NODE_IP=192.168.1.50 NODE_NAME=dev-node-1 TARGET_USER="${USER}" \
  hacks/examples/kubeadm-local-bootstrap/install.sh
```

## Resume After Failure

Checkpoints are stored in `/var/lib/lots-kubeadm-bootstrap/checkpoint` and root-only `0600` logs in `/var/log/lots-kubeadm-bootstrap/`. Re-run `sudo hacks/examples/kubeadm-local-bootstrap/install.sh` to resume from the last completed step, or use `--from-step <STEP>` / `--reset-checkpoints`.

> [!NOTE]
> - `kube-apiserver` listens on TCP `6443` and kubelet on `10250`; restrict those ports with a host firewall on public-facing baremetal servers.
> - Unused 24h `kubeadm` join tokens are deleted immediately after single-node init.
> - `metrics-server` uses `--kubelet-insecure-tls` because single-node `kubeadm` does not enable `serverTLSBootstrap` by default; `/opt/local-path-provisioner` is created with mode `0700`.

## Verify

```shell
export KUBECONFIG=~/.kube/config
kubectl get nodes -o wide
kubectl top nodes
kubectl api-resources --api-group=certificates.k8s.io
cilium status
kubectl get sc
```

Or run:

```shell
hacks/examples/kubeadm-local-bootstrap/install.sh --status
```

## Uninstall

Designed for dedicated single-node baremetal hosts: runs `kubeadm reset -f`, stops `kubelet`, removes Cilium/CNI/microVM processes, mountpoints, `/opt/local-path-provisioner`, and created config files; restores any backed-up `/etc/containerd/config.toml` (or removes the bootstrap-generated config); resets `/dev/kvm` to `0660`; leaves host `docker.service`, `/usr/bin/kubectl`, installed apt packages, and `/var/log/lots-kubeadm-bootstrap/` (for post-mortem inspection) untouched:

```shell
sudo hacks/examples/kubeadm-local-bootstrap/uninstall.sh --yes
```
