# Frequently Asked Questions

This guide explains Lots security guarantees, deployment priorities, sandbox constraints, and troubleshooting steps. Use these checks to diagnose cluster access, OAuth sign-in, session resume, and gateway errors.

## Security Model and Boundaries

Lots applies defense-in-depth isolation between untrusted coding agent code, control plane services, and cloud credentials.

*   **Orthogonal `Model Garden` | `Subscription` and 3-mode egress (`ADR-013`, `ADR-017`):** Every session picks one network mode independently of billing (`clusterVertex` wire key). All three modes retain Lots platform services (`model-gateway:80`, `portal-sandbox:8084`, `git-gateway:8082`, `build-gateway:8083`).
    *   `Model Garden` (`clusterVertex: true`) calls cluster Vertex USD-billed models via `model-gateway`. `Subscription` (`clusterVertex: false`) routes personal subscriptions through `model-gateway` across all three modes (including `agy remote-control` via `jetski-webchannel.googleapis.com`; `www.googleapis.com` stays blocked on the opaque TLS tunnel, causing only a non-fatal startup `userinfo` warning). `Pi` requires `Model Garden`.
    *   `Restricted`: Lots platform services only (no public internet or private network egress).
    *   `Internal`: Lots services plus private networks via `internal-proxy:8087` (RFC 1918 minus auto-discovered cluster CIDRs). `internalAllowAll` allows non-excluded private CIDRs by default; admins can lock down per scope.
    *   `Egress Only`: Lots services and public HTTPS (`*:443`) without `internal-proxy`. Blocks RFC 1918 and cloud metadata. Ubuntu APT uses `https://mirrors.edge.kernel.org/ubuntu/` with official GPG `Signed-By`.
*   **5-domain group policy:** Policies resolve across Apps, Egress, Quotas/Keep-Awake, Feature Permissions, and Model Policies (`User > Group Priority DESC, ID ASC > Global`; `nil` inherits). Manage groups in **Admin -> Groups**.
*   **Cryptographic actor authentication:** `atenet-egress` injects short-lived Actor JWTs verified by `pkg/actorjwt` (`ADR-005`). Sandboxes hold zero cloud or cluster keys.
*   **Owner email privacy boundary:** Portal injects `LOTS_OWNER_EMAIL` into the owner's interactive microVM only (`/run/lots/session.env`) for Banner B and `lots-info`. Portal strips it from `/api/me/sessions/{id}/yaml` and never sends it to `model-gateway`, Loki, or Mimir (`LOTS_USER` stays unchanged).
*   **Hardware-level worker isolation:** Sessions run inside Cloud Hypervisor + KVM microVMs (`2 vCPU / 4 GiB RAM / 60Gi` disk) managed by Agent Substrate (`ADR-002`). GCE broker VMs enable nested virtualization (`/dev/kvm`), while control-plane VMs disable it (`--no-enable-nested-virtualization`).
*   **Daemonless container builds:** Sandboxes ship `docker-cli` and `buildx` with zero in-VM Docker daemon. Builds route through `build-gateway:8083` to rootless BuildKit pods in `lots-builders`.
*   **Mutable model catalog and budgets:** Model Gateway starts empty (`models: {}`) with zero built-in models. Admins manage models in **Admin -> Model Gateway**, synced daily with Google Cloud Billing (`C7E2-9256-1C43`).
*   **Encrypted user secrets vault:** Portal encrypts user vault secrets in S3 `user-vault` with AES-256-GCM (`secret/lots-user-secrets-kek`, mode `0440`).
*   **TLS 1.3 mTLS + ES256 outbound broker choke-point (`ADR-014`, `ADR-020`):** `lots-agent` and `broker-gateway` dial strictly outbound to DNS-only `BROKER_DOMAIN:443` with TLS 1.3 mTLS (`ConfigMap/broker-ca`), SPIFFE URI SANs, ES256 `X-Lots-Broker-JWT` tokens, and tiered `jti` replay checks on Caddy-isolated `portal:8089`. Broker clusters open zero inbound ports.
*   **2-registry OCI split (`ADR-012`, `ADR-019`–`ADR-025`, `ADR-030`, `ADR-036`, `ADR-039`, `ADR-042`):** Public GHCR (`ghcr.io/kesokaj/lots-release`, or any custom OCI v2 `IMAGE_REGISTRY`) stores the 14 platform images and signed `bundle:<channel>` artifacts anonymously. In-cluster HTTPS Zot (`zot.lots-cp.svc.cluster.local:5000/golden/*`, backed by SeaweedFS `lots-images`) stores `session-base:vN`, optional proprietary `session-addons-{chrome,agents}:vN` volume images, custom golden images, and sandbox builds. Remote adopted brokers hold zero registry keys and pull allowlisted platform images via `https://<PORTAL_DOMAIN>/v2/*` and golden images via `/v2/zot/golden/*` (external-org brokers pull only the 6 platform repos plus `session-base`). Colocated clusters pull directly from GHCR and CP Zot.
*   **Ephemeral GitHub HTTPS clones:** Selecting `github` workspace mode clones public or private repositories into `tmpfs` (`/tmp/lots-git/`) using `/internal/sandbox/vault/github-token` without persisting tokens on disk.
*   **Cross-tenant `/images` isolation:** Zot `htpasswd` RBAC and Portal `user_image_metadata` scope pushes and private pulls per owner. Read-only cross-user pulls require explicit sharing.

## Deployment Model (Single "Install in Kubernetes" Mode)

How does Lots deploy across Kubernetes distributions (`ADR-020`)?

*   **One Kubernetes-agnostic installer:** Install the control plane on any Kubernetes `v1.37+` cluster via `make k8s-install-cp`. Adopt microVM brokers with one `kubectl apply` command after real `/dev/kvm`, kernel `>= 6.8`, and `certificates.k8s.io/v1` GA `PodCertificateRequest` probes.
*   **Signed OCI auto-update (`ADR-025`, `ADR-039`):** Zero-ingress `lots-updater` verifies ES256-signed `bundle:stable` or `bundle:canary` OCI artifacts from `IMAGE_REGISTRY` (default public `ghcr.io/kesokaj/lots-release`). It then updates the 10 allowlisted control-plane Deployments. `Super Admin` sets `notify`, `auto`, or `paused` mode in **Admin -> Updates**. Broker upgrades run in place via `BrokerUpgradeSpec`. They keep running microVMs and `ActiveImageProfile` intact.
*   **Local verification gates:** Lots uses local `make test`, `make test-chokepoint`, `make test-e2e`, `make test-e2e-dev`, `make test-linux`, `make test-pg`, and `make hooks-install` with zero `.github/workflows/` CI and no semver release tags.

## Session Constraints, Migration, and Retention

Sandboxes enforce strict runtime limits to protect cluster capacity and corporate infrastructure.

*   **Network isolation:** Outbound traffic follows the session network mode and `Model Garden` | `Subscription` choice. Even in `restricted` mode, `Subscription` routes through `model-gateway` (including `agy remote-control`; `www.googleapis.com` stays blocked).
*   **Multi-instance tabs and thumbnails:** Coding agents (`shell`, `claude`, `antigravity`, `pi`) support up to 8 instances (`-[2-8]`) with inline tab rename and persisted `workspace_state` (8 KiB cap, max 16 tabs). Portal stores one overwritten `960x600` ANSI WebP preview (`<= 128 KiB`, owner-only) per workspace in `session_thumbnails`.
*   **Workspace persistence:** Files under `/workspace` and `/home/ubuntu` (symlinked to `/workspace/.home`) survive idle suspension and resume. Files in `/tmp` are ephemeral.
*   **Workload-aware idle suspend:** Sessions suspend to SeaweedFS S3 after `IDLE_SUSPEND_SECONDS` (default 900 seconds) of inactivity, guarded by a 60-minute `StuckCall` ceiling. Users can toggle keep-awake when permitted by policy.
*   **Per-session retention and `SessionGC` (`ADR-017`, `ADR-034`):** Users pick stale-asleep retention (`7d`, `14d`, `30d`, or `Custom` up to `365d`; no forever) in the session controls drawer. Background `SessionGC` enforces defaults (`30d` stale asleep TTL, `0` max continuous awake, `365d` max retention). Deletion is immediate permanent hard-delete only (no soft-delete or restore; `ended_sessions` historical archive rows remain preserved).
*   **Owner-scoped same-broker migration:** Owners can move a workspace to another healthy worker on the same broker via `POST /api/me/sessions/{id}/migrate` (`mode: "auto"`, 5-minute cooldown, 1 concurrent migration per user, gated by `canMigrate`).
*   **Default quotas and budgets:** Clusters default to `MAX_SESSIONS=1000`, `AWAKE_PER_PERSON=10`, `SESSIONS_PER_PERSON=100`, a $10 soft alert, and `SESSION_BUDGET_USD=0`. Override per group in **Admin -> Groups**.
*   **MicroVM resource sizing:** Standard workers allocate 2 vCPUs, 4 GiB RAM, and a 60 GiB disk. Admins pick `Small` / `Medium` / `Large` / `XL` presets or custom sizing in **Admin -> Kubernetes**.

## Troubleshooting Common Issues

Start diagnosis by running `make status` to inspect pod health across control plane and broker namespaces.

### Cluster Access and Context Errors

Incorrect `kubectl` contexts or missing RBAC bindings block deployment scripts immediately.

| Symptom | Cause | Fix |
|---|---|---|
| `kubectl` times out | Cluster endpoint is unreachable or VPN is disconnected | Verify network access and refresh cluster credentials |
| `403 Forbidden` on apply | Current account lacks namespace or cluster permissions | Grant required RBAC permissions for the `lots-cp` (and observability) namespaces |
| Cluster context not found | `CP_CONTEXT` or `BROKER_CONTEXT` is stale | Update context names in `config.env` or pass CLI overrides |

### Authentication and Sign-In Errors

Caddy and `oauth2-proxy` protect the portal using Google OAuth or any configured HTTPS OIDC issuer (`OIDC_ISSUER_URL`, `ADR-036`) and the `__Host-lots_oauth` cookie.

| Symptom | Cause | Fix |
|---|---|---|
| `Error 400: redirect_uri_mismatch` | OAuth client lacks the portal callback URI | Add `https://<PORTAL_DOMAIN>/oauth2/callback` in Google Cloud Console |
| `403 Forbidden` or `/login?denied=1` after login | Verified Google email or domain is not on the allowlist | Add the email or domain live in **Admin -> Access** |
| `502 Bad Gateway` at login | `oauth2-proxy` or portal pod is not ready | Run `kubectl -n lots-cp get pods` and inspect container logs |
| Google account rejected | Account is outside the configured workspace or test list | Add the email to your Google OAuth consent screen test users |

### Session Launch and Resume Issues

Session startup depends on warm worker slots, cached images, and healthy `broker-gateway` connections.

| Symptom | Cause | Fix |
|---|---|---|
| Portal reports no capacity | All warm worker slots are busy | Increase `WORKER_REPLICAS` in `stack.env` or `config.env` and re-apply |
| Session stuck resuming | Broker node is pulling a missing session image | Run `make install-session-image` to push `session-base:v9` (addons enabled by default; pass `--no-addons` to skip) into CP Zot `golden/*` |
| Slow initial launch | Worker node lacks local image layers or golden snapshot | Run **Pre-warm golden image** in **Admin -> Golden images** first |
| Terminal fails to attach | `broker-gateway` or `atenet-router` is unreachable | Check logs with `kubectl -n lots-broker-gateway logs deploy/broker-gateway` |

### Agent and Model Gateway Errors

Inspect `model-gateway` logs inside namespace `lots-cp` to diagnose upstream AI or catalog errors:

```shell
kubectl -n lots-cp logs deploy/model-gateway -c model-gateway --tail=20
```

| Symptom | Cause | Fix |
|---|---|---|
| `403 egress denied` | Outbound request reached an unauthorized gateway or port | Connect only to ports 80, 8082, 8083, 8084, or 8087 |
| `429 Session budget exceeded` | Session reached its configured dollar cap | Raise the cap in **Admin -> Settings** or **Admin -> Groups** |
| `404 Model not found` | Model is not yet added to the mutable catalog or disabled | Add or enable the model in **Admin -> Model Gateway** |
| `Pi` unavailable in `Subscription` mode | `Pi` requires `Model Garden` (`anthropic`/`vertex`, `gemini`, and `openai` routes) | Switch billing to `Model Garden` on `/new` or in the `Controls` drawer |
| Empty Grafana panels | Collector cannot scrape metrics or wrong dashboard UID | Check `kubectl -n otel-system logs deploy/otel-collector` and `kubectl -n grafana get pods`, then open Grafana UID `lots-platform` |

## Component Recovery and High Availability

Lots separates stateless pods from PostgreSQL 18, SeaweedFS S3, and encrypted credential storage so pods recover cleanly.

*   **Portal restart:** Portal is stateless (`ADR-010`), stores relational state in PostgreSQL 18 (`portal-postgres`), and reconnects browser terminals automatically. Brief restarts leave active SSH sessions open. If `ssh-gateway` loses its revocation stream for `>= 2 minutes`, it fails closed (`revocation_stream_stale`) until Portal recovers.
*   **Model Gateway restart:** Model Gateway runs `2x` stateless `RollingUpdate` replicas with a `PodDisruptionBudget` (`minAvailable: 1`, zero PVCs, `ADR-016`). It hydrates credentials, policy, budgets, sessions, and spend counters from PostgreSQL 18 (`mg_*` tables via `model_gateway_app`) with `LISTEN/NOTIFY` coherence.
*   **`taskd` restart:** `Deployment/taskd` runs HA (`replicas: 2`, `Lease` leader election) and persists `Task`, `Workspace`, `EgressGateway`, and `IngressGateway` resources as `tasks.lots.dev/v1alpha1` CRDs directly in local Kubernetes `etcd` with zero PostgreSQL (`ADR-030`). On pod restart or failover, the standby replica resumes reconciliation immediately from `etcd`. Broker clusters stay strictly ephemeral (`ADR-026`) because Portal keeps durable session metadata in central `portal-postgres` 18 and snapshots in SeaweedFS S3.
*   **Worker node failure:** Suspended sessions stored in SeaweedFS S3 resume on any remaining healthy microVM worker.
