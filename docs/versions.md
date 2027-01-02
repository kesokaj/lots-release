# Platform Stack Versions

Lots locks all core platform binaries and container images in [versions.env](../versions.env). Every Kubernetes cluster (`K3s`, `kubeadm`, or managed Kubernetes) installs identical pinned releases.

Use [scripts/versions.sh](../scripts/versions.sh) and `make versions-verify` to inspect, audit, pin, and validate locked versions.

## Scope and Current Pins

The committed [versions.env](../versions.env) file locks the core infrastructure stack (`VERSIONS_LOCKED_DATE=2027-01-01`).

*   **Locked in `versions.env`:** Kubernetes, Cilium, Cilium CLI, `metrics-server`, Go checksums, Agent Substrate, Kata, and Cloud Hypervisor. It also locks `SESSION_IMAGE_TAG`, SeaweedFS, PostgreSQL, Zot, BuildKit, OTel, LGTM, Caddy, and `oauth2-proxy`.
*   **Built in-repo (`ADR-030`):** Lots's standalone task plane (`apps/taskd` -> `TASKD_IMAGE`) and static runner volume (`tools/lots-runner-volume` -> `LOTS_RUNNER_VOLUME_IMAGE`) are built by `scripts/platform.sh build` (zero upstream AX dependency).
*   **Pinned outside `versions.env`:** Two OSS fast top layers (`Pi` and `fyr` binary) live in `sandboxes/coding-agents/Dockerfile`; proprietary addons (`Chrome`, `Claude Code`, and `Antigravity CLI`) live in `sandboxes/coding-agents/Dockerfile.addons` (`ADR-036`).

<details>
<summary>Current locked versions in versions.env (38 keys, locked 2027-01-01)</summary>

| Key | Pinned Value |
|---|---|
| `VERSIONS_LOCKED_DATE` | `2027-01-01` |
| `KUBERNETES_VERSION` | `v1.37.4` |
| `CILIUM_VERSION` | `v1.20.6` |
| `CILIUM_CLI_VERSION` | `v0.20.3` (`CILIUM_CLI_LINUX_{AMD64,ARM64}_SHA256` pinned) |
| `METRICS_SERVER_VERSION` | `v0.9.2` (`METRICS_SERVER_COMPONENTS_SHA256` pinned for `kubeadm` reference parity) |
| `LOCAL_PATH_PROVISIONER_VERSION` | `v0.0.39` (`LOCAL_PATH_PROVISIONER_IMAGE`, `LOCAL_PATH_HELPER_IMAGE` digest-pinned) |
| `GO_VERSION` | `1.27.5` (`GO_LINUX_AMD64_SHA256` checked against `sandboxes/coding-agents/Dockerfile`; `GO_LINUX_ARM64_SHA256` pinned for schema parity) |
| `SUBSTRATE_VERSION` | `v1.1.0` (`SUBSTRATE_COMMIT` pinned and verified in `apps/lots-agent/Dockerfile`; `ATEWORKER_MICROVM_IMAGE` digest-pinned) |
| `SESSION_IMAGE_TAG` | `v10` (immutable sequential OCI image tag matching `^v[1-9][0-9]*$` for CP Zot `golden/session-base:vN` and legacy `session:vN`, `ADR-023`, `ADR-036`, `ADR-039`; not a Git tag) |
| `KATA_VERSION` | `4.4.0` (`KATA_LINUX_{AMD64,ARM64}_SHA256` + `KATA_SUBSTRATE_LINUX_{AMD64,ARM64}_SHA256` pinned) |
| `CLOUD_HYPERVISOR_VERSION` | `v53.1` (`CLOUD_HYPERVISOR_LINUX_AMD64_SHA256`, `CLOUD_HYPERVISOR_LINUX_ARM64_SHA256` pinned) |
| `SEAWEEDFS_IMAGE` | `docker.io/chrislusf/seaweedfs:4.60` (digest-pinned) |
| `POSTGRES_IMAGE` | `docker.io/library/postgres:18` (`18.7`, digest-pinned; moving major tag preserves `18.8+` patch checks) |
| `POSTGRES_ALPINE_IMAGE` | `docker.io/library/postgres:18-alpine` (`18.7-alpine`, digest-pinned; used by `make test-pg` and `make test-chokepoint`) |
| `ZOT_IMAGE` | `ghcr.io/project-zot/zot:v2.1.24` (digest-pinned) |
| `BUILDKIT_IMAGE` | `docker.io/moby/buildkit:v0.35.2-rootless` (digest-pinned) |
| `OTEL_COLLECTOR_IMAGE` | `opentelemetry-collector-contrib:0.167.0` (digest-pinned) |
| `GRAFANA_IMAGE` | `docker.io/grafana/grafana:13.4.1` (digest-pinned) |
| `LOKI_IMAGE` | `docker.io/grafana/loki:3.7.11` (digest-pinned) |
| `MIMIR_IMAGE` | `docker.io/grafana/mimir:3.2.8` (digest-pinned) |
| `TEMPO_IMAGE` | `docker.io/grafana/tempo:3.1.2` (digest-pinned, monolithic `target: all`, `vParquet5`) |
| `CADDY_IMAGE` | `docker.io/library/caddy:2.11.9-alpine` (digest-pinned) |
| `OAUTH2_PROXY_IMAGE` | `quay.io/oauth2-proxy/oauth2-proxy:v7.15.6` (digest-pinned) |

</details>

Run `scripts/versions.sh show` to display every key and full SHA-256 digest from `versions.env`. The 14 platform images in `IMAGE_REGISTRY` (default public `ghcr.io/kesokaj/lots-release`, including `lots-updater`, `taskd`, and `lots-runner-volume`) use `:<shortsha>` (12-char Git SHA). The `session-base` image (and optional `session-addons-{chrome,agents}` volumes) in CP Zot `golden/*` (`SESSION_IMAGE_REGISTRY`, default `zot.lots-cp.svc.cluster.local:5000/golden`) uses `SESSION_IMAGE_TAG` (`session-base:vN`). All platform and golden images deploy pinned with `@sha256:<64hex>`, with zero `vX.Y.Z` Git tags and no `/fyr-release` (`ADR-022`, `ADR-023`, `ADR-025`, `ADR-030`, `ADR-032`, `ADR-036`, `ADR-039`, `ADR-042`). Signed release bundles live at `<IMAGE_REGISTRY>/bundle:<channel>` (`stable` or `canary`, `lots.release.v1` ES256 JWS) and pin all 14 platform digests plus an optional `recommendedSessionImage`.

## Precedence and Quick Overrides

Lots resolves environment settings across four ordered layers while keeping secrets isolated from committed files.

```text
CLI environment variables  >  config.env (gitignored)  >  stack.env (committed)  >  versions.env (committed)
```

`scripts/lib.sh` refuses to load `versions.env` or `stack.env` if either file declares a secret key. Blocked keys are `COOKIE_SECRET`, `OAUTH_CLIENT_SECRET`, `IMAGE_PULL_PASSWORD`, `CLOUDFLARE_API_TOKEN`, `KUBE_GATEWAY_TOKEN`, `LOTS_UPDATER_TOKEN`, `UPDATE_BUNDLE_SIGNING_KEY_FILE`, and `GHCR_TOKEN`.

Override a single image on the command line for one-off testing:

```shell
CADDY_IMAGE=docker.io/library/caddy:2.11.9-alpine make k8s-install-cp
```

## Upgrade Procedure

Follow this five-step workflow to upgrade any pinned platform component safely.

### 1. Audit Upstream Releases

Run the read-only version audit to inspect available upstream releases without modifying `versions.env`:

```shell
scripts/versions.sh check
```

### 2. Review Compatibility Constraints

Check component coupling rules before changing any tag or commit hash.

| Component | Compatibility Constraint | Required Verification |
|---|---|---|
| Kubernetes | Lots and Agent Substrate require Kubernetes `1.37+` (`certificates.k8s.io/v1` GA `PodCertificateRequest` and `ClusterTrustBundle`, zero `v1beta1` fallback; `ADR-026`) | Confirm `lots-agent` probe `7/7` PASS and `ate-setup` succeeds on target cluster |
| Standalone `apps/taskd` (`TASKD_IMAGE`, `LOTS_RUNNER_VOLUME_IMAGE`) | Built in-repo from `apps/taskd` and `tools/lots-runner-volume` (`ADR-030`, zero upstream AX dependency); persists `tasks.lots.dev/v1alpha1` CRDs in local `etcd` on Vanilla Agent Substrate `v1.1.0` | Run `make test-go` (`apps/taskd` + `tests`) and verify `kubectl get tasks,workspaces,egressgateways,ingressgateways -A` |
| Tempo (`TEMPO_IMAGE`) | Tempo `3.x` monolithic (`target: all`, `vParquet5`, zero Kafka). Rolling back to `2.x` requires deleting `pvc/data-tempo-0` and wiping disposable `obs-tempo` S3 objects | Run `-config.verify=true`, `--read-only` `/ready`, and trace search in Grafana (`lots-platform`) |
| PostgreSQL (`POSTGRES_IMAGE`, `POSTGRES_ALPINE_IMAGE`) | Patch bumps inside `18` (`18.7+`) are safe. Major bumps use `PGDATA=/var/lib/postgresql/<major>/docker`, fail-closed `pg-version-guard` and `pgwal` `PG_VERSION` guards, and dual quiescent dumps without `--no-owner --no-acl` (see `docs/deploy.md`) | Run `make test-pg`, `make test-chokepoint`, local major dump/restore drill, and `scripts/backup-drill.sh pg-restore-drill` |
| Kata and Cloud Hypervisor | MicroVM assets couple tightly to `SUBSTRATE_VERSION` | Verify a microVM session on a KVM host |
| OTel Collector | Upstream releases can deprecate processor or exporter fields | Validate rendered collector YAML before cluster rollout |
| Session golden image (`SESSION_IMAGE_TAG`) | Must match `^v[1-9][0-9]*$` (`ADR-023`, `ADR-036`, `ADR-039`). Never overwrite a published digest in place; bump to `vN+1` on every changed rebuild (OCI image tag only, never a Git tag) | Run `make versions-verify`, then `make install-session-image` to push `golden/session-base:vN@sha256:<64hex>` into CP Zot, warm, and promote |

### 3. Update versions.env and Pin Digests

Resolve multi-arch `@sha256:` digests automatically with `scripts/versions.sh pin`.

1. Edit `versions.env` with the new component tag or commit hash.
2. Remove the old `@sha256:` suffix from the edited image line.
3. Run the pin command to resolve and write immutable multi-arch digests:

```shell
scripts/versions.sh pin
```

4. Pin specific images directly when needed:

```shell
scripts/versions.sh pin CADDY_IMAGE OAUTH2_PROXY_IMAGE
```

### 4. Validate Offline

Run the version schema validator and Go tests before recreating clusters:

```shell
make versions-verify
```

```shell
make test-go
```

### 5. Test Live on a Cluster Before Committing

Re-apply the stack on a test Kubernetes cluster (`K3s` or `kubeadm`) to verify all pods boot cleanly with the new versions.

> [!CAUTION]
> This command removes all Lots control plane and broker workloads from the active Kubernetes cluster.

```shell
make stack-uninstall
```

Deploy the updated stack:

```shell
make stack-install
```

Confirm all pods reach `Running` status with `make status`, then commit `versions.env`.

## Updating Sandbox Agent and fyr Pins

The redistributable base image pins `pi` and the `/usr/local/bin/fyr` binary in two independent OSS top layers inside `sandboxes/coding-agents/Dockerfile`, while proprietary `claude` and `agy` live in `sandboxes/coding-agents/Dockerfile.addons` (`ADR-036`). Updating a top layer leaves base layers cached.

Use `scripts/golden-image.sh bump-agents` or `make golden-bump-agents` to refresh versions, SHA-256/SHA-512 checksums, and Pi lockfiles.

1. Preview resolved upstream versions without modifying tracked files:

```shell
scripts/golden-image.sh bump-agents --dry-run
scripts/golden-image.sh bump-agents --dockerfile sandboxes/coding-agents/Dockerfile.addons --dry-run
```

2. Bump OSS layers in `Dockerfile` or proprietary layers in `Dockerfile.addons`:

```shell
make golden-bump-agents
```

```shell
scripts/golden-image.sh bump-agents --dockerfile sandboxes/coding-agents/Dockerfile.addons claude agy
```

3. Bump `SESSION_IMAGE_TAG` to `vN+1` in `versions.env` (for example `v11`) so published digests stay immutable. Run `make versions-verify` and `make test-go`, then follow the [Golden Image Guide](GUIDE-golden-images.md) to run `make install-session-image` (adding `--with-addons` when `Dockerfile.addons` changed), warm, and promote the new digest.

## Rollback Procedure

Recover from a failed component upgrade using a CLI override or a `git revert`.

> [!WARNING]
> Rolling back stateful services across major versions can fail if schemas changed. Restore persistent volume backups before downgrading PostgreSQL or Tempo.

1. Apply an immediate one-off override to restore the previous digest:

```shell
CADDY_IMAGE=docker.io/library/caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0 make stack-install
```

> [!CAUTION]
> Reverting commits rewrites working tree files to the previous revision. Ensure local changes are saved first.

2. Revert the version commit permanently and validate `versions.env`:

```shell
git revert <commit-sha>
make versions-verify
```
