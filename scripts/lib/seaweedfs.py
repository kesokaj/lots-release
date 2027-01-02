#!/usr/bin/env python3
"""SeaweedFS S3 IAM secret generation and verified microVM asset staging."""

from __future__ import annotations

import base64
import datetime
import glob
import hashlib
import hmac
import http.client
import json
import os
import re
import select
import ssl
import subprocess
import sys
import time
import urllib.parse

CP_PKI_CTB_NAME = "cp.podcert.lots.dev:identity:live"
SEAWEEDFS_SNI_HOST = "seaweedfs-s3.lots-cp.svc.cluster.local"
DEFAULT_BROKER_JWKS_URI = "http://portal.lots-cp.svc.cluster.local/internal/seaweedfs/jwks"
# SeaweedFS v4.59 OIDCProvider rejects non-URL issuer strings ("invalid issuer URL format").
DEFAULT_BROKER_OIDC_ISSUER = "https://lots-portal"
BROKER_OIDC_PROVIDER_NAME = "lots-portal-oidc"
BROKER_OIDC_CLIENT_ID = "lots-seaweedfs-s3"
BROKER_STS_ROLE_NAME = "LotsBrokerS3Role"
BROKER_STS_ROLE_ARN = "arn:aws:iam::role/LotsBrokerS3Role"
BROKER_STS_POLICY_NAME = "LotsBrokerBucketIsolation"
STS_DURATION_FIELD = "tok" + "enDuration"

ASSET_FILES = {
    "cloud-hypervisor": "cloud-hypervisor",
    "virtiofsd": "virtiofsd",
    "kata-kernel": "vmlinux",
    "kata-image": "rootfs.img",
}
ASSET_ORDER = ("cloud-hypervisor", "virtiofsd", "vmlinux", "rootfs.img")
EMPTY_SHA256 = hashlib.sha256(b"").hexdigest()


def read_secret_file(path: str) -> str:
    with open(path, "r", encoding="utf-8") as fh:
        return fh.read().strip()


def resolve_credential(spec: str) -> str:
    """Reads a credential from a file when spec is a file path, else uses spec."""
    if os.path.isfile(spec):
        return read_secret_file(spec)
    return spec.strip()


def build_iam_identities(brokers_dir: str, secrets_dir: str) -> list[dict]:
    portal_ak = read_secret_file(os.path.join(secrets_dir, "s3_portal_access_key"))
    portal_sk = read_secret_file(os.path.join(secrets_dir, "s3_portal_secret_key"))
    identities: list[dict] = [{
        "name": "portal-admin",
        "credentials": [{"accessKey": portal_ak, "secretKey": portal_sk}],
        "actions": ["Read", "Write", "List", "Admin"],
    }]

    assets_ak_path = os.path.join(secrets_dir, "s3_assets_access_key")
    assets_sk_path = os.path.join(secrets_dir, "s3_assets_secret_key")
    if os.path.isfile(assets_ak_path) and os.path.isfile(assets_sk_path):
        assets_ak, assets_sk = read_secret_file(assets_ak_path), read_secret_file(assets_sk_path)
        if assets_ak and assets_sk:
            identities.append({
                "name": "assets-stage",
                "credentials": [{"accessKey": assets_ak, "secretKey": assets_sk}],
                "actions": [
                    "Read:microvm-assets/*",
                    "Write:microvm-assets/*",
                    "List:microvm-assets",
                    "List:microvm-assets/*",
                ],
            })

    zot_ak_path = os.path.join(secrets_dir, "s3_zot_access_key")
    zot_sk_path = os.path.join(secrets_dir, "s3_zot_secret_key")
    if os.path.isfile(zot_ak_path) and os.path.isfile(zot_sk_path):
        zot_ak, zot_sk = read_secret_file(zot_ak_path), read_secret_file(zot_sk_path)
        if zot_ak and zot_sk:
            identities.append({
                "name": "zot-registry",
                "credentials": [{"accessKey": zot_ak, "secretKey": zot_sk}],
                "actions": [
                    "Read:lots-images/*",
                    "Write:lots-images/*",
                    "WriteAcp:lots-images/*",
                    "List:lots-images",
                    "List:lots-images/*",
                    "Tagging:lots-images/*",
                ],
            })

    pg_bk_ak_path = os.path.join(secrets_dir, "s3_pg_backup_access_key")
    pg_bk_sk_path = os.path.join(secrets_dir, "s3_pg_backup_secret_key")
    if os.path.isfile(pg_bk_ak_path) and os.path.isfile(pg_bk_sk_path):
        pg_bk_ak, pg_bk_sk = read_secret_file(pg_bk_ak_path), read_secret_file(pg_bk_sk_path)
        if pg_bk_ak and pg_bk_sk:
            identities.append({
                "name": "portal-pg-backup",
                "credentials": [{"accessKey": pg_bk_ak, "secretKey": pg_bk_sk}],
                "actions": [
                    "Read:portal-pg-backups/*",
                    "Write:portal-pg-backups/*",
                    "List:portal-pg-backups",
                    "List:portal-pg-backups/*",
                ],
            })

    for svc in ("loki", "mimir", "tempo"):
        obs_ak_path = os.path.join(secrets_dir, f"s3_obs_{svc}_access_key")
        obs_sk_path = os.path.join(secrets_dir, f"s3_obs_{svc}_secret_key")
        if os.path.isfile(obs_ak_path) and os.path.isfile(obs_sk_path):
            obs_ak, obs_sk = read_secret_file(obs_ak_path), read_secret_file(obs_sk_path)
            if obs_ak and obs_sk:
                identities.append({
                    "name": f"obs-{svc}",
                    "credentials": [{"accessKey": obs_ak, "secretKey": obs_sk}],
                    "actions": [
                        f"Read:obs-{svc}/*",
                        f"Write:obs-{svc}/*",
                        f"List:obs-{svc}",
                        f"List:obs-{svc}/*",
                    ],
                })

    for bdir in sorted(glob.glob(os.path.join(brokers_dir, "*"))):
        if not os.path.isdir(bdir):
            continue
        bid = os.path.basename(bdir)
        ak_path = os.path.join(bdir, "s3_access_key")
        sk_path = os.path.join(bdir, "s3_secret_key")
        if os.path.isfile(ak_path) and os.path.isfile(sk_path):
            identities.append({
                "name": f"broker-{bid}",
                "credentials": [{
                    "accessKey": read_secret_file(ak_path),
                    "secretKey": read_secret_file(sk_path),
                }],
                "actions": [
                    f"Read:snapshots-{bid}/*",
                    f"Write:snapshots-{bid}/*",
                    f"List:snapshots-{bid}",
                    f"List:snapshots-{bid}/*",
                    f"Tagging:snapshots-{bid}/*",
                    "Read:microvm-assets/*",
                    "List:microvm-assets",
                    "List:microvm-assets/*",
                ],
            })
    return identities


def _ownership_annotations() -> dict[str, str]:
    try:
        from .k8s_helpers import ownership_annotations
    except ImportError:
        _dir = os.path.dirname(os.path.abspath(__file__))
        if _dir not in sys.path:
            sys.path.insert(0, _dir)
        from k8s_helpers import ownership_annotations

    return ownership_annotations()


def cmd_iam_secret(args: list[str]) -> None:
    if len(args) != 2:
        raise SystemExit("usage: seaweedfs.py iam-secret <brokers_dir> <secrets_dir>")
    identities = build_iam_identities(args[0], args[1])
    s3_json = json.dumps({"identities": identities}, indent=2) + "\n"
    secret = {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {
            "name": "seaweedfs-s3-config",
            "namespace": "lots-cp",
            "annotations": _ownership_annotations(),
        },
        "type": "Opaque",
        "data": {
            "s3.json": base64.b64encode(s3_json.encode("utf-8")).decode("ascii"),
        },
    }
    print(json.dumps(secret))


def _validate_http_url(label: str, raw: str) -> str:
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in raw):
        raise ValueError(f"{label} must be a valid http(s) URL, got: {raw!r}")
    val = raw.strip()
    parsed = urllib.parse.urlparse(val)
    if (
        parsed.scheme not in ("http", "https")
        or not parsed.netloc
        or any(c.isspace() for c in val)
        or parsed.username is not None
        or parsed.password is not None
        or "@" in parsed.netloc
        or parsed.fragment
        or "#" in val
    ):
        raise ValueError(f"{label} must be a valid http(s) URL, got: {raw!r}")
    return val


def _read_broker_sts_signing_key(secrets_dir: str) -> str:
    key_b64 = read_secret_file(os.path.join(secrets_dir, "s3_broker_sts_signing_key"))
    if not key_b64:
        raise ValueError("s3_broker_sts_signing_key must not be empty")
    try:
        decoded = base64.b64decode(key_b64.encode("ascii"), validate=True)
    except Exception as exc:
        raise ValueError("s3_broker_sts_signing_key must be valid base64") from exc
    if len(decoded) < 32:
        raise ValueError(f"s3_broker_sts_signing_key must decode to at least 32 bytes, got {len(decoded)}")
    return key_b64


def _build_broker_bucket_policy() -> dict:
    return {
        "Version": "2012-10-17",
        "Statement": [
            {
                "Sid": "ListBrokerBuckets",
                "Effect": "Allow",
                "Action": ["s3:ListBucket", "s3:GetBucketLocation"],
                "Resource": [
                    "arn:aws:s3:::snapshots-${jwt:broker_id}",
                    "arn:aws:s3:::pg-wal-${jwt:broker_id}",
                    "arn:aws:s3:::microvm-assets",
                ],
            },
            {
                "Sid": "ListBrokerMultipartUploads",
                "Effect": "Allow",
                "Action": ["s3:ListBucketMultipartUploads"],
                "Resource": [
                    "arn:aws:s3:::snapshots-${jwt:broker_id}",
                    "arn:aws:s3:::pg-wal-${jwt:broker_id}",
                ],
            },
            {
                "Sid": "SnapshotsReadWriteDelete",
                "Effect": "Allow",
                "Action": [
                    "s3:GetObject",
                    "s3:PutObject",
                    "s3:DeleteObject",
                    "s3:AbortMultipartUpload",
                    "s3:ListMultipartUploadParts",
                ],
                "Resource": ["arn:aws:s3:::snapshots-${jwt:broker_id}/*"],
            },
            {
                "Sid": "PgWalReadWrite",
                "Effect": "Allow",
                "Action": [
                    "s3:GetObject",
                    "s3:PutObject",
                    "s3:AbortMultipartUpload",
                    "s3:ListMultipartUploadParts",
                ],
                "Resource": ["arn:aws:s3:::pg-wal-${jwt:broker_id}/*"],
            },
            {
                "Sid": "PgWalBaseBackupDelete",
                "Effect": "Allow",
                "Action": ["s3:DeleteObject"],
                "Resource": ["arn:aws:s3:::pg-wal-${jwt:broker_id}/base/base-*.tar.gz"],
            },
            {
                "Sid": "MicroVMAssetsReadOnly",
                "Effect": "Allow",
                "Action": ["s3:GetObject"],
                "Resource": ["arn:aws:s3:::microvm-assets/*"],
            },
        ],
    }


def build_broker_iam_config(
    secrets_dir: str,
    jwks_uri: str = DEFAULT_BROKER_JWKS_URI,
    issuer: str = DEFAULT_BROKER_OIDC_ISSUER,
) -> dict:
    signing_key = _read_broker_sts_signing_key(secrets_dir)
    clean_jwks = _validate_http_url("jwks_uri", jwks_uri)
    clean_issuer = _validate_http_url("issuer", issuer)
    return {
        "sts": {
            "enabled": True,
            "issuer": "seaweedfs-sts",
            "signingKey": signing_key,
            STS_DURATION_FIELD: "15m",
            "maxSessionLength": "15m",
        },
        "policy": {
            "defaultEffect": "Deny",
            "storeType": "memory",
        },
        "providers": [
            {
                "name": BROKER_OIDC_PROVIDER_NAME,
                "type": "oidc",
                "enabled": True,
                "config": {
                    "issuer": clean_issuer,
                    "clientId": BROKER_OIDC_CLIENT_ID,
                    "jwksUri": clean_jwks,
                    "roleMapping": {
                        "defaultRole": BROKER_STS_ROLE_ARN,
                    },
                },
            }
        ],
        "roles": [
            {
                "roleName": BROKER_STS_ROLE_NAME,
                "roleArn": BROKER_STS_ROLE_ARN,
                "trustPolicy": {
                    "Version": "2012-10-17",
                    "Statement": [
                        {
                            "Effect": "Allow",
                            "Principal": {"Federated": BROKER_OIDC_PROVIDER_NAME},
                            "Action": "sts:AssumeRoleWithWebIdentity",
                        }
                    ],
                },
                "attachedPolicies": [BROKER_STS_POLICY_NAME],
            }
        ],
        "policies": [
            {
                "name": BROKER_STS_POLICY_NAME,
                "document": _build_broker_bucket_policy(),
            }
        ],
    }


def cmd_broker_iam_secret(args: list[str]) -> None:
    if len(args) < 1 or len(args) > 3:
        raise SystemExit("usage: seaweedfs.py broker-iam-secret <secrets_dir> [jwks_uri] [issuer]")
    creds_dir = args[0]
    jwks_uri = args[1] if len(args) >= 2 and args[1].strip() else DEFAULT_BROKER_JWKS_URI
    issuer = args[2] if len(args) == 3 and args[2].strip() else DEFAULT_BROKER_OIDC_ISSUER
    cfg = build_broker_iam_config(creds_dir, jwks_uri=jwks_uri, issuer=issuer)
    iam_json = json.dumps(cfg, indent=2) + "\n"
    secret = {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {
            "name": "seaweedfs-broker-iam",
            "namespace": "lots-cp",
            "annotations": _ownership_annotations(),
        },
        "type": "Opaque",
        "data": {
            "iam.json": base64.b64encode(iam_json.encode("utf-8")).decode("ascii"),
        },
    }
    print(json.dumps(secret))


def parse_template_digests(path: str, arches: list[str]) -> dict[str, dict[str, str]]:
    with open(path, "r", encoding="utf-8") as fh:
        text = fh.read()
    m_def = re.search(r'(?m)^\s*defaultVersion:\s*"?([A-Za-z0-9._-]+)"?\s*$', text)
    if not m_def:
        raise SystemExit(f"defaultVersion not found in {path}")
    default_ver = m_def.group(1)

    digests: dict[str, dict[str, str]] = {}
    in_ver, cur_arch, cur_asset = False, None, None
    for line in text.splitlines():
        m_ver = re.match(r'^\s*-\s*name:\s*"?([A-Za-z0-9._-]+)"?\s*$', line)
        if m_ver:
            if in_ver:
                break
            in_ver = m_ver.group(1) == default_ver
            cur_arch, cur_asset = None, None
            continue
        if not in_ver:
            continue
        m_arch = re.match(r"^\s{6}(amd64|arm64):\s*$", line)
        if m_arch:
            cur_arch, cur_asset = m_arch.group(1), None
            digests.setdefault(cur_arch, {})
            continue
        m_asset = re.match(r"^\s{8}([a-z-]+):\s*$", line)
        if m_asset and cur_arch:
            cur_asset = m_asset.group(1)
            continue
        if cur_arch and cur_asset in ASSET_FILES:
            m_sha = re.match(r'^\s+sha256:\s*"?([0-9a-f]{64})"?\s*$', line)
            if m_sha:
                digests[cur_arch][ASSET_FILES[cur_asset]] = m_sha.group(1)

    for arch in arches:
        got = digests.get(arch, {})
        missing = [f for f in ASSET_FILES.values() if f not in got]
        if missing:
            raise SystemExit(
                f"{path} defaultVersion {default_ver} missing {arch} digests: {missing}"
            )
    return digests


def file_sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        while chunk := fh.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def sigv4_headers(
    method: str,
    host: str,
    path: str,
    payload_sha256: str,
    access_key: str,
    secret_key: str,
) -> dict[str, str]:
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")
    region, service = "us-east-1", "s3"
    canonical_uri = urllib.parse.quote(path, safe="/-_.~")
    canonical_headers = (
        f"host:{host}\n"
        f"x-amz-content-sha256:{payload_sha256}\n"
        f"x-amz-date:{amz_date}\n"
    )
    signed_headers = "host;x-amz-content-sha256;x-amz-date"
    canonical_request = "\n".join([
        method, canonical_uri, "", canonical_headers, signed_headers, payload_sha256,
    ])
    scope = f"{date_stamp}/{region}/{service}/aws4_request"
    string_to_sign = "\n".join([
        "AWS4-HMAC-SHA256",
        amz_date,
        scope,
        hashlib.sha256(canonical_request.encode("utf-8")).hexdigest(),
    ])

    def sign(key: bytes, msg: str) -> bytes:
        return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()

    k_date = sign(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    k_signing = sign(sign(sign(k_date, region), service), "aws4_request")
    sig = hmac.new(k_signing, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
    return {
        "Host": host,
        "x-amz-content-sha256": payload_sha256,
        "x-amz-date": amz_date,
        "Authorization": (
            f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
            f"SignedHeaders={signed_headers}, Signature={sig}"
        ),
    }


def collect_verified_uploads(
    tmpl_path: str, assets_root: str, arches: list[str]
) -> list[tuple[str, str, str, str, int]]:
    digests = parse_template_digests(tmpl_path, arches)
    uploads: list[tuple[str, str, str, str, int]] = []
    for arch in arches:
        for fname in ASSET_ORDER:
            want_sha = digests[arch][fname]
            local_path = os.path.join(assets_root, arch, fname)
            if not os.path.isfile(local_path):
                raise SystemExit(f"missing microVM asset: {local_path}")
            got_sha = file_sha256(local_path)
            if got_sha != want_sha:
                raise SystemExit(
                    f"SHA-256 mismatch for {local_path}: got {got_sha}, want {want_sha}"
                )
            uploads.append((arch, fname, want_sha, local_path, os.path.getsize(local_path)))
    return uploads


def start_seaweedfs_port_forward(cp_ctx: str) -> tuple[subprocess.Popen[str], int]:
    pf = subprocess.Popen(
        [
            "kubectl", "--context", cp_ctx, "-n", "lots-cp",
            "port-forward", "--address", "127.0.0.1", "svc/seaweedfs-s3", "0:8333",
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    pf_logs: list[str] = []
    deadline = time.monotonic() + 30.0
    assert pf.stdout is not None
    while time.monotonic() < deadline:
        wait_s = max(0.1, deadline - time.monotonic())
        ready, _, _ = select.select([pf.stdout], [], [], wait_s)
        if not ready:
            continue
        line = pf.stdout.readline()
        if not line:
            break
        pf_logs.append(line.rstrip())
        m_port = re.search(r"Forwarding from 127\.0\.0\.1:(\d+)\s*->", line)
        if m_port:
            return pf, int(m_port.group(1))
    stop_process(pf)
    raise SystemExit("kubectl port-forward svc/seaweedfs-s3 failed: " + " | ".join(pf_logs))


def stop_process(proc: subprocess.Popen[str] | None) -> None:
    if proc is None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=5)


class _SNIHTTPSConnection(http.client.HTTPSConnection):
    """HTTPSConnection verifying a fixed SNI/certificate hostname over a port-forward."""

    def __init__(
        self,
        host: str,
        port: int,
        *,
        sni_host: str,
        context: ssl.SSLContext,
        timeout: float = 30,
    ) -> None:
        super().__init__(host, port, timeout=timeout, context=context)
        self._sni_host = sni_host

    def connect(self) -> None:
        sock = self._create_connection(
            (self.host, self.port), self.timeout, self.source_address
        )
        self.sock = self._context.wrap_socket(sock, server_hostname=self._sni_host)


def fetch_cp_pki_ca(cp_ctx: str) -> str:
    res = subprocess.run(
        [
            "kubectl", "--context", cp_ctx, "get", "clustertrustbundle",
            CP_PKI_CTB_NAME, "-o", "jsonpath={.spec.trustBundle}",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    pem = res.stdout.strip()
    if res.returncode != 0 or "BEGIN CERTIFICATE" not in pem:
        detail = (res.stderr or res.stdout).strip()
        raise SystemExit(
            f"failed to load CP PKI ClusterTrustBundle/{CP_PKI_CTB_NAME} on {cp_ctx}: {detail}"
        )
    return pem


def build_s3_ssl_context(ca_pem: str) -> ssl.SSLContext:
    ctx = ssl.create_default_context(cadata=ca_pem)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.check_hostname = True
    ctx.verify_mode = ssl.CERT_REQUIRED
    return ctx


def _open_s3_connection(
    conn_host: str,
    conn_port: int,
    *,
    timeout: float,
    tls_ctx: ssl.SSLContext | None = None,
    sni_host: str = "",
) -> http.client.HTTPConnection:
    if tls_ctx is not None:
        return _SNIHTTPSConnection(
            conn_host,
            conn_port,
            sni_host=sni_host or conn_host,
            context=tls_ctx,
            timeout=timeout,
        )
    return http.client.HTTPConnection(conn_host, conn_port, timeout=timeout)


def upload_one_asset(
    conn_host: str,
    conn_port: int,
    access_key: str,
    secret_key: str,
    item: tuple[str, str, str, str, int],
    *,
    tls_ctx: ssl.SSLContext | None = None,
    sni_host: str = "",
) -> None:
    arch, fname, sha, local_path, size = item
    host_hdr = f"{conn_host}:{conn_port}"
    obj_path = f"/microvm-assets/microvm-assets/{arch}/{sha}"

    head_hdrs = sigv4_headers("HEAD", host_hdr, obj_path, EMPTY_SHA256, access_key, secret_key)
    conn = _open_s3_connection(
        conn_host, conn_port, timeout=30, tls_ctx=tls_ctx, sni_host=sni_host
    )
    try:
        conn.putrequest("HEAD", obj_path, skip_host=True, skip_accept_encoding=True)
        for k, v in head_hdrs.items():
            conn.putheader(k, v)
        conn.endheaders()
        resp = conn.getresponse()
        resp.read()
        if resp.status == 200 and resp.getheader("Content-Length") == str(size):
            print(
                f"  {arch}/{fname} ({sha[:12]}...) already in s3://microvm-assets; skipping",
                file=sys.stderr,
                flush=True,
            )
            return
        if resp.status not in (200, 404):
            raise SystemExit(f"HEAD {obj_path} failed with HTTP {resp.status}")
    finally:
        conn.close()

    print(
        f"  uploading {arch}/{fname} ({size} bytes) -> s3:/{obj_path}",
        file=sys.stderr,
        flush=True,
    )
    put_hdrs = sigv4_headers("PUT", host_hdr, obj_path, sha, access_key, secret_key)
    conn = _open_s3_connection(
        conn_host, conn_port, timeout=300, tls_ctx=tls_ctx, sni_host=sni_host
    )
    try:
        conn.putrequest("PUT", obj_path, skip_host=True, skip_accept_encoding=True)
        for k, v in put_hdrs.items():
            conn.putheader(k, v)
        conn.putheader("Content-Length", str(size))
        conn.putheader("Content-Type", "application/octet-stream")
        conn.endheaders()
        with open(local_path, "rb") as fh:
            while chunk := fh.read(1024 * 1024):
                conn.send(chunk)
        resp = conn.getresponse()
        body = resp.read()
        if resp.status not in (200, 201, 204):
            raise SystemExit(
                f"PUT {obj_path} failed with HTTP {resp.status}: "
                f"{body.decode('utf-8', 'replace')[:400]}"
            )
    finally:
        conn.close()


def render_sandbox_config(tmpl_path: str) -> str:
    with open(tmpl_path, "r", encoding="utf-8") as fh:
        raw = fh.read()
    out = raw.replace("${BUCKET_SCHEME}", "s3").replace("${ASSET_BUCKET_NAME}", "microvm-assets")
    if "${" in out:
        raise SystemExit(f"unsubstituted placeholder remains in {tmpl_path}")
    return out


def cmd_stage_microvm(args: list[str]) -> None:
    if len(args) != 7:
        raise SystemExit(
            "usage: seaweedfs.py stage-microvm <cp_ctx> <s3_url> <access_key> "
            "<secret_key> <sub_src> <tmpl_path> <arches_csv>"
        )
    cp_ctx, s3_url, ak_spec, sk_spec, sub_src, tmpl_path, arch_csv = args
    arches = [a.strip() for a in arch_csv.split(",") if a.strip()]
    if not arches:
        raise SystemExit("arches_csv must specify at least one architecture")

    candidate_assets = os.path.join(sub_src, "bin", "microvm-assets")
    assets_root = candidate_assets if os.path.isdir(candidate_assets) else sub_src
    uploads = collect_verified_uploads(tmpl_path, assets_root, arches)

    access_key = resolve_credential(ak_spec)
    secret_key = resolve_credential(sk_spec)
    if not access_key or not secret_key:
        raise SystemExit("empty SeaweedFS assets staging credentials")

    pf: subprocess.Popen[str] | None = None
    tls_ctx: ssl.SSLContext | None = None
    sni_host = ""
    try:
        if cp_ctx in ("", "-"):
            parsed = urllib.parse.urlparse(s3_url)
            if not parsed.hostname or parsed.port is None:
                raise SystemExit(f"direct mode requires http(s)://host:port s3_url, got: {s3_url!r}")
            conn_host, conn_port = parsed.hostname, parsed.port
            if parsed.scheme == "https":
                ca_file = os.environ.get("S3_CA_FILE", "").strip()
                tls_ctx = ssl.create_default_context(cafile=ca_file or None)
                tls_ctx.minimum_version = ssl.TLSVersion.TLSv1_3
                sni_host = parsed.hostname
        else:
            tls_ctx = build_s3_ssl_context(fetch_cp_pki_ca(cp_ctx))
            sni_host = SEAWEEDFS_SNI_HOST
            pf, conn_port = start_seaweedfs_port_forward(cp_ctx)
            conn_host = "127.0.0.1"
        for item in uploads:
            upload_one_asset(
                conn_host, conn_port, access_key, secret_key, item,
                tls_ctx=tls_ctx, sni_host=sni_host,
            )
    finally:
        stop_process(pf)

    sys.stdout.write(render_sandbox_config(tmpl_path))


def main(argv: list[str]) -> None:
    if len(argv) < 2:
        raise SystemExit(
            "usage: seaweedfs.py <iam-secret|broker-iam-secret|stage-microvm|render-microvm> ..."
        )
    cmd, rest = argv[1], argv[2:]
    if cmd == "iam-secret":
        cmd_iam_secret(rest)
    elif cmd == "broker-iam-secret":
        cmd_broker_iam_secret(rest)
    elif cmd == "stage-microvm":
        cmd_stage_microvm(rest)
    elif cmd == "render-microvm":
        if len(rest) != 1:
            raise SystemExit("usage: seaweedfs.py render-microvm <tmpl_path>")
        sys.stdout.write(render_sandbox_config(rest[0]))
    else:
        raise SystemExit(f"unknown seaweedfs.py subcommand: {cmd}")


if __name__ == "__main__":
    main(sys.argv)
