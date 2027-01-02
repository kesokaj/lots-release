# Reference Hacks (Non-Installer Examples)

> [!WARNING]
> Scripts under `hacks/` are **unmanaged reference examples only**. They are not part of the Kubernetes-agnostic Lots installer under `scripts/` (`ADR-020`) and are never invoked by `Makefile` or `scripts/platform.sh`.

## `hacks/examples/` (Single-Node Baremetal Reference Bootstraps)

Two lean, copy-and-run baremetal/on-prem single-node reference bootstrap examples with 1:1 stack parity:

- [`hacks/examples/k3s-local-bootstrap/`](examples/k3s-local-bootstrap/README.md) — K3s `v1.37.4+k3s1` (SHA-256 verified binary + static `k3s.service`), embedded `containerd`, Cilium eBPF `v1.20.6` (`kubeProxyReplacement=true`, `externalIPs.enabled=true`, `loadBalancer.serviceTopology=true`, `hubble.enabled=false`, `operator.replicas=1`), built-in `metrics-server`, hardened `local-path-provisioner` (`v0.0.39` from `k8s/prereqs/local-path-provisioner.yaml.tmpl`), marked `/usr/local/bin/kubectl` wrapper + `0600 ~/.kube/config`, checkpoint/resume, and full `uninstall.sh`.
- [`hacks/examples/kubeadm-local-bootstrap/`](examples/kubeadm-local-bootstrap/README.md) — `kubeadm` `v1.37.4` (`skipPhases: [addon/kube-proxy]`, `failSwapOn: false`), host `containerd` with CRI + `SystemdCgroup = true` (coexisting safely with `docker.service`), Cilium eBPF `v1.20.6` (identical flags, no Hubble), SHA-256 verified `metrics-server` (`v0.9.2`), hardened `local-path-provisioner` (`v0.0.39`), `0600 ~/.kube/config`, checkpoint/resume, and full `uninstall.sh`.

Both examples read locked versions from `versions.env` and CIDRs from `stack.env`, leave `/dev/kvm` untouched at `0660` on install (so `lots-agent` performs autonomous `bootID` host-prep on adoption per `ADR-041`), reset `/dev/kvm` to `0660` on `uninstall.sh --yes` without disturbing host `docker.service` or `/usr/bin/kubectl`, and exclude Cilium Gateway API, Hubble UI/Relay, Headlamp, and `k9s`.

```shell
# K3s single-node baremetal reference
sudo hacks/examples/k3s-local-bootstrap/install.sh
sudo hacks/examples/k3s-local-bootstrap/uninstall.sh --yes

# kubeadm single-node baremetal reference (Debian/Ubuntu)
sudo hacks/examples/kubeadm-local-bootstrap/install.sh
sudo hacks/examples/kubeadm-local-bootstrap/uninstall.sh --yes
```

## `hacks/gcp-cp-k3s/`

Parameterized reference scripts for standing up a fresh **3-node K3s `v1.37+` HA Control Plane** on baremetal-style GCP VMs (`--no-address --no-service-account --no-scopes`) behind a Regional External Passthrough Network Load Balancer (L4 TCP passthrough so in-cluster Caddy terminates ACME HTTPS and TLS 1.3 mTLS).

### Prerequisites

- Workstation: `gcloud`, `envsubst` (`gettext`), `bash >= 4.4`, and IAM permissions in `PROJECT_ID`.
- Off-VM credentials: `01-provision-network-nlb.sh` optionally mints one `0600` SA JSON key under `KEY_OUTPUT_DIR` (default `~/.lots/`, outside the Git worktree) that is **never** attached to any VM (platform images pull anonymously from public `ghcr.io/kesokaj/lots-release` per `ADR-039`, so zero GAR SA/key is needed):
  - `model-gateway-key.json` (`lots-model-gateway`, `roles/aiplatform.user`, optional via `CREATE_MODEL_GATEWAY_KEY=1`)

### Quick Start

1. Copy the environment template outside Git (never commit real values):
   ```bash
   cp hacks/gcp-cp-k3s/env.example ~/.lots-gcp-cp.env
   chmod 0600 ~/.lots-gcp-cp.env
   ```
2. Edit `~/.lots-gcp-cp.env` with your `PROJECT_ID`, optional `BILLING_PROJECT`, `REGION`, `ZONE_A`/`ZONE_B`/`ZONE_C`, and network settings (`CREATE_NETWORK=0` when reusing an existing landing-zone VPC/subnet; `CREATE_FIREWALL_RULES=0` only when the landing zone already provides IAP, internal CP, and NLB health-check firewall rules). CLI env vars override `ENV_FILE` values.
3. Run the three provisioning/bootstrap stages from your workstation:
   ```bash
   ENV_FILE=~/.lots-gcp-cp.env hacks/gcp-cp-k3s/01-provision-network-nlb.sh
   ENV_FILE=~/.lots-gcp-cp.env hacks/gcp-cp-k3s/02-provision-cp-vms.sh
   ENV_FILE=~/.lots-gcp-cp.env hacks/gcp-cp-k3s/03-bootstrap-k3s-cilium.sh
   ```
4. Point DNS `A` records (`PORTAL_DOMAIN`, `BROKER_DOMAIN`, `*.${APP_DOMAIN}`) directly (unproxied) at the reserved NLB IP (`${NLB_IP_NAME}`, printed by step 3).
5. If using optional Vertex AI (`PROJECT_ID` set), stage `model-gateway-key.json` (mode `0600`) onto `lots-cp-1:~/.lots/` and set `GCP_CREDENTIALS_FILE=/home/<VM_USER>/.lots/model-gateway-key.json` in `config.env` (required when `PROJECT_ID` is set per `BUG-076`/`ADR-038`). Platform images pull anonymously from public `ghcr.io/kesokaj/lots-release` (no registry pull key required). Run on `lots-cp-1` (under `ADR-038`, `make k8s-install-cp` installs Caddy + `oauth2-proxy`, local LGTM, and `super_admin`-only `KUBE_ACCESS_CP_MODE=admin` by default; pass `--with-cp-kube-access=disabled` or `--with-cp-kube-access=view` to restrict CP kubeconfig access):
   ```bash
   KUBECONFIG=~/.kube/config make k8s-install-cp \
     PLATFORM_FLAGS="--ingress-external-ip <NLB_IP>"
   # Then install the golden session runtime image into in-cluster CP Zot (ADR-039):
   KUBECONFIG=~/.kube/config make install-session-image
   ```
6. Read `svc/caddy`'s allocated `spec.healthCheckNodePort` on `lots-cp-1`, then update the regional HTTP health check (and optionally tighten `lots-allow-nlb-healthcheck`) from your workstation:
   ```bash
   # On lots-cp-1 (via IAP SSH):
   HC_PORT="$(KUBECONFIG=~/.kube/config kubectl -n lots-cp get svc caddy -o jsonpath='{.spec.healthCheckNodePort}')"
   echo "HC_PORT=${HC_PORT}"

   # On workstation (set HC_PORT=<port> to the non-empty value printed above):
   HC_PORT=<port>
   test -n "${HC_PORT}" && gcloud compute health-checks update http "${NLB_HC_NAME:-lots-cp-caddy-hc}" \
     --region="${REGION:-europe-north2}" --project="${PROJECT_ID}" \
     --billing-project="${BILLING_PROJECT:-${PROJECT_ID}}" \
     --port="${HC_PORT}"
   # Optional: narrow lots-allow-nlb-healthcheck from 30000-32767 to tcp:${HC_PORT}
   gcloud compute firewall-rules update lots-allow-nlb-healthcheck \
     --project="${PROJECT_ID}" --billing-project="${BILLING_PROJECT:-${PROJECT_ID}}" \
     --rules="tcp:${HC_PORT}"
   ```
