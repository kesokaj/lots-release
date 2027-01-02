# Standalone Lots taskd (`k8s/standalone/taskd`)

Install `taskd` directly on any Kubernetes `v1.37+` cluster running unmodified Agent Substrate `v1.1.0`. No Portal and no PostgreSQL database are required.

## Prerequisites

- Kubernetes `v1.37+` with `certificates.k8s.io/v1` `PodCertificateRequest` and `ClusterTrustBundle` enabled.
- Unmodified Agent Substrate `v1.1.0` installed in `ate-system`.
- Digest-pinned `TASKD_IMAGE` and `LOTS_RUNNER_VOLUME_IMAGE` substituted before apply.

## Install

```bash
export TASKD_IMAGE="ghcr.io/kesokaj/lots-release/taskd:<sha>@sha256:<digest>"
export LOTS_RUNNER_VOLUME_IMAGE="ghcr.io/kesokaj/lots-release/lots-runner-volume:<sha>@sha256:<digest>"
kubectl kustomize k8s/standalone/taskd | envsubst '${TASKD_IMAGE} ${LOTS_RUNNER_VOLUME_IMAGE}' | kubectl apply -f -
```

## Verify

```bash
kubectl -n lots-taskd rollout status deploy/taskd
kubectl get tasks,workspaces,egressgateways,ingressgateways -A -w
```

## CRDs (`tasks.lots.dev/v1alpha1`)

| Kind | Plural | Short | Purpose |
|---|---|---|---|
| `Task` | `tasks` | `tsk` | Single-state-machine Substrate `Actor` lifecycle (`Pending`, `Running`, `Suspended`, `Completed`, `Failed`, `Terminating`). |
| `Workspace` | `workspaces` | `ws` | Immutable content-addressed Substrate snapshot `Tag` (`ws-<name>-<sha256[:12]>`). |
| `EgressGateway` | `egressgateways` | `egw` | Reusable outbound allowlist projected onto Substrate `EgressPolicy`. |
| `IngressGateway` | `ingressgateways` | `igw` | Inbound exposure policy (port `80` reserved for `lots-runner`). |
