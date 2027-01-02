# Golden Image Procedure

Build, verify, seed, push, import, auto-warm, and promote microVM sandbox images in Lots. Under `ADR-039` and `ADR-040`, public GHCR (`ghcr.io/kesokaj/lots-release`) hosts the 14 platform images, redistributable OSS `session-base:v10`, and signed `bundle:stable` artifacts. Your Control Plane's SeaweedFS-backed HTTPS Zot registry (`zot.lots-cp.svc.cluster.local:5000/golden/*`) stays the primary runtime registry for `golden/session-base:v10`, locally built proprietary `golden/session-addons-{chrome,agents}:v10`, and custom golden images (or an optional external OCI v2 `SESSION_IMAGE_REGISTRY`).

## Automatic First-Install Seeding and Local Addons (`ADR-040`)

`make k8s-install-cp` automatically seeds CP Zot after `zot` and `portal` become ready, with zero Docker required for `session-base:v10` and local proprietary addons enabled by default.

```shell
# First install: mirrors session-base:v10 from public GHCR (zero Docker) + builds/pushes local addons
make k8s-install-cp

# Opt out of local proprietary addons (base OSS session-base:v10 only)
make k8s-install-cp PLATFORM_FLAGS="--no-addons"

# Build and push Chrome + claude/agy addons later from a workstation with Docker (native amd64, zero QEMU)
make install-session-addons
```

How automatic first-install seeding works:
1. Mirrors `SESSION_BASE_UPSTREAM_IMAGE` (from `config.env`, `$LOTS_STATE_DIR/images.env`, or public `images.env`) straight into CP Zot `golden/session-base:v10` via pure-Python stdlib `scripts/lib/oci_push.py --from-registry --skip-if-exists` over an isolated `127.0.0.1` `kubectl port-forward` with verified TLS SNI (`zot.lots-cp.svc.cluster.local`).
2. Builds and pushes `golden/session-addons-chrome:v10` and `golden/session-addons-agents:v10` from `docker/Dockerfile.addons` (in public `kesokaj/lots-release`) or `sandboxes/coding-agents/Dockerfile.addons` (in private `kesokaj/lots`) unless `--no-addons`, `INSTALL_SESSION_ADDONS=0`, or `--skip-session-seed` is set.
3. On a headless baremetal control-plane VM without local `docker`, `session-base:v10` still seeds cleanly via pure Python, and addon installation logs a warning printing `make install-session-addons` instead of failing control-plane setup.
4. Re-running `make k8s-install-cp` checks Zot via `--skip-if-exists`, skipping redundant GHCR re-mirrors, addon rebuilds, and Portal restarts when `portal-settings` already matches.

## Populate or Refresh CP Zot Manually (`make install-session-image`)

Run `make install-session-image` to re-seed `session-base:v10` from GHCR, build/push addons, push a pre-built tarball, or rebuild from private source.

```shell
# Seed session-base:v10 from GHCR (zero Docker) + build/push local Chrome and claude/agy addons
make install-session-image

# Seed base OSS session-base:v10 only (zero Docker, skips proprietary addons)
make install-session-image SESSION_IMAGE_FLAGS="--no-addons"

# Build and push only the two proprietary addon layers (shortcut: make install-session-addons)
make install-session-addons

# Push a pre-built local/remote OCI image or tar archive into golden/<name>:<tag>
make install-session-image SESSION_IMAGE_FLAGS="--image ghcr.io/org/custom-session:v1 --repo golden/custom-session --tag v1"

# Private kesokaj/lots only: build session-base:v10 locally from sandboxes/coding-agents/Dockerfile
make install-session-image SESSION_IMAGE_FLAGS="--build-base"
```

What `scripts/platform.sh install-session-image` does automatically:
1. Opens an isolated `127.0.0.1` `kubectl port-forward` to `svc/zot:5000` in namespace `lots-cp`.
2. Fetches the CP trust bundle (`ClusterTrustBundle/cp.podcert.lots.dev:identity:live`) and live Zot `portal` push credentials from `Secret/zot-portal-auth` in `--context` (falling back to local state only if absent).
3. Streams `SESSION_BASE_UPSTREAM_IMAGE` via `scripts/lib/oci_push.py --from-registry` (or pushes an OCI/docker-save tarball via `--tar`) with verified TLS SNI (`zot.lots-cp.svc.cluster.local`) and captures the immutable `@sha256:` digest.
4. Updates `$LOTS_STATE_DIR/images.env`, patches `ConfigMap/portal-settings` (`SESSION_IMAGE`, `SESSION_ADDON_CHROME_IMAGE`, `SESSION_ADDON_AGENTS_IMAGE`), restarts `Deployment/portal` only when refs changed, and refreshes `DaemonSet/session-image-prepull`.

<details>
<summary>All install-session-image flags (13 flags)</summary>

| Flag (`SESSION_IMAGE_FLAGS`) | Default | Purpose |
|---|---|---|
| `--tag vN` | `SESSION_IMAGE_TAG` (`v9`) | Sequential immutable OCI tag (`^v[1-9][0-9]*$`) |
| `--repo <path>` | `golden/session-base` | Target Zot repository (`golden/*` prefix is enforced by `install-session-image`) |
| `--image <REF_OR_TAR>` | Unset (mirrors `SESSION_BASE_UPSTREAM_IMAGE`) | Existing container image reference or local OCI/`docker save` tar path to push as base |
| `--build-base` | Off | Build `session-base` locally from `sandboxes/coding-agents/Dockerfile` (private `kesokaj/lots` only) instead of mirroring upstream GHCR |
| `--with-addons` | On (for `golden/session-base`) | Build and push `golden/session-addons-chrome:vN` and `golden/session-addons-agents:vN` from `Dockerfile.addons` |
| `--no-addons` | Off (set `INSTALL_SESSION_ADDONS=0` to disable by default) | Skip building and pushing proprietary addon layers |
| `--addons-only` | Off | Build and push only the two addon layers (shortcut: `make install-session-addons`; cannot combine with `--with-addons`, `--no-addons`, `--no-build`, `--image`, or `--build-base`) |
| `--force-session-tag` | Off | Intentionally overwrite an existing `vN` tag digest in CP Zot (blocked fail-closed by default) |
| `--skip-if-exists` | Off | Skip targets already present in CP Zot (used by `make k8s-install-cp` for idempotent re-runs) |
| `--best-effort-addons` | Off | Warn with `make install-session-addons` hint instead of failing when local `docker` is missing |
| `--no-build` | Off | Push an already-built local Docker image via `docker save` without rebuilding |
| `--context <ctx>` | `CP_CONTEXT` | Target Control Plane `kubectl` context |
| `--dry-run` | Off | Print planned mirror, build, port-forward, push, and patch steps without mutating the cluster |

</details>

## Registry Layout and Broker Pull Path (`ADR-036`, `ADR-039`, `ADR-040`)

Platform binaries, redistributable base layers, and cluster-local runtime images stay separated across two registries with zero GAR secrets.

| Registry | Variable and Default | Contents | Why |
|---|---|---|---|
| Public GHCR | `IMAGE_REGISTRY` (`ghcr.io/kesokaj/lots-release`) | 14 platform images (`:<shortsha>@sha256:`), redistributable OSS `session-base:v10@sha256:...` (`SESSION_BASE_UPSTREAM_IMAGE`), and signed `bundle:stable` | Zero-secret anonymous public pull for Control Plane, brokers, and custom golden `FROM` bases; override for private mirrors |
| In-cluster HTTPS Zot | `SESSION_IMAGE_REGISTRY` (`zot.lots-cp.svc.cluster.local:5000/golden`) | Primary runtime registry: `golden/session-base:vN`, locally built `golden/session-addons-{chrome,agents}:vN`, custom golden images, plus user/task builds | Keeps proprietary addons and custom org images inside CP SeaweedFS (`lots-images`) with zero external private registry |

*   **Zero-secret broker pulls:** Colocated CP+Broker clusters pull `zot.lots-cp.svc.cluster.local:5000/golden/*` directly using `atelet-combined-ca`. Remote adopted brokers pull via `https://<PORTAL_DOMAIN>/v2/zot/golden/*` with short-lived `broker` pull tokens (`ADR-025`, `ADR-028`, `ADR-039`, `ADR-042`).
*   **External-org isolation (`ADR-036`):** Brokers marked `owner="external"` can pull `session-base` only; Portal denies proprietary `session-addons-*` on `/v2/zot/golden/*` so external orgs mount their own addon images via broker-local `Secret/lots-broker-addon-registry-auth`.
*   **Manifest format:** Prefer `--provenance=false` on session builds so Zot (or an external OCI v2 registry) stores one tagged manifest with accurate `sizeBytes` instead of an attestation index.
*   **Tag discipline:** `SESSION_IMAGE_TAG` (`v9` in `versions.env`) is an immutable sequential OCI tag only (`^v[1-9][0-9]*$`), never a Git tag. Bump to `vN+1` on every changed rebuild; never overwrite a digest in place.

## Build and Push Custom Golden Images (`make build-golden-image` or Admin UI)

Admins can extend public `ghcr.io/kesokaj/lots-release/session-base:v10` with team packages and push directly into CP Zot via `make build-golden-image`, or mirror any external OCI image from **Admin -> Golden images**.

### Option A: Build a Custom Dockerfile and Push to CP Zot (`make build-golden-image`)

Write a small `Dockerfile` starting from `ghcr.io/kesokaj/lots-release/session-base:v10` so your image inherits `lots-runner`, `lots-docker`, Wayland `labwc` + Selkies, `code-server`, and all sandbox contract checks automatically:

```dockerfile
FROM ghcr.io/kesokaj/lots-release/session-base:v10

RUN apt-get update && apt-get install -y --no-install-recommends \
      postgresql-client redis-tools \
    && rm -rf /var/lib/apt/lists/*
```

Build and push the custom image into CP Zot `golden/<name>:<tag>` (tags default to `v1`, platform defaults to `linux/amd64`, `--provenance=false` enforced automatically):

```shell
# Build ./Dockerfile and push to CP Zot golden/team-dev:v1
make build-golden-image GOLDEN_IMAGE_FLAGS="--dockerfile ./Dockerfile --repo golden/team-dev --tag v1"

# Dry-run or build locally without pushing
make build-golden-image GOLDEN_IMAGE_FLAGS="--dockerfile ./Dockerfile --repo golden/team-dev --tag v1 --dry-run"
make build-golden-image GOLDEN_IMAGE_FLAGS="--dockerfile ./Dockerfile --repo golden/team-dev --tag v1 --no-push"
```

After `make build-golden-image` prints the immutable Zot `@sha256:` digest, open **Admin -> Golden images -> Runtime Registry**, click **Refresh**, click **Import & warm** on `golden/team-dev:v1`, and click **Promote** once warmed.

| Flag (`GOLDEN_IMAGE_FLAGS`) | Default | Purpose |
|---|---|---|
| `--repo <golden/name>` | Required | Target CP Zot repository path (must start with `golden/`) |
| `--dockerfile <path>` | `./Dockerfile` | Path to your custom Dockerfile |
| `--context <dir>` | Directory of `--dockerfile` | Docker build context directory |
| `--tag vN` | `v1` | Sequential immutable golden tag (`^v[1-9][0-9]*$`) |
| `--platform <plat>` | `linux/amd64` | Target container platform (`linux/amd64` or `linux/arm64`) |
| `--kube-context <ctx>` | `CP_CONTEXT` | Control Plane `kubectl` context |
| `--no-push` | Off | Build locally without pushing to CP Zot |
| `--force-session-tag` | Off | Overwrite an existing Zot `<repo>:<tag>` digest |
| `--dry-run` | Off | Print planned build and push steps without mutating Zot |

### Option B: Import into Zot from Admin UI (`POST /api/admin/golden/zot-import`)

Use the Portal UI to mirror any public or token-authenticated external OCI `linux/amd64` image into CP Zot `golden/<name>:<tag>` without workstation Docker access.

1. Open **Admin -> Golden images** and click **Import image**.
2. Select **Import into Zot** mode.
3. Enter **External OCI image reference** (for example `ghcr.io/org/custom-session:v1`), optional **Zot repository name** (stored as `golden/<name>`), optional **Zot tag**, and **Registry authentication** (`Public registry` or `Username and token`).
4. Keep **Pre-warm microVM golden snapshot after import** enabled (default `true`) and click **Import into Zot**.
5. Portal calls admin-only `POST /api/admin/golden/zot-import`, mirrors the image into Zot pinned by `@sha256:` digest, upserts the `ImageProfile`, invalidates the Runtime Registry cache, records a structured `slog` audit entry, and queues snapshot pre-warming.

> [!NOTE]
> `POST /api/admin/golden/zot-import` rejects `profileId: "default"` and validates `golden/<name>` repository and tag syntax fail-closed. `Upload tarball` (`GoldenUploadModal.tsx`) remains permanently removed (`ADR-024`).

### Option C: Offline Verify or External OCI Registry Pipeline (`scripts/golden-image.sh`, private repo only)

In private `kesokaj/lots`, run `scripts/golden-image.sh verify` to test all six sandbox contracts offline before pushing, or use the 5-stage pipeline when targeting an external OCI v2 `SESSION_IMAGE_REGISTRY`:

```shell
# Offline-verify a custom local image before pushing
scripts/golden-image.sh verify --image team-dev:v1
make install-session-image SESSION_IMAGE_FLAGS="--image team-dev:v1 --repo golden/team-dev --tag v1"
```

When using an external OCI v2 registry override (`SESSION_IMAGE_REGISTRY=registry.example.com/runtimes`), run the full CLI pipeline:

```shell
scripts/golden-image.sh build --image "${SESSION_IMAGE_REGISTRY}/session-base:v10"
scripts/golden-image.sh verify --image "${SESSION_IMAGE_REGISTRY}/session-base:v10"
DIGEST_REF="$(scripts/golden-image.sh push --image "${SESSION_IMAGE_REGISTRY}/session-base:v10")"
scripts/golden-image.sh warm --portal-url https://lots.example.com --profile linux-devex --image "${DIGEST_REF}" --bearer-file ~/.lots/admin-bearer.token
scripts/golden-image.sh promote --portal-url https://lots.example.com --profile linux-devex --image "${DIGEST_REF}" --bearer-file ~/.lots/admin-bearer.token
```

## Browse Runtime Registry, Update Default, and Promote

Operators browse CP Zot `golden/*` (or an external OCI v2 `SESSION_IMAGE_REGISTRY`) in **Admin -> Golden images -> Runtime Registry** (`GET /api/admin/golden/registry`, 15s cache with `singleflight`, `?fresh=1` on **Refresh**, zero GAR keys).

```mermaid
flowchart LR
    P["Push to Zot golden/*"] --> B["Browse Runtime Registry"]
    B --> W["Import & warm (@sha256)"]
    W --> R["Promote active default"]
```

1. Open **Admin -> Golden images -> Runtime Registry**. Images sort newest-first with `@sha256:` pinned refs and status badges (`Active`, `Warmed`, `Imported`, `New`). Configured addon layers (`session-addons-chrome`, `session-addons-agents`, `SESSION_ADDON_IMAGE_VOLUMES`) display as **Active layer** / **Auto-warmed** (`layerRole: "addon"`) rather than `New` or `Import & warm`.
2. On a `New` or `Imported` session image row, click **Import & warm** to register its exact `@sha256:` digest profile and build its Substrate golden snapshot.
3. Once the row reaches `Warmed`, click **Promote** and confirm the dialog to make it the active default for new workspaces.

> [!WARNING]
> Promotion updates the default golden image for **new workspaces only**. Existing workspaces stay pinned to their starting image across suspend, resume, migrate, and fork (`ADR-023`, `BUG-026`). Forks inherit the source image or fail closed.

## Role Boundaries and Delete Protection (`ADR-024`, `D12`)

Only administrators can mutate golden images, and both the **active** and **default/main** images are strictly delete-protected.

*   **Admin-only golden mutations:** Regular users cannot import, warm, edit, promote, or delete golden profiles (`403`). Regular `Admin` accounts can browse **Runtime Registry**, run **Import into Zot** (`POST /api/admin/golden/zot-import`), and import, warm, rebuild, or promote images inside `SESSION_IMAGE_REGISTRY` (`config.IsInSessionImageRegistry`).
*   **`Super Admin` exclusives:** External-host golden profiles outside `SESSION_IMAGE_REGISTRY`, legacy uploaded profiles (read-only for regular `Admin`), and `DELETE /api/admin/golden/template` require `Super Admin`.
*   **Active and default/main delete protection (`409 profile-protected`):** Portal refuses to delete or retarget either the currently **active** profile or the **default/main** profile (`id == "default"` or any profile matching `SESSION_IMAGE`). `DELETE /api/admin/golden/template` also protects ready active and default microVM templates (`409 Conflict`). In **Image Profiles**, the UI marks protected profiles with a **Protected** badge and disables the Delete control.

## Auto-Warm All Layers and Node Pre-Pull (`D12`)

Lots keeps both the base session image and all configured addon layers pre-pulled and auto-warmed by default so launches stay sub-second on new worker nodes.

*   **Runtime Registry checkbox (`Auto-warm on nodes`):** **Admin -> Golden images -> Runtime Registry** exposes an **Auto-warm on nodes** checkbox in the toolbar bound to `autoWarmOnNewWorker` (default checked `true`). When enabled, Portal's `AutoWarmWatcher` checks ready worker pods every 30 seconds and warms golden `ActorTemplate` snapshots across online adopted brokers.
*   **Node CRI pre-pull for base and addon layers (`DaemonSet/session-image-prepull`):** `scripts/platform.sh` (`deploy_session_image_prepull`, run by `install-substrate` and `install-session-image`) renders `k8s/broker/sessions/prepull/image-prepull-daemonset.yaml`. It runs only when namespace `lots-sessions` exists, so CP-only clusters skip it until a broker installs. Because `Dockerfile.addons` builds `FROM scratch` layers without `/bin/true`, it mounts configured addons as read-only Kubernetes `ImageVolume`s alongside `SESSION_IMAGE`. Those addons come from `SESSION_ADDON_CHROME_IMAGE`, `SESSION_ADDON_AGENTS_IMAGE`, and `SESSION_ADDON_IMAGE_VOLUMES`. On remote adopted brokers, `lots-agent`'s DaemonSet prepulls `SESSION_IMAGE`, while broker `install-substrate` and `atelet` attach configured addon `ImageVolume`s via `SESSION_ADDON_IMAGE_VOLUMES`.

## Lots Sandbox Contract

Every custom or golden sandbox image must satisfy these runtime, security, and snapshot contracts enforced by Agent Substrate and `taskd`. Run `scripts/golden-image.sh verify --image <ref>` to test all six offline checks before pushing.

| Surface | Contract | Why |
|---|---|---|
| Entrypoint | Executable `lots-runner` listening on `:80` | Substrate routes `/readyz`, `/lots/init`, and `/lots/*` lifecycle calls to port 80 |
| Sandbox image label | Set `LABEL dev.lots.sandbox="true"` on custom user images | Required by Portal before launching interactive sessions from `/images` |
| Container builds | Install `cmd/lots-docker` (`/usr/local/bin/docker`, `/usr/local/bin/lots`); forbid `dockerd` | Auto-tags `docker build` outputs into Zot over `/run/lots/buildkit.sock` |
| Remote desktop | Forbid VNC (`Xvnc`, `vncserver`, `tigervnc`, `novnc`, `kasmvnc`) | Mode 2 uses Selkies v2.3.0 Native Wayland + nested `labwc`, not VNC or Xvfb |
| Shared memory | Fit within `--shm-size=64m` | Agent Substrate caps guest `/dev/shm` at 64 MiB per microVM |
| Linux capabilities | Drop all capabilities except 6 allowed caps (`NET_BIND_SERVICE`, `CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `SETGID`, `SETUID`) | Enables UID 0 `apt-get`/`dpkg` under `--cap-drop=ALL` without privilege escalation |
| Shell and `sudo` | Install `sudo` with `0440` `/etc/sudoers.d/lots` (`Defaults:root !env_reset, !secure_path`) and `/usr/local/lib/lots/prompt.bash` | Preserves proxy, Go, Docker, and vault env vars under `sudo` (opt out: `LOTS_PROMPT_DISABLE=1`) |
| Home directory | Symlink `/home/ubuntu` to `/workspace/.home` when present | Preserves dotfiles and agent state across workspace mounts |
| Outbound auth | Zero static credentials; zero baked `GOOGLE_CLOUD_PROJECT` | `atenet-egress` injects `ActorJwtSource`; Portal injects `GOOGLE_CLOUD_PROJECT` at runtime only when configured |
| Snapshot mode | Compatible with `SNAPSHOT_FIDELITY_ROOTFS` and `MEMORY` | Guarantees clean, repeatable golden snapshot capture and fast restores |

> [!IMPORTANT]
> Never bake cloud credentials, API keys, `GOOGLE_CLOUD_PROJECT`, or a local Docker daemon into any golden image.

## Redistributable Base and Addon `ImageVolume` Layering (`ADR-036`)

Place slow-changing base packages at the bottom of `Dockerfile` and fast-changing agent binaries at the top. `ADR-036` separates redistributable `session-base:v10` from proprietary Chrome, `claude`, and `agy` via Substrate GA read-only `ImageVolumeSource` (`virtiofs`) overlays.

| Artifact | Dockerfile | Contents | Runtime Mountpoint |
|---|---|---|---|
| `session-base:v10` | `sandboxes/coding-agents/Dockerfile` | Ubuntu 24.04 DevEx CLIs, `code-server`, Selkies Wayland + `labwc`, 22 OSS Chrome shared libraries, static `google-chrome.desktop`, OSS `pi`, `fyr`, `lots-runner`; optional `INSTALL_GCLOUD=0` | Rootfs (empty `0755` `/opt/google/chrome` and `/opt/lots-addons/agents`) |
| `session-addons-chrome:v10` | `docker/Dockerfile.addons` (`sandboxes/coding-agents/Dockerfile.addons` in private repo; `FROM scratch`, `amd64`) | GPG-key SHA-256 verified Chrome binary (or `--mirror-url` / `CHROME_DEB_URL` + `CHROME_DEB_SHA256`) | Read-only `/opt/google/chrome` |
| `session-addons-agents:v10` | `docker/Dockerfile.addons` (`sandboxes/coding-agents/Dockerfile.addons` in private repo; `FROM scratch`) | `claude` (SHA-256 verified) and `agy` (SHA-512 verified) | Read-only `/opt/lots-addons/agents` (disjoint from OSS `/opt/agents/pi`) |

### Enable Digest-Pinned Addon Volumes

Pin every addon volume reference with an immutable `@sha256:` digest before attaching it.

*   **CP Zot addons (default on):** `make k8s-install-cp` and `make install-session-image` build and push both addons automatically when local `docker` is available. Run `make install-session-addons` from a workstation with `docker` to install or refresh addons on a headless control plane.
*   **External or air-gapped registry:** Run `scripts/golden-image.sh build-addons --component all --registry <reg> --tag v9 [--mirror-url https://mirror.example.com] --push`.
*   **Control Plane config:** Set `SESSION_ADDON_CHROME_IMAGE`, `SESSION_ADDON_AGENTS_IMAGE`, or `SESSION_ADDON_IMAGE_VOLUMES` in `config.env` / `portal-settings` (or `ConfigMap/taskd-addons` on external brokers).
*   **JSON schema (`SESSION_ADDON_IMAGE_VOLUMES`):** Accepts up to 8 total `@sha256:` entries (`name`, `mountPath`, `reference`; unknown fields rejected). Reserved names (`workspace`, `egress-trust-bundle`, `lots-runner`) and 17 system prefixes (`/bin`, `/boot`, `/dev`, `/etc`, `/lib`, `/lib64`, `/opt/agents`, `/opt/lots`, `/proc`, `/root`, `/run`, `/sbin`, `/sys`, `/usr`, `/var/lock`, `/var/run`, `/workspace`) are blocked.

> [!NOTE]
> Read-only `ImageVolume`s mount via `virtiofs` strictly outside `rootfs-upper`. Agent Substrate never uploads proprietary addon binaries to Control Plane SeaweedFS S3 snapshots.

## Bumping Pinned Agents and `fyr`

Use `scripts/golden-image.sh bump-agents` to refresh pinned OSS layers (`pi` and `fyr` in `Dockerfile`) or proprietary addon layers (`claude` and `agy` in `Dockerfile.addons`).

```shell
# Preview updates without editing files
scripts/golden-image.sh bump-agents --dry-run

# Update OSS pi and fyr in sandboxes/coding-agents/Dockerfile
make golden-bump-agents

# Update proprietary claude and agy in sandboxes/coding-agents/Dockerfile.addons
scripts/golden-image.sh bump-agents --dockerfile sandboxes/coding-agents/Dockerfile.addons
```

After changing `Dockerfile`, bump `SESSION_IMAGE_TAG` to `vN+1` in `versions.env` and run `make install-session-image` (addons are included by default; pass `--no-addons` to skip them).

## Troubleshooting

Expand the sections below to diagnose common build, push, runtime limit, and warmup failures.

<details>
<summary>make install-session-image fails to reach CP Zot</summary>

Confirm `CP_CONTEXT` points to the Control Plane cluster and `deploy/zot` plus `ClusterTrustBundle/cp.podcert.lots.dev:identity:live` are ready (`kubectl -n lots-cp get pods -l app=zot`). Pass `SESSION_IMAGE_FLAGS="--dry-run"` to inspect the exact port-forward and target repository before retrying.

</details>

<details>
<summary>Build fails with architecture mismatch or slow QEMU emulation on arm64</summary>

Lots coding agent binaries target `linux/amd64`. Build on an `x86_64` Linux host or enable QEMU `amd64` emulation in `docker buildx`, and verify `--platform linux/amd64`.

</details>

<details>
<summary>Browser, Selkies, or test runner crashes with bus error inside 64 MiB /dev/shm</summary>

Agent Substrate caps `/dev/shm` at `--shm-size=64m`. Pass `--disable-dev-shm-usage` to Chromium or Electron tools, and store large temporary files under `/tmp` or `/workspace`.

</details>

<details>
<summary>Process fails with Operation not permitted under --cap-drop=ALL</summary>

Substrate drops every Linux capability except `NET_BIND_SERVICE`, `SETUID`, `SETGID`, `CHOWN`, `DAC_OVERRIDE`, and `FOWNER`. Remove dependencies on `SYS_ADMIN`, `NET_ADMIN`, FUSE, or `dockerd`. Route container builds through `docker-cli` and `buildx` over `/run/lots/buildkit.sock`.

</details>

<details>
<summary>Golden warmup times out or stays pending in Admin -> Golden images</summary>

1. Confirm the exact `@sha256:` digest exists in CP Zot (`golden/*`) or your external `SESSION_IMAGE_REGISTRY`, and that remote brokers are `online` with healthy `/v2/zot/golden/*` pull-through.
2. Verify `lots-runner` listens on port `:80` and answers `GET /readyz` with HTTP 200 within 30 seconds.
3. Inspect broker logs and SeaweedFS S3 health in **Admin -> Kubernetes** and **Admin -> Storage**.

</details>
