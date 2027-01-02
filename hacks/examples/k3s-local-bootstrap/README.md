# Single-Node K3s Baremetal Reference Bootstrap

> [!WARNING]
> This directory is an **unmanaged reference example only**. It is not part of the Kubernetes-agnostic Lots installer under `scripts/` (`ADR-020`) and is never invoked by `Makefile` or `scripts/platform.sh`.

Bootstrap a lean single-node baremetal Kubernetes `v1.37+` cluster with K3s, Cilium eBPF, built-in `metrics-server`, and hardened `local-path-provisioner` — with 1:1 stack parity against [`../kubeadm-local-bootstrap/`](../kubeadm-local-bootstrap/README.md).

## Installed Stack

| Component | Source / Configuration |
|---|---|
| Kubernetes | K3s `${KUBERNETES_VERSION}+k3s1` (`v1.37.4+k3s1`, SHA-256 verified binary, `versions.env`; GA `PodCertificateRequest` + `ClusterTrustBundle`) |
| Container runtime | K3s embedded `containerd` (coexists safely with host `docker.service`) |
| CNI | Cilium `v1.20.6` (`kubeProxyReplacement=true`, `externalIPs.enabled=true`, `loadBalancer.serviceTopology=true`, `hubble.enabled=false`, `operator.replicas=1`, `CLUSTER_POD_CIDR` from `stack.env`) |
| Metrics | Built-in K3s `metrics-server` (`kubectl top` and Lots `ADR-029` actual-RAM rebalancer) |
| Storage | Hardened `local-path-provisioner` (`v0.0.39`) rendered from `k8s/prereqs/local-path-provisioner.yaml.tmpl` (non-root PVC safe default `StorageClass`) |
| Local `kubectl` | `0600 ~/.kube/config` for root and `SUDO_USER`/`TARGET_USER`, marked `/usr/local/bin/kubectl` wrapper (never touches `/usr/bin/kubectl`), `/etc/profile.d/lots-kubeconfig.sh` |
| `/dev/kvm` | Intentionally left at default `0660` so `lots-agent` handles autonomous `bootID` host-prep on adoption (`ADR-041`) |

Explicitly excluded: Cilium Gateway API, Hubble UI/Relay, Headlamp, and `k9s`.

## Prerequisites

- Ubuntu 22.04+/24.04+ or Debian 12+ Linux host (`amd64` or `arm64`, kernel `>= 6.8` recommended for Lots microVMs)
- Root privileges (`sudo`) and `curl`, `sha256sum`, `tar`, `systemctl`, `ip`, `envsubst` (`gettext-base`)

## Quick Start

```shell
sudo hacks/examples/k3s-local-bootstrap/install.sh
```

Override defaults when needed:

```shell
sudo NODE_IP=192.168.1.50 NODE_NAME=dev-node-1 TARGET_USER="${USER}" \
  hacks/examples/k3s-local-bootstrap/install.sh
```

## Resume After Failure

Checkpoints are stored in `/var/lib/lots-k3s-bootstrap/checkpoint` and root-only `0600` logs in `/var/log/lots-k3s-bootstrap/`. Re-run `sudo hacks/examples/k3s-local-bootstrap/install.sh` to resume from the last completed step, or use `--from-step <STEP>` / `--reset-checkpoints`.

> [!NOTE]
> K3s listens on TCP `6443` and kubelet `10250` on the host interfaces; restrict those ports with a host firewall on public-facing baremetal servers. `/opt/local-path-provisioner` is created with mode `0700` to keep `local-path` PVC volumes private from unprivileged local OS users.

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
hacks/examples/k3s-local-bootstrap/install.sh --status
```

## Uninstall

Designed for dedicated single-node baremetal hosts: removes K3s, Cilium, microVM/CNI processes, mountpoints, `/opt/local-path-provisioner`, and created config files; resets `/dev/kvm` to `0660`; leaves host `docker.service`, `/usr/bin/kubectl`, and `/var/log/lots-k3s-bootstrap/` (for post-mortem inspection) untouched:

```shell
sudo hacks/examples/k3s-local-bootstrap/uninstall.sh --yes
```
