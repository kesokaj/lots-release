#!/usr/bin/env bash
# Platform stack version lock utility for Lots (versions.env).
# Inspects, verifies, pins immutable digests for, and audits the locked core
# platform stack (Kubernetes, Cilium, local-path-provisioner, Agent Substrate,
# AX, Kata, Cloud Hypervisor, SeaweedFS, PostgreSQL, Zot, OpenTelemetry +
# Grafana LGTM, Caddy, oauth2-proxy).
#
# Usage:
#   scripts/versions.sh show [--file PATH]                   Print lock date and key/value table
#   scripts/versions.sh verify [--file PATH]                 Offline structural check on versions.env
#   scripts/versions.sh pin [--all] [--dry-run] [--file PATH] [KEY ...]
#                                                            Resolve and write @sha256: digests (and refresh VERSIONS_LOCKED_DATE)
#   scripts/versions.sh check [--file PATH]                  Live read-only upstream audit (never mutates versions.env)
#
# Per-run overrides: VERSIONS_LOCKED_DATE.
set -euo pipefail

# shellcheck source=lib.sh disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

VERSIONS_FILE="${ROOT}/versions.env"
VERSIONS_LOCKED_DATE="${VERSIONS_LOCKED_DATE:-}"

if ! command -v python3 >/dev/null 2>&1; then
  die "missing required tool: python3"
fi

if [[ ! -f "${ROOT}/scripts/lib/versions.py" ]]; then
  die "missing helper script: ${ROOT}/scripts/lib/versions.py"
fi

exec python3 "${ROOT}/scripts/lib/versions.py" "${ROOT}" "${VERSIONS_FILE}" "${VERSIONS_LOCKED_DATE}" "$@"
