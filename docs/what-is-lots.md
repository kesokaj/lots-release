# What is Lots

Lots (Swedish for *maritime pilot*) orchestrates isolated microVM sandboxes on Kubernetes. The platform pairs unmodified Agent Substrate (`v1.1.0`) and standalone `taskd` (`apps/taskd`, `ADR-030`) with a central web portal and secure gateways.

Teams deploy Lots into any Kubernetes `v1.37+` cluster (`K3s`, `kubeadm`, or managed Kubernetes) via `make k8s-install-cp`, then adopt remote or colocated microVM broker clusters via one Rancher-style `kubectl apply` command with zero inbound broker ports (`ADR-020`).

## Core Platform Pillars

Lots aligns runtime isolation, agent primitives, and operator control under one consistent architecture.

*   **MicroVM Sandbox Runtime:** Cloud Hypervisor and KVM microVMs (`2 vCPU / 4 GiB RAM / 60Gi disk`) execute untrusted workloads with hardware isolation (`ADR-002`).
*   **Redistributable DevEx Golden Image + Read-Only Addon Volumes (`ADR-003`, `ADR-017`, `ADR-036`):** Ubuntu 24.04 `session-base:v9` ships Node 22, Go 1.27, Python 3.12 (`uv`, `ruff`), `github-cli`, `yq`, `fzf`, `bat`, `kubectl`, `helm`, `k9s`, `stern`, `docker-cli` + `buildx`, OSS `pi`, `fyr v12.2.1`, and `lots-info` (`INSTALL_GCLOUD=0` by default). Proprietary addons (`Google Chrome`, `claude`, `agy`) mount read-only via Substrate `ImageVolumeSource` (`Dockerfile.addons`).
*   **Three-Mode Session Exposure:** Work in a terminal TUI (Mode 1), a Selkies `v2.3.0` Wayland Desktop (Mode 2), or isolated `{id}.app.<domain>` web apps hosting `code-server` and previews (Mode 3).
*   **Five Gateways and Orthogonal Billing:** Sandboxes hold zero cloud keys and reach five authenticated gateways (`model-gateway`, `portal-sandbox`, `git-gateway`, `build-gateway`, `internal-proxy`). Policies pair `Restricted`, `Internal`, or `Egress Only` with `Model Garden` | `Subscription` (`ADR-013`, `ADR-017`). `Model Garden` calls cluster Vertex models; `Subscription` routes personal subscriptions via `model-gateway`.
*   **Web Portal:** A central control plane for launching workspaces, persisting tab layouts, managing encrypted vault secrets, and running headless tasks or hosted services.

## Why Move Agents Off Laptops

Running autonomous coding agents directly on developer laptops creates security exposure, unmonitored API costs, and environment drift.

*   **Unmetered API spend:** Teams lack per-session token caps across commercial AI model providers.
*   **Credential exposure:** Local agents access developer SSH keys, cloud credentials, and internal corporate networks.
*   **Environment drift:** Developers run inconsistent tool versions, making agent behavior hard to reproduce.

Centralizing agent execution in Kubernetes enforces uniform security boundaries and cost limits.

## Idle Sessions, Retention, and Resource Efficiency

Coding agents spend most of a session waiting for human input or model replies. Dedicated virtual machines waste compute capacity while developers read code or think.

Lots uses standalone `apps/taskd` and Agent Substrate (`v1.1.0`) to pack active sessions onto warm Cloud Hypervisor worker pools. Sessions suspend to SeaweedFS S3 after 15 minutes of inactivity (`IDLE_SUSPEND_SECONDS=900` default) and release CPU and memory immediately. Workload-aware `/lots/status` polling protects running builds across all egress modes, and developers can toggle keep-awake when permitted.

Users choose per-session stale-asleep retention (`7d`, `14d`, `30d`, or `Custom` up to `365d`; no forever) in the session controls drawer. Background `SessionGC` hard-deletes expired stale workspaces automatically (`ADR-034`, zero S3 upload) while preserving immutable `ended_sessions` historical archive rows.

## Developer Experience and Three Modes

Developers sign in with Google OAuth or any configured HTTPS OIDC issuer (`OIDC_ISSUER_URL`, `ADR-036`) and interact with sandboxes through three complementary modes:

1.  **Terminal TUI (Mode 1):** Open multi-instance tabs (`shell`, `claude`, `antigravity`, `pi`, `2..8`) with inline rename and persisted layouts. Run `Claude Code` (`2.1.358`), `Antigravity` (`1.6.7`), or `Pi` (`1.12.0`, `Model Garden` with `anthropic`/`vertex`, `gemini`, and `openai` routes).
2.  **Ubuntu Desktop (Mode 2):** Stream a Native Wayland desktop (`labwc`) over Selkies `v2.3.0` WebCodecs at `/lots/display` with live 1:1 resize. Run graphical tools, Google Chrome, and desktop apps inside the microVM.
3.  **Isolated-Origin Web Apps (Mode 3):** Open `code-server v4.150.0` and developer web servers at `{id}.app.<domain>`. A dynamic port scanner checks `/proc/net/tcp` and exposes listening ports safely.

`SplitPicker` launches and splits apps directly without hijacking the canvas. Users also dispatch headless tasks (Coding agent, Shell script, Batch container, or Hosted service on `*.APP_DOMAIN`) with `Edit as YAML` round-trip editing.

Normal users get a focused desktop workspace (`ADR-013`, `ADR-017`): minimal `/login`, `/` `My Workspaces` with `960x600` ANSI WebP thumbnails, centered `/new`, and a compact top bar. The sidebar provides icon-only quick actions including owner-scoped migration (`canMigrate`), Zen mode, `Cmd+K` search, checkpoints, and PWA support.

## Platform Team Controls and Gateways

Lots gives platform operators centralized visibility and hard runtime guardrails across every developer session.

| Workstation Risk | Lots Safeguard |
|---|---|
| Uncapped API spend | Model Gateway (`:80`) meters tokens and enforces `SESSION_BUDGET_USD` caps |
| Leaked cloud keys | `atenet-egress` injects `ActorJwtSource` tokens; sandboxes hold zero cloud keys |
| Credential tampering | Portal Sandbox (`:8084`) verifies Actor JWTs for `/creds/v1/*` vault delivery |
| Internal Git pollution | Git Gateway (`:8082`) provides tenant-scoped Git-on-S3 and GitHub mirroring |
| Daemon breakout | Build Gateway (`:8083`) proxies Docker builds to isolated rootless BuildKit pods |
| Operational blind spots | Admin console (`Kubernetes`, `Storage`, `Golden images`, `Model Gateway`), Control Room, and Grafana show live metrics and logs |

## Substrate and Gateway Stack

Lots pairs Kubernetes control plane services with pure Kustomize manifests under `k8s/`:

*   **Standalone `apps/taskd` (`ADR-030`):** Schedules coding sessions and stores `tasks.lots.dev/v1alpha1` CRDs in local `etcd` with zero PostgreSQL, while Portal state lives in central PostgreSQL 18 (`ADR-019`).
*   **Agent Substrate (`v1.1.0`):** Manages Cloud Hypervisor microVM worker pools with live capacity controls.
*   **SeaweedFS S3:** Stores microVM snapshots, encrypted `user-vault` blobs, `user-git` repositories, and `portal-pg-backups` dumps.
*   **Model Gateway (`:80`):** Runs `2x` stateless Postgres-backed HA replicas (`ADR-016`), enforces USD budgets, and serves the `Subscription` funnel.
*   **Portal Sandbox (`:8084`):** Serves encrypted user credentials (`/creds/v1/*`, verified by `pkg/actorjwt`) and bearer-guarded `GET /internal/internal-policy`.
*   **Git Gateway (`:8082`):** Serves authenticated HTTP Git endpoints backed by S3 storage.
*   **Build Gateway (`:8083`):** Proxies BuildKit h2c gRPC to isolated `bk-<atespace>` pods in `lots-builders`.
*   **Internal Proxy (`:8087`):** Kubernetes-native proxy for `Internal` mode private network tunnels over h2c with Actor JWT verification and zero Kubernetes RBAC.
*   **Credential Provider (`:50051`):** Runs `2x` stateless replicas serving SPIFFE gRPC credentials backed by AES-256-GCM AEAD vault storage.
*   **SSH Gateway (`:2222`):** Validates OpenSSH public keys with live SSE revocation checks.
