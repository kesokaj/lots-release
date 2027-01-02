#!/usr/bin/env bash
# Automated PostgreSQL restore verification and SeaweedFS user-vault backup/verify drills.
set -euo pipefail

# shellcheck source=lib.sh disable=SC1091 # followed via -x --source-path=SCRIPTDIR in tests
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly DEFAULT_NAMESPACE="lots-cp"
readonly DEFAULT_SCRATCH_DB="portal_restore_drill"
readonly DEFAULT_DB_PREFIX="portal"
readonly PG_BACKUP_BUCKET="portal-pg-backups"
readonly PG_BACKUP_CRED_OBJ="seaweedfs-pg-backup-creds"
readonly S3_PORTAL_CRED_OBJ="seaweedfs-portal-creds"
readonly PG_POD="portal-postgres-0"
readonly MIN_SCHEMA_VERSION=11

WORK_DIR=""
PF_PID=""
DRILL_DB_ACTIVE=""
DRILL_ROLE_ACTIVE=""
STAGE_ARC_ACTIVE=""
STAGE_SHA_ACTIVE=""
KUBECTL_ARGS=()
S3_PORT=""

usage() {
  cat <<'EOF'
Usage:
  scripts/backup-drill.sh pg-restore-drill [--context <ctx>] [--namespace <ns>] [--db <scratch_db>] [--db-prefix <portal|ate_<id>>]
  scripts/backup-drill.sh seaweedfs-backup --out <dir> [--gcs <gs://...>] [--context <ctx>] [--namespace <ns>]
  scripts/backup-drill.sh seaweedfs-verify <archive>
  scripts/backup-drill.sh --help | -h | help

Subcommands:
  pg-restore-drill   Fetch latest portal-pg-backups dump and .sha256 from SeaweedFS,
                     verify SHA-256, restore into an ephemeral scratch DB inside
                     portal-postgres-0, verify schema/tables, and drop the scratch
                     DB on exit.
  seaweedfs-backup   Export encrypted user-vault objects (no KEK decryption) plus a
                     JSON inventory manifest of SeaweedFS buckets into a timestamped
                     .tar.gz archive with a matching .sha256 sidecar, with optional
                     upload to GCS.
  seaweedfs-verify   Verify archive SHA-256 sidecar, tar safety, manifest.json, and
                     exact byte size and SHA-256 of every exported user-vault blob.

Flags:
  --context <ctx>       Kubernetes context (default: current kubectl context)
  --namespace <ns>      Kubernetes namespace (default: lots-cp)
  --db <scratch_db>     Scratch database name for pg-restore-drill
                        (default: portal_restore_drill; never portal or postgres)
  --db-prefix <prefix>  Backup database prefix to restore-drill: portal or
                        ate_<db_id> (default: portal)
  --out <dir>           Output directory for seaweedfs-backup archive and .sha256
  --gcs <gs://...>      Optional GCS destination URI for seaweedfs-backup upload
  -h, --help            Show this help text
EOF
}

cleanup() {
  local db="${DRILL_DB_ACTIVE:-}"
  local role="${DRILL_ROLE_ACTIVE:-}"
  if [[ -n "${db}" ]]; then
    DRILL_DB_ACTIVE=""
    kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
      psql -v ON_ERROR_STOP=1 --username=postgres --dbname=postgres \
      -c "DROP DATABASE IF EXISTS ${db};" >/dev/null 2>&1 || true
  fi
  if [[ -n "${role}" ]]; then
    DRILL_ROLE_ACTIVE=""
    kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
      psql -v ON_ERROR_STOP=1 --username=postgres --dbname=postgres \
      -c "DROP ROLE IF EXISTS ${role};" >/dev/null 2>&1 || true
  fi
  if [[ -n "${STAGE_ARC_ACTIVE:-}" && -f "${STAGE_ARC_ACTIVE}" ]]; then
    rm -f -- "${STAGE_ARC_ACTIVE}" >/dev/null 2>&1 || true
    STAGE_ARC_ACTIVE=""
  fi
  if [[ -n "${STAGE_SHA_ACTIVE:-}" && -f "${STAGE_SHA_ACTIVE}" ]]; then
    rm -f -- "${STAGE_SHA_ACTIVE}" >/dev/null 2>&1 || true
    STAGE_SHA_ACTIVE=""
  fi
  if [[ -n "${PF_PID:-}" ]]; then
    local pid="${PF_PID}" i
    PF_PID=""
    kill "${pid}" >/dev/null 2>&1 || true
    for ((i = 0; i < 20; i++)); do
      kill -0 "${pid}" >/dev/null 2>&1 || break
      sleep 0.1
    done
    if kill -0 "${pid}" >/dev/null 2>&1; then
      kill -9 "${pid}" >/dev/null 2>&1 || true
    fi
    wait "${pid}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${WORK_DIR:-}" && -d "${WORK_DIR}" ]]; then
    local wd="${WORK_DIR}"
    WORK_DIR=""
    rm -rf -- "${wd}"
  fi
}

trap cleanup EXIT INT TERM

validate_namespace() {
  local ns="$1"
  [[ "${ns}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] ||
    die "invalid --namespace '${ns}': must match RFC 1123 DNS label"
}

validate_scratch_db() {
  local LC_ALL=C
  local db="$1"
  [[ "${db}" =~ ^[a-z][a-z0-9_]{0,54}$ ]] ||
    die "invalid --db '${db}': must match ^[a-z][a-z0-9_]*$ (max 55 chars)"
  case "${db}" in
    portal | postgres | template0 | template1 | portal_migrate | portal_app | portal_backup | \
      portal_db_admin | model_gateway_app | public | pg_* | ate_*)
      die "refusing protected database name '${db}' for --db"
      ;;
  esac
}

validate_db_prefix() {
  local LC_ALL=C
  local prefix="$1"
  if [[ "${prefix}" == "portal" ]]; then
    return 0
  fi
  if [[ "${prefix}" =~ ^ate_([a-z0-9_]{1,32})$ ]]; then
    local db_id="${BASH_REMATCH[1]}"
    if [[ "${db_id}" != pg_* && "${db_id}" != *_owner && "${db_id}" != *_rw ]]; then
      case "${db_id}" in
        portal | postgres | template0 | template1 | public | portal_app | portal_migrate | \
          portal_backup | portal_db_admin | model_gateway_app) ;;
        *) return 0 ;;
      esac
    fi
  fi
  die "invalid --db-prefix '${prefix}': expected 'portal' or 'ate_<db_id>'"
}

validate_gcs_uri() {
  local uri="$1"
  [[ "${uri}" =~ ^gs://[a-z0-9][a-z0-9._-]{1,61}[a-z0-9](/[^[:space:]]*)?$ ]] ||
    die "invalid --gcs URI '${uri}': expected gs://<bucket>[/<prefix>]"
}

build_kubectl_args() {
  local ctx="$1" ns="$2"
  KUBECTL_ARGS=()
  if [[ -n "${ctx}" ]]; then
    KUBECTL_ARGS+=(--context "${ctx}")
  fi
  KUBECTL_ARGS+=(-n "${ns}")
}

make_work_dir() {
  umask 077
  WORK_DIR="$(mktemp -d)" || die "failed to create temporary work directory"
  chmod 700 "${WORK_DIR}"
}

load_s3_creds() {
  local cred_obj="$1"
  local cred_json="${WORK_DIR}/cred_obj.json"
  kubectl "${KUBECTL_ARGS[@]}" get secret "${cred_obj}" -o json >"${cred_json}" ||
    die "failed to read Secret/${cred_obj}"
  python3 - "${cred_json}" "${WORK_DIR}/s3_ak" "${WORK_DIR}/s3_sk" <<'PY'
import base64, json, os, sys

cred_path, ak_path, sk_path = sys.argv[1:4]
with open(cred_path, "r", encoding="utf-8") as fh:
    obj = json.load(fh)
data = obj.get("data") or {}
for key, dst in (("access_key", ak_path), ("secret_key", sk_path)):
    raw = data.get(key, "")
    val = base64.b64decode(raw).decode("utf-8").strip() if raw else ""
    if not val:
        raise SystemExit(f"secret missing non-empty key: {key}")
    fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as out:
        out.write(val)
PY
  rm -f "${cred_json}"
}

start_s3_port_forward() {
  local pf_log="${WORK_DIR}/port-forward.log" ca_file="${WORK_DIR}/cp-pki-ca.pem" i line ca_pem=""
  ca_pem="$(kubectl "${KUBECTL_ARGS[@]}" get clustertrustbundle cp.podcert.lots.dev:identity:live -o jsonpath='{.spec.trustBundle}' 2>/dev/null || true)"
  if [[ "${ca_pem}" == *"BEGIN CERTIFICATE"* ]]; then
    printf '%s\n' "${ca_pem}" >"${ca_file}"
    export LOTS_S3_CA_FILE="${ca_file}"
    export LOTS_S3_SNI_HOST="seaweedfs-s3.lots-cp.svc.cluster.local"
  fi
  kubectl "${KUBECTL_ARGS[@]}" port-forward --address 127.0.0.1 svc/seaweedfs-s3 0:8333 \
    </dev/null >"${pf_log}" 2>&1 &
  PF_PID=$!
  S3_PORT=""
  for ((i = 0; i < 150; i++)); do
    if [[ -f "${pf_log}" ]]; then
      while IFS= read -r line; do
        if [[ "${line}" =~ Forwarding[[:space:]]+from[[:space:]]+127\.0\.0\.1:([0-9]+)[[:space:]]*-\> ]]; then
          S3_PORT="${BASH_REMATCH[1]}"
          return 0
        fi
      done <"${pf_log}"
    fi
    if ! kill -0 "${PF_PID}" >/dev/null 2>&1; then
      die "kubectl port-forward svc/seaweedfs-s3 exited early"
    fi
    sleep 0.2
  done
  die "timed out waiting for kubectl port-forward svc/seaweedfs-s3"
}

verify_sha256_sidecar() {
  local target="$1" sidecar="$2" expected actual
  [[ -f "${target}" ]] || die "missing file: ${target}"
  [[ -f "${sidecar}" ]] || die "missing checksum sidecar: ${sidecar}"
  expected=""
  IFS= read -r expected <"${sidecar}" || [[ -n "${expected}" ]] || die "empty checksum sidecar: ${sidecar}"
  expected="${expected%%[[:space:]]*}"
  expected="$(printf '%s' "${expected}" | tr '[:upper:]' '[:lower:]')"
  [[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || die "invalid SHA-256 format in ${sidecar}"
  actual="$(sha256_hex "${target}")"
  if [[ "${actual}" != "${expected}" ]]; then
    die "SHA-256 mismatch for ${target}: got ${actual}, want ${expected}"
  fi
  printf '%s\n' "${actual}"
}

run_py_tool() {
  python3 - "$@" <<'PY'
from __future__ import annotations

import datetime, hashlib, hmac, http.client, json, os, re, ssl, sys, tarfile, urllib.parse
import xml.etree.ElementTree as ET


class _SNIHTTPSConnection(http.client.HTTPSConnection):
    def __init__(self, host: str, port: int, *, sni_host: str, context: ssl.SSLContext, timeout: float = 60) -> None:
        super().__init__(host, port, timeout=timeout, context=context)
        self._sni_host = sni_host

    def connect(self) -> None:
        sock = self._create_connection((self.host, self.port), self.timeout, self.source_address)
        self.sock = self._context.wrap_socket(sock, server_hostname=self._sni_host)


def _open_s3_conn(port: int, timeout: float) -> http.client.HTTPConnection:
    ca_file = os.environ.get("LOTS_S3_CA_FILE", "").strip()
    if ca_file:
        ctx = ssl.create_default_context(cafile=ca_file)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_3
        ctx.check_hostname = True
        ctx.verify_mode = ssl.CERT_REQUIRED
        sni_host = os.environ.get("LOTS_S3_SNI_HOST", "seaweedfs-s3.lots-cp.svc.cluster.local").strip()
        return _SNIHTTPSConnection("127.0.0.1", port, sni_host=sni_host, context=ctx, timeout=timeout)
    return http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)

EMPTY_SHA256 = hashlib.sha256(b"").hexdigest()
MAX_LIST_PAGES = 500
MAX_MANIFEST_BYTES = 64 * 1024 * 1024


def read_text(path: str) -> str:
    with open(path, "r", encoding="utf-8") as fh:
        return fh.read().strip()


def rfc3986(val: str, safe: str = "-_.~") -> str:
    return urllib.parse.quote(val, safe=safe)


def canonical_query(items: list[tuple[str, str]]) -> str:
    pairs = sorted((rfc3986(k), rfc3986(v)) for k, v in items)
    return "&".join(f"{k}={v}" for k, v in pairs)


def sigv4_headers(
    method: str, host: str, path: str, query_str: str, ak: str, sk: str
) -> dict[str, str]:
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")
    region, service = "us-east-1", "s3"
    canon_uri = rfc3986(path, safe="/-_.~")
    canon_hdrs = (
        f"host:{host.lower()}\n"
        f"x-amz-content-sha256:{EMPTY_SHA256}\n"
        f"x-amz-date:{amz_date}\n"
    )
    signed = "host;x-amz-content-sha256;x-amz-date"
    canon_req = "\n".join([method, canon_uri, query_str, canon_hdrs, signed, EMPTY_SHA256])
    scope = f"{date_stamp}/{region}/{service}/aws4_request"
    sts = "\n".join([
        "AWS4-HMAC-SHA256",
        amz_date,
        scope,
        hashlib.sha256(canon_req.encode("utf-8")).hexdigest(),
    ])

    def mac(key: bytes, msg: str) -> bytes:
        return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()

    k_sig = mac(mac(mac(mac(("AWS4" + sk).encode("utf-8"), date_stamp), region), service), "aws4_request")
    sig = hmac.new(k_sig, sts.encode("utf-8"), hashlib.sha256).hexdigest()
    hdrs = {
        "Host": host,
        "x-amz-content-sha256": EMPTY_SHA256,
        "x-amz-date": amz_date,
    }
    auth_header = "Authorization"
    hdrs[auth_header] = f"AWS4-HMAC-SHA256 Credential={ak}/{scope}, SignedHeaders={signed}, Signature={sig}"
    return hdrs


def s3_get(port: int, ak: str, sk: str, path: str, query: list[tuple[str, str]] | None = None) -> bytes:
    host = f"127.0.0.1:{port}"
    qstr = canonical_query(query or [])
    target = f"{rfc3986(path, safe='/-_.~')}?{qstr}" if qstr else rfc3986(path, safe="/-_.~")
    hdrs = sigv4_headers("GET", host, path, qstr, ak, sk)
    conn = _open_s3_conn(port, timeout=60)
    try:
        conn.putrequest("GET", target, skip_host=True, skip_accept_encoding=True)
        for k, v in hdrs.items():
            conn.putheader(k, v)
        conn.endheaders()
        resp = conn.getresponse()
        body = resp.read()
        if resp.status != 200:
            raise SystemExit(f"S3 GET {path} failed with HTTP {resp.status}")
        return body
    finally:
        conn.close()


def s3_download(port: int, ak: str, sk: str, path: str, dst: str) -> tuple[int, str]:
    host = f"127.0.0.1:{port}"
    target = rfc3986(path, safe="/-_.~")
    hdrs = sigv4_headers("GET", host, path, "", ak, sk)
    conn = _open_s3_conn(port, timeout=300)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    h = hashlib.sha256()
    total = 0
    try:
        conn.putrequest("GET", target, skip_host=True, skip_accept_encoding=True)
        for k, v in hdrs.items():
            conn.putheader(k, v)
        conn.endheaders()
        resp = conn.getresponse()
        if resp.status != 200:
            resp.read()
            raise SystemExit(f"S3 GET {path} failed with HTTP {resp.status}")
        fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as out:
            while True:
                chunk = resp.read(1024 * 1024)
                if not chunk:
                    break
                out.write(chunk)
                h.update(chunk)
                total += len(chunk)
        return total, h.hexdigest()
    finally:
        conn.close()


def local_tag(elem: ET.Element) -> str:
    return elem.tag.rsplit("}", 1)[-1]


def child_text(elem: ET.Element, name: str) -> str:
    for ch in elem:
        if local_tag(ch) == name and ch.text:
            return ch.text
    return ""


def list_buckets(port: int, ak: str, sk: str) -> list[str]:
    root = ET.fromstring(s3_get(port, ak, sk, "/"))
    names: list[str] = []
    for elem in root.iter():
        if local_tag(elem) == "Bucket":
            name = child_text(elem, "Name").strip()
            if name:
                names.append(name)
    return sorted(set(names))


def list_objects(port: int, ak: str, sk: str, bucket: str) -> list[dict]:
    out: list[dict] = []
    token = ""
    for _ in range(MAX_LIST_PAGES):
        q = [("list-type", "2"), ("max-keys", "1000")]
        if token:
            q.append(("continuation-token", token))
        root = ET.fromstring(s3_get(port, ak, sk, f"/{bucket}", q))
        for ch in root:
            if local_tag(ch) == "Contents":
                out.append({
                    "key": child_text(ch, "Key"),
                    "size": int(child_text(ch, "Size") or "0"),
                    "etag": child_text(ch, "ETag").strip('"'),
                    "lastModified": child_text(ch, "LastModified"),
                })
        truncated = child_text(root, "IsTruncated").lower() == "true"
        nxt = child_text(root, "NextContinuationToken")
        if not truncated or not nxt:
            return sorted(out, key=lambda o: o["key"])
        token = nxt
    raise SystemExit(f"bucket {bucket} exceeded {MAX_LIST_PAGES} listing pages")


def validate_safe_relpath(rel: str) -> None:
    if not rel or len(rel) > 1024 or rel.startswith("/") or "\\" in rel:
        raise SystemExit(f"unsafe relative path: {rel!r}")
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in rel):
        raise SystemExit(f"control character in path: {rel!r}")
    for seg in rel.split("/"):
        if seg in ("", ".", ".."):
            raise SystemExit(f"unsafe path segment in: {rel!r}")


def cmd_fetch_latest_dump(args: list[str]) -> None:
    port, ak_file, sk_file, bucket, out_dir = int(args[0]), args[1], args[2], args[3], args[4]
    db_prefix = args[5] if len(args) > 5 else "portal"
    if db_prefix != "portal" and not re.fullmatch(r"ate_[a-z0-9_]{1,32}", db_prefix):
        raise SystemExit(f"invalid backup db prefix: {db_prefix!r}")
    ak, sk = read_text(ak_file), read_text(sk_file)
    objs = list_objects(port, ak, sk, bucket)
    by_key = {o["key"]: o for o in objs}
    hourly_prefix = f"hourly/{db_prefix}-"
    daily_prefix = f"daily/{db_prefix}-"
    dumps = [
        o for o in objs
        if o["key"].endswith(".dump")
        and (o["key"].startswith(hourly_prefix) or o["key"].startswith(daily_prefix))
    ]
    if not dumps:
        raise SystemExit(
            f"no {hourly_prefix}*.dump or {daily_prefix}*.dump objects found in s3://{bucket}"
        )
    dumps.sort(key=lambda o: (o["lastModified"], o["key"]), reverse=True)
    latest = dumps[0]["key"]
    sidecar = latest + ".sha256"
    if sidecar not in by_key:
        raise SystemExit(f"missing checksum sidecar s3://{bucket}/{sidecar}")
    s3_download(port, ak, sk, f"/{bucket}/{latest}", os.path.join(out_dir, "latest.dump"))
    s3_download(port, ak, sk, f"/{bucket}/{sidecar}", os.path.join(out_dir, "latest.dump.sha256"))
    print(latest)


def cmd_export_seaweedfs(args: list[str]) -> None:
    port, ak_file, sk_file, ns, stage_dir, archive_path = (
        int(args[0]), args[1], args[2], args[3], args[4], args[5]
    )
    ak, sk = read_text(ak_file), read_text(sk_file)
    os.makedirs(stage_dir, mode=0o700, exist_ok=True)
    buckets = list_buckets(port, ak, sk)
    inv: dict[str, dict] = {}
    total_objects = 0
    vault_count = 0
    vault_bytes = 0
    exported_files: list[tuple[str, str]] = []

    for bucket in buckets:
        objs = list_objects(port, ak, sk, bucket)
        entries: list[dict] = []
        b_bytes = 0
        for obj in objs:
            entry = {
                "key": obj["key"],
                "size": obj["size"],
                "etag": obj["etag"],
                "lastModified": obj["lastModified"],
            }
            if bucket == "user-vault":
                validate_safe_relpath(obj["key"])
                arc_rel = f"user-vault/{obj['key']}"
                local_dst = os.path.join(stage_dir, arc_rel)
                got_size, got_sha = s3_download(port, ak, sk, f"/{bucket}/{obj['key']}", local_dst)
                entry["size"] = got_size
                entry["sha256"] = got_sha
                entry["archivePath"] = arc_rel
                exported_files.append((arc_rel, local_dst))
                vault_count += 1
                vault_bytes += got_size
            b_bytes += entry["size"]
            entries.append(entry)
        total_objects += len(entries)
        inv[bucket] = {"objectCount": len(entries), "totalBytes": b_bytes, "objects": entries}

    manifest = {
        "formatVersion": 1,
        "createdAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "namespace": ns,
        "userVaultExportedCount": vault_count,
        "userVaultExportedBytes": vault_bytes,
        "buckets": inv,
    }
    manifest_path = os.path.join(stage_dir, "manifest.json")
    fd = os.open(manifest_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, indent=2, sort_keys=True)
        fh.write("\n")

    with tarfile.open(archive_path, "w:gz") as tf:
        tf.add(manifest_path, arcname="manifest.json", recursive=False)
        for arc_rel, local_dst in sorted(exported_files):
            tf.add(local_dst, arcname=arc_rel, recursive=False)
    print(f"{len(buckets)} {total_objects} {vault_count} {vault_bytes}")


def cmd_verify_archive(args: list[str]) -> None:
    archive_path = args[0]
    with tarfile.open(archive_path, "r:gz") as tf:
        members: dict[str, tarfile.TarInfo] = {}
        for m in tf.getmembers():
            validate_safe_relpath(m.name)
            if not (m.isfile() or m.isdir()):
                raise SystemExit(f"forbidden non-regular tar member: {m.name}")
            if m.name in members:
                raise SystemExit(f"duplicate tar member: {m.name}")
            members[m.name] = m
        mf = members.get("manifest.json")
        if mf is None or not mf.isfile():
            raise SystemExit("archive missing manifest.json")
        if mf.size > MAX_MANIFEST_BYTES:
            raise SystemExit("manifest.json exceeds size limit")
        raw_mf = tf.extractfile(mf)
        assert raw_mf is not None
        manifest = json.loads(raw_mf.read().decode("utf-8"))
        if not isinstance(manifest, dict) or manifest.get("formatVersion") != 1 or not isinstance(manifest.get("buckets"), dict):
            raise SystemExit("invalid manifest.json format")

        buckets = manifest["buckets"]
        uv_entry = buckets.get("user-vault")
        if uv_entry is None:
            vault_objs = []
        else:
            if not isinstance(uv_entry, dict):
                raise SystemExit("invalid user-vault bucket entry in manifest.json")
            vault_objs = uv_entry.get("objects")
            if vault_objs is None:
                vault_objs = []
            if not isinstance(vault_objs, list):
                raise SystemExit("invalid user-vault objects list in manifest.json")

        want_count = manifest.get("userVaultExportedCount")
        if isinstance(want_count, bool) or not isinstance(want_count, int) or want_count != len(vault_objs):
            raise SystemExit(f"manifest userVaultExportedCount mismatch: {want_count} != {len(vault_objs)}")

        verified_paths: set[str] = set()
        vault_bytes = 0
        for obj in vault_objs:
            if not isinstance(obj, dict):
                raise SystemExit("invalid object entry in manifest.json user-vault")
            arc_rel = obj.get("archivePath", "")
            want_sha = str(obj.get("sha256", "")).lower()
            want_size = obj.get("size")
            if not isinstance(arc_rel, str) or not arc_rel.startswith("user-vault/"):
                raise SystemExit(f"invalid archivePath in manifest: {arc_rel!r}")
            validate_safe_relpath(arc_rel)
            if arc_rel in verified_paths:
                raise SystemExit(f"duplicate archivePath in manifest: {arc_rel}")
            if not isinstance(want_size, int) or isinstance(want_size, bool) or want_size < 0:
                raise SystemExit(f"invalid size in manifest for {arc_rel}")
            if len(want_sha) != 64 or any(c not in "0123456789abcdef" for c in want_sha):
                raise SystemExit(f"invalid sha256 in manifest for {arc_rel}")
            tm = members.get(arc_rel)
            if tm is None or not tm.isfile():
                raise SystemExit(f"archive missing user-vault blob: {arc_rel}")
            if tm.size != want_size:
                raise SystemExit(f"size mismatch for {arc_rel}: tar={tm.size}, manifest={want_size}")
            stream = tf.extractfile(tm)
            assert stream is not None
            h = hashlib.sha256()
            read_len = 0
            while True:
                chunk = stream.read(1024 * 1024)
                if not chunk:
                    break
                h.update(chunk)
                read_len += len(chunk)
            if read_len != want_size or h.hexdigest() != want_sha:
                raise SystemExit(f"SHA-256 mismatch for {arc_rel}")
            verified_paths.add(arc_rel)
            vault_bytes += read_len

        want_bytes = manifest.get("userVaultExportedBytes")
        if isinstance(want_bytes, bool) or not isinstance(want_bytes, int) or want_bytes != vault_bytes:
            raise SystemExit(f"manifest userVaultExportedBytes mismatch: {want_bytes} != {vault_bytes}")

        allowed_files = verified_paths | {"manifest.json"}
        extra = sorted(
            name for name, m in members.items()
            if m.isfile() and name not in allowed_files
        )
        if extra:
            raise SystemExit(f"unlisted files in archive: {', '.join(extra)}")

        total_objects = 0
        for bname, b in buckets.items():
            if not isinstance(b, dict):
                raise SystemExit(f"invalid bucket entry in manifest.json: {bname}")
            bc = b.get("objectCount", 0)
            if isinstance(bc, bool) or not isinstance(bc, int) or bc < 0:
                raise SystemExit(f"invalid objectCount in manifest.json for {bname}")
            total_objects += bc
        print(f"{len(buckets)} {total_objects} {len(verified_paths)} {vault_bytes}")


def main(argv: list[str]) -> None:
    if len(argv) < 2:
        raise SystemExit("missing internal command")
    cmd, rest = argv[1], argv[2:]
    if cmd == "fetch-latest-dump":
        cmd_fetch_latest_dump(rest)
    elif cmd == "export-seaweedfs":
        cmd_export_seaweedfs(rest)
    elif cmd == "verify-archive":
        cmd_verify_archive(rest)
    else:
        raise SystemExit(f"unknown internal command: {cmd}")


if __name__ == "__main__":
    main(sys.argv)
PY
}

verify_restored_schema_and_tables() {
  local db="$1" role="$2" mig_out mig_ver mig_dirty table_out summary="" tbl cnt
  mig_out="$(kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
    psql -v ON_ERROR_STOP=1 --username="${role}" --dbname="${db}" -At -F '|' \
    -c "SELECT version, dirty FROM public.schema_migrations;")" ||
    die "failed to query schema_migrations in ${db}"
  [[ -n "${mig_out}" && "${mig_out}" != *$'\n'* ]] ||
    die "unexpected schema_migrations rows in ${db}: ${mig_out:-empty}"
  mig_ver="${mig_out%%|*}"
  mig_dirty="${mig_out#*|}"
  [[ "${mig_ver}" =~ ^[0-9]+$ ]] || die "invalid schema_migrations version: ${mig_ver}"
  ((mig_ver >= MIN_SCHEMA_VERSION)) ||
    die "schema_migrations version ${mig_ver} is below minimum ${MIN_SCHEMA_VERSION}"
  [[ "${mig_dirty}" == "f" || "${mig_dirty}" == "false" ]] ||
    die "schema_migrations dirty flag is '${mig_dirty}', expected false"

  table_out="$(kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
    psql -v ON_ERROR_STOP=1 --username="${role}" --dbname="${db}" -At -F '|' -c \
    "SELECT 'access_entries', count(*) FROM public.access_entries
     UNION ALL SELECT 'portal_settings', count(*) FROM public.portal_settings
     UNION ALL SELECT 'session_meta', count(*) FROM public.session_meta
     UNION ALL SELECT 'ended_sessions', count(*) FROM public.ended_sessions
     UNION ALL SELECT 'app_grant_jtis', count(*) FROM public.app_grant_jtis;")" ||
    die "core table verification failed in ${db}"

  local count_rows=0
  while IFS='|' read -r tbl cnt; do
    [[ -n "${tbl}" && "${cnt}" =~ ^[0-9]+$ ]] || die "unexpected table count row: ${tbl}|${cnt}"
    summary+="${summary:+ }${tbl}=${cnt}"
    count_rows=$((count_rows + 1))
  done <<<"${table_out}"
  ((count_rows == 5)) || die "expected 5 core tables in ${db}, verified ${count_rows}"
  printf '%s|%s\n' "${mig_ver}" "${summary}"
}

verify_restored_broker_db() {
  local db="$1" role="$2" prefix="$3" table_count="" schema_filter=""
  if [[ "${prefix}" == ate_* ]]; then
    schema_filter="schemaname = 'ateapi'"
  else
    schema_filter="schemaname NOT IN ('pg_catalog', 'information_schema')"
  fi
  table_count="$(kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
    psql -v ON_ERROR_STOP=1 --username="${role}" --dbname="${db}" -At \
    -c "SELECT count(*) FROM pg_tables WHERE ${schema_filter};")" ||
    die "broker table verification failed in ${db} (${prefix})"
  [[ "${table_count}" =~ ^[0-9]+$ ]] ||
    die "unexpected table count in ${db} (${prefix}): ${table_count:-empty}"
  ((table_count >= 1)) ||
    die "restored ${prefix} dump in ${db} has 0 user tables"
  printf 'n/a|user_tables=%s\n' "${table_count}"
}

cmd_pg_restore_drill() {
  local ctx="" ns="${DEFAULT_NAMESPACE}" db="${DEFAULT_SCRATCH_DB}" db_prefix="${DEFAULT_DB_PREFIX}"
  while (($# > 0)); do
    case "$1" in
      --context) (($# >= 2)) || die "--context requires a value"; ctx="$2"; shift 2 ;;
      --namespace) (($# >= 2)) || die "--namespace requires a value"; ns="$2"; shift 2 ;;
      --db) (($# >= 2)) || die "--db requires a value"; db="$2"; shift 2 ;;
      --db-prefix) (($# >= 2)) || die "--db-prefix requires a value"; db_prefix="$2"; shift 2 ;;
      -h | --help) usage; exit 0 ;;
      *) die "unknown option for pg-restore-drill: $1" ;;
    esac
  done

  validate_namespace "${ns}"
  validate_scratch_db "${db}"
  validate_db_prefix "${db_prefix}"
  require_cmd kubectl python3
  build_kubectl_args "${ctx}" "${ns}"
  make_work_dir

  log "Fetching latest ${db_prefix} PostgreSQL backup from SeaweedFS bucket ${PG_BACKUP_BUCKET}"
  load_s3_creds "${PG_BACKUP_CRED_OBJ}"
  start_s3_port_forward
  local dump_key dump_sha
  dump_key="$(run_py_tool fetch-latest-dump "${S3_PORT}" "${WORK_DIR}/s3_ak" "${WORK_DIR}/s3_sk" "${PG_BACKUP_BUCKET}" "${WORK_DIR}" "${db_prefix}")"
  dump_sha="$(verify_sha256_sidecar "${WORK_DIR}/latest.dump" "${WORK_DIR}/latest.dump.sha256")"
  note "Verified ${dump_key} (sha256=${dump_sha:0:12}...)"

  local drill_role="${db}_role"
  log "Restoring verified dump into scratch database ${db} as unprivileged role ${drill_role}"
  DRILL_DB_ACTIVE="${db}"
  DRILL_ROLE_ACTIVE="${drill_role}"
  kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
    psql -v ON_ERROR_STOP=1 --username=postgres --dbname=postgres \
    -c "DROP DATABASE IF EXISTS ${db};" >/dev/null
  kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
    psql -v ON_ERROR_STOP=1 --username=postgres --dbname=postgres \
    -c "DROP ROLE IF EXISTS ${drill_role};" >/dev/null
  kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
    psql -v ON_ERROR_STOP=1 --username=postgres --dbname=postgres \
    -c "CREATE ROLE ${drill_role} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;" >/dev/null
  kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
    psql -v ON_ERROR_STOP=1 --username=postgres --dbname=postgres \
    -c "CREATE DATABASE ${db} OWNER ${drill_role};" >/dev/null
  kubectl "${KUBECTL_ARGS[@]}" exec -i "${PG_POD}" -- \
    pg_restore --username="${drill_role}" --dbname="${db}" --no-owner --no-acl --exit-on-error \
    <"${WORK_DIR}/latest.dump"

  local verify_res schema_ver table_counts
  if [[ "${db_prefix}" == "portal" ]]; then
    log "Verifying schema_migrations and core table counts"
    verify_res="$(verify_restored_schema_and_tables "${db}" "${drill_role}")"
  else
    log "Verifying restored ${db_prefix} tables"
    verify_res="$(verify_restored_broker_db "${db}" "${drill_role}" "${db_prefix}")"
  fi
  schema_ver="${verify_res%%|*}"
  table_counts="${verify_res#*|}"

  log "Dropping scratch database ${db} and role ${drill_role}"
  kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
    psql -v ON_ERROR_STOP=1 --username=postgres --dbname=postgres \
    -c "DROP DATABASE IF EXISTS ${db};" >/dev/null
  DRILL_DB_ACTIVE=""
  kubectl "${KUBECTL_ARGS[@]}" exec "${PG_POD}" -- \
    psql -v ON_ERROR_STOP=1 --username=postgres --dbname=postgres \
    -c "DROP ROLE IF EXISTS ${drill_role};" >/dev/null
  DRILL_ROLE_ACTIVE=""

  printf 'PASS pg-restore-drill db_prefix=%s dump=%s sha256=%s schema_version=%s tables: %s\n' \
    "${db_prefix}" "${dump_key}" "${dump_sha:0:12}" "${schema_ver}" "${table_counts}"
}

upload_to_gcs() {
  local gcs_uri="$1" archive="$2" sidecar="$3"
  local dest="${gcs_uri%/}/"
  if command -v gcloud >/dev/null 2>&1; then
    gcloud storage cp -- "${archive}" "${sidecar}" "${dest}"
  elif command -v gsutil >/dev/null 2>&1; then
    gsutil cp -- "${archive}" "${sidecar}" "${dest}"
  else
    require_cmd gcloud
  fi
}

cmd_seaweedfs_backup() {
  local ctx="" ns="${DEFAULT_NAMESPACE}" out_dir="" gcs_uri=""
  while (($# > 0)); do
    case "$1" in
      --context) (($# >= 2)) || die "--context requires a value"; ctx="$2"; shift 2 ;;
      --namespace) (($# >= 2)) || die "--namespace requires a value"; ns="$2"; shift 2 ;;
      --out) (($# >= 2)) || die "--out requires a value"; out_dir="$2"; shift 2 ;;
      --gcs) (($# >= 2)) || die "--gcs requires a value"; gcs_uri="$2"; shift 2 ;;
      -h | --help) usage; exit 0 ;;
      *) die "unknown option for seaweedfs-backup: $1" ;;
    esac
  done

  [[ -n "${out_dir}" ]] || die "seaweedfs-backup requires --out <dir>"
  [[ "${out_dir}" != -* ]] || die "invalid --out directory '${out_dir}': must not start with '-'"
  validate_namespace "${ns}"
  if [[ -n "${gcs_uri}" ]]; then
    validate_gcs_uri "${gcs_uri}"
  fi
  require_cmd kubectl python3
  build_kubectl_args "${ctx}" "${ns}"
  make_work_dir
  mkdir -p -- "${out_dir}"

  log "Exporting encrypted user-vault objects and SeaweedFS bucket inventory"
  load_s3_creds "${S3_PORTAL_CRED_OBJ}"
  start_s3_port_forward

  local ts archive sidecar tmp_archive stage_arc stage_sha stats b_cnt obj_cnt v_cnt v_bytes arc_sha
  ts="$(date -u +%Y%m%d-%H%M%S)"
  archive="${out_dir%/}/lots-seaweedfs-backup-${ts}.tar.gz"
  sidecar="${archive}.sha256"
  tmp_archive="${WORK_DIR}/lots-seaweedfs-backup-${ts}.tar.gz"
  stats="$(run_py_tool export-seaweedfs "${S3_PORT}" "${WORK_DIR}/s3_ak" "${WORK_DIR}/s3_sk" "${ns}" "${WORK_DIR}/stage" "${tmp_archive}")"
  read -r b_cnt obj_cnt v_cnt v_bytes <<<"${stats}"
  arc_sha="$(sha256_hex "${tmp_archive}")"
  stage_arc="$(mktemp "${out_dir%/}/.lots-seaweedfs-arc.XXXXXX")" || die "failed to create staging archive in ${out_dir}"
  STAGE_ARC_ACTIVE="${stage_arc}"
  chmod 600 "${stage_arc}"
  cp -- "${tmp_archive}" "${stage_arc}"
  mv -f -- "${stage_arc}" "${archive}"
  STAGE_ARC_ACTIVE=""

  stage_sha="$(mktemp "${out_dir%/}/.lots-seaweedfs-sha.XXXXXX")" || die "failed to create staging sidecar in ${out_dir}"
  STAGE_SHA_ACTIVE="${stage_sha}"
  chmod 600 "${stage_sha}"
  printf '%s  %s\n' "${arc_sha}" "$(basename -- "${archive}")" >"${stage_sha}"
  mv -f -- "${stage_sha}" "${sidecar}"
  STAGE_SHA_ACTIVE=""

  if [[ -n "${gcs_uri}" ]]; then
    log "Uploading archive and checksum to ${gcs_uri}"
    upload_to_gcs "${gcs_uri}" "${archive}" "${sidecar}"
  fi

  printf 'PASS seaweedfs-backup archive=%s sha256_file=%s buckets=%s objects=%s user_vault_objects=%s user_vault_bytes=%s\n' \
    "${archive}" "${sidecar}" "${b_cnt}" "${obj_cnt}" "${v_cnt}" "${v_bytes}"
}

cmd_seaweedfs_verify() {
  local archive=""
  while (($# > 0)); do
    case "$1" in
      -h | --help) usage; exit 0 ;;
      -*) die "unknown option for seaweedfs-verify: $1" ;;
      *)
        [[ -z "${archive}" ]] || die "unexpected extra argument: $1"
        archive="$1"
        shift
        ;;
    esac
  done

  [[ -n "${archive}" ]] || die "seaweedfs-verify requires <archive>"
  require_cmd python3

  local sidecar="${archive}.sha256" arc_sha stats b_cnt obj_cnt v_cnt v_bytes
  arc_sha="$(verify_sha256_sidecar "${archive}" "${sidecar}")"
  stats="$(run_py_tool verify-archive "${archive}")"
  read -r b_cnt obj_cnt v_cnt v_bytes <<<"${stats}"

  printf 'PASS seaweedfs-verify archive=%s sha256=%s buckets=%s objects=%s user_vault_objects=%s user_vault_bytes=%s\n' \
    "${archive}" "${arc_sha:0:12}" "${b_cnt}" "${obj_cnt}" "${v_cnt}" "${v_bytes}"
}

main() {
  if (($# == 0)); then
    usage >&2
    exit 1
  fi
  local cmd="$1"
  shift
  case "${cmd}" in
    -h | --help | help) usage ;;
    pg-restore-drill) cmd_pg_restore_drill "$@" ;;
    seaweedfs-backup) cmd_seaweedfs_backup "$@" ;;
    seaweedfs-verify) cmd_seaweedfs_verify "$@" ;;
    *)
      usage >&2
      die "unknown subcommand: ${cmd}"
      ;;
  esac
}

main "$@"
