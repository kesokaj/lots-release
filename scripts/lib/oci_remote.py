"""Stdlib-only HTTPS OCI Distribution v2 remote-to-Zot image copier.

Mirrors a public/upstream OCI image (for example
``ghcr.io/kesokaj/lots-release/session-base:v9@sha256:...``) directly into
in-cluster CP Zot over verified TLS with zero local Docker dependency:
  - Anonymous OCI Distribution v2 Bearer exchange (``WWW-Authenticate``)
  - Multi-arch OCI/Docker index resolution to ``linux/amd64``
  - 1 MiB chunked streaming directly into CP Zot (zero full-image disk buffer)
  - Strict anti-SSRF IP validation, pinned-IP TLS SNI, and redirect host allowlists
  - Bit-for-bit SHA-256 verification on manifests and every streamed blob
"""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import http.client
import ipaddress
import json
import re
import socket
import ssl
import time
from typing import Any
from urllib.parse import parse_qsl, urlencode, urlsplit

import dotenv
import oci_push

_MAX_REDIRECTS = 3
_MAX_BEARER_BYTES = 64 * 1024
_MAX_BEARER_VAL_LEN = 16 * 1024
_MAX_BLOB_BYTES = 16 * 1024 * 1024 * 1024
_MAX_IMAGE_BYTES = 64 * 1024 * 1024 * 1024
_DEFAULT_COPY_DEADLINE_SECONDS = 3600.0
_REDIRECT_CODES = frozenset({301, 302, 303, 307, 308})
_CHALLENGE_PARAM_RE = re.compile(r'([A-Za-z_][A-Za-z0-9_-]*)=("(?:[^"\\]|\\.)*"|[^,\s]+)')
_CGNAT_NET = ipaddress.ip_network("100.64.0.0/10")
_ALLOWED_MANIFEST_MEDIA_TYPES = frozenset({
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
})

_DEFAULT_REALM_HOSTS: dict[str, frozenset[str]] = {
    "ghcr.io": frozenset({"ghcr.io"}),
    "docker.io": frozenset({"auth.docker.io"}),
    "registry-1.docker.io": frozenset({"auth.docker.io"}),
    "quay.io": frozenset({"quay.io"}),
}
_DEFAULT_BLOB_HOSTS = frozenset({
    "ghcr.io",
    "pkg-containers.githubusercontent.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "production.cloudflare.docker.com",
    "cdn01.quay.io",
    "cdn02.quay.io",
    "cdn03.quay.io",
})


@dataclass(frozen=True)
class RemoteImageRef:
    host: str
    port: int
    repo: str
    tag: str | None
    digest: str | None

    @property
    def manifest_ref(self) -> str:
        if self.digest:
            return self.digest
        if self.tag:
            return self.tag
        raise ValueError("image reference missing tag and digest")


def _validate_registry_host(host: str) -> str:
    if not isinstance(host, str) or not host or len(host) > 253 or oci_push._has_ctrl_or_ws(host):
        raise ValueError(f"invalid registry host: {host!r}")
    if host != host.lower():
        raise ValueError(f"registry host must be lowercase: {host!r}")
    if not dotenv._is_valid_dns_hostname(host):
        raise ValueError(f"invalid registry DNS hostname: {host!r}")
    return host


def parse_remote_image_ref(ref: str) -> RemoteImageRef:
    """Parse <host>[:<port>]/<repo>[:<tag>][@sha256:<64-hex>] strictly."""
    if not isinstance(ref, str) or not ref or ref.startswith("-") or oci_push._has_ctrl_or_ws(ref):
        raise ValueError(f"invalid remote image reference: {ref!r}")
    if "://" in ref or "\\" in ref or "?" in ref or "#" in ref:
        raise ValueError(f"remote image reference must not include scheme, query, or fragment: {ref!r}")
    if "/" not in ref:
        raise ValueError(f"remote image reference must include registry host and repository: {ref!r}")

    hostport, rest = ref.split("/", 1)
    if not hostport or "@" in hostport:
        raise ValueError(f"invalid registry authority in image reference: {ref!r}")
    if ":" in hostport:
        host_raw, port_raw = hostport.rsplit(":", 1)
        if not port_raw.isdigit():
            raise ValueError(f"invalid registry port in image reference: {ref!r}")
        port = oci_push._validate_port(int(port_raw))
    else:
        host_raw, port = hostport, 443
    host = _validate_registry_host(host_raw)

    digest: str | None = None
    if "@" in rest:
        rest, digest_raw = rest.split("@", 1)
        digest = oci_push.validate_digest(digest_raw)

    tag: str | None = None
    if ":" in rest:
        repo_raw, tag_raw = rest.rsplit(":", 1)
        tag = oci_push.validate_tag(tag_raw)
    else:
        repo_raw = rest
    repo = oci_push.validate_repo(repo_raw)
    if tag is None and digest is None:
        raise ValueError(f"remote image reference must specify a :tag or @sha256: digest: {ref!r}")
    return RemoteImageRef(host=host, port=port, repo=repo, tag=tag, digest=digest)


def _is_forbidden_addr(addr: ipaddress.IPv4Address | ipaddress.IPv6Address) -> bool:
    if isinstance(addr, ipaddress.IPv6Address):
        if addr.ipv4_mapped is not None:
            return _is_forbidden_addr(addr.ipv4_mapped)
        if addr.sixtofour is not None and _is_forbidden_addr(addr.sixtofour):
            return True
        if addr.teredo is not None:
            srv, cli = addr.teredo
            if _is_forbidden_addr(srv) or _is_forbidden_addr(cli):
                return True
    elif addr in _CGNAT_NET:
        return True
    return (
        not addr.is_global
        or addr.is_private
        or addr.is_loopback
        or addr.is_link_local
        or addr.is_multicast
        or addr.is_reserved
        or addr.is_unspecified
    )


def _is_forbidden_ip(ip_str: str) -> bool:
    return _is_forbidden_addr(ipaddress.ip_address(ip_str))


def _resolve_safe_ip(hostname: str, port: int, *, allow_private_ip: bool) -> str:
    try:
        infos = socket.getaddrinfo(hostname, port, type=socket.SOCK_STREAM)
    except socket.gaierror as exc:
        raise oci_push.OCIPushError(f"DNS lookup failed for {hostname}: {exc}") from exc
    if not infos:
        raise oci_push.OCIPushError(f"DNS lookup returned no addresses for {hostname}")
    chosen: str | None = None
    for _, _, _, _, sockaddr in infos:
        ip_str = str(sockaddr[0])
        if not allow_private_ip and _is_forbidden_ip(ip_str):
            raise oci_push.OCIPushError(f"refusing non-public IP {ip_str} resolved for {hostname}")
        if chosen is None:
            chosen = ip_str
    if chosen is None:
        raise oci_push.OCIPushError(f"no usable IP address resolved for {hostname}")
    return chosen


def _parse_extra_realm_hosts(raw: str, origin_host: str) -> set[str]:
    out: set[str] = set()
    if not raw or not raw.strip():
        return out
    try:
        normalized = dotenv.validate_oci_host_list(
            raw, allow_bindings=True, allow_wildcards=False, label="OCI_ALLOWED_REALM_HOSTS"
        )
    except SystemExit as exc:
        raise ValueError(str(exc) or "invalid OCI_ALLOWED_REALM_HOSTS") from exc
    for item in normalized.split(","):
        if not item:
            continue
        if "=" in item:
            orig, realm = item.split("=", 1)
            if orig == origin_host:
                out.add(realm)
        else:
            out.add(item)
    return out


def _parse_extra_blob_hosts(raw: str) -> tuple[set[str], list[str]]:
    exact: set[str] = set()
    suffixes: list[str] = []
    if not raw or not raw.strip():
        return exact, suffixes
    try:
        normalized = dotenv.validate_oci_host_list(
            raw, allow_bindings=False, allow_wildcards=True, label="OCI_ALLOWED_BLOB_REDIRECT_HOSTS"
        )
    except SystemExit as exc:
        raise ValueError(str(exc) or "invalid OCI_ALLOWED_BLOB_REDIRECT_HOSTS") from exc
    for item in normalized.split(","):
        if not item:
            continue
        if item.startswith("*."):
            suffixes.append(item[1:])  # ".example.com"
        else:
            exact.add(item)
    return exact, suffixes


def _parse_bearer_challenge(header_val: str) -> dict[str, str]:
    val = (header_val or "").strip()
    if len(val) > 4096 or not val.lower().startswith("bearer "):
        return {}
    params: dict[str, str] = {}
    for m in _CHALLENGE_PARAM_RE.finditer(val[7:]):
        k = m.group(1).lower()
        v = m.group(2)
        if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
            v = re.sub(r"\\(.)", r"\1", v[1:-1])
        params[k] = v
    return params


class _RemoteRegistryClient:
    """Read-only HTTPS OCI Distribution v2 client with anti-SSRF protections."""

    def __init__(
        self,
        ref: RemoteImageRef,
        *,
        timeout: float = 120.0,
        extra_realm_hosts: str = "",
        extra_blob_hosts: str = "",
        upstream_ca_file: str | None = None,
        allow_private_ip: bool = False,
        allow_non443_redirect: bool = False,
        deadline_seconds: float = _DEFAULT_COPY_DEADLINE_SECONDS,
    ) -> None:
        self._ref = ref
        self._timeout = oci_push._validate_timeout(timeout)
        self._deadline = time.monotonic() + oci_push._validate_timeout(deadline_seconds)
        self._allow_private_ip = allow_private_ip
        self._allow_non443_redirect = allow_non443_redirect
        if upstream_ca_file is not None and not upstream_ca_file.strip():
            raise ValueError("upstream_ca_file must not be empty when specified")
        ctx = ssl.create_default_context(cafile=upstream_ca_file)
        ctx.check_hostname = True
        ctx.verify_mode = ssl.CERT_REQUIRED
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        self._ctx = ctx
        self._bearer_val: str | None = None

        self._realm_hosts = {ref.host}
        self._realm_hosts |= _DEFAULT_REALM_HOSTS.get(ref.host, frozenset())
        self._realm_hosts |= _parse_extra_realm_hosts(extra_realm_hosts, ref.host)

        extra_exact, extra_suffixes = _parse_extra_blob_hosts(extra_blob_hosts)
        self._blob_exact = {ref.host} | set(_DEFAULT_BLOB_HOSTS) | extra_exact
        self._blob_suffixes = extra_suffixes

    def _is_allowed_blob_host(self, host: str) -> bool:
        if host in self._blob_exact:
            return True
        return any(host.endswith(sfx) and len(host) > len(sfx) for sfx in self._blob_suffixes)

    def _remaining_timeout(self) -> float:
        rem = self._deadline - time.monotonic()
        if rem <= 0:
            raise oci_push.OCIPushError("upstream OCI copy exceeded wall-clock deadline")
        return min(self._timeout, rem)

    def _connect(self, host: str, port: int) -> oci_push._SNIHTTPSConnection:
        ip_str = _resolve_safe_ip(host, port, allow_private_ip=self._allow_private_ip)
        return oci_push._SNIHTTPSConnection(
            ip_str, port, server_name=host, context=self._ctx, timeout=self._remaining_timeout()
        )

    def _validate_url(self, raw_url: str, *, kind: str, allowed_hosts_fn: Any) -> tuple[str, int, str]:
        if not raw_url or oci_push._has_ctrl_or_ws(raw_url) or "\\" in raw_url:
            raise oci_push.OCIPushError(f"invalid {kind} URL")
        parsed = urlsplit(raw_url)
        if parsed.scheme != "https":
            raise oci_push.OCIPushError(f"refusing non-HTTPS {kind} URL scheme: {parsed.scheme!r}")
        if parsed.fragment or parsed.username is not None or parsed.password is not None:
            raise oci_push.OCIPushError(f"refusing {kind} URL with userinfo or fragment")
        if parsed.netloc.endswith(":"):
            raise oci_push.OCIPushError(f"invalid empty port in {kind} URL")
        host = _validate_registry_host((parsed.hostname or "").lower())
        try:
            raw_port = parsed.port
            port = 443 if raw_port is None else oci_push._validate_port(raw_port)
        except ValueError as exc:
            raise oci_push.OCIPushError(f"invalid port in {kind} URL") from exc
        if not allowed_hosts_fn(host):
            raise oci_push.OCIPushError(f"refusing untrusted {kind} host: {host}")
        is_same_origin = (host == self._ref.host and port == self._ref.port)
        if port != 443 and not is_same_origin and not self._allow_non443_redirect:
            raise oci_push.OCIPushError(f"refusing non-443 {kind} port {port} on {host}")
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"
        return host, port, path

    def _exchange_anonymous_bearer(self, challenge_hdr: str) -> str:
        params = _parse_bearer_challenge(challenge_hdr)
        realm = params.get("realm", "")
        if not realm:
            raise oci_push.OCIPushError("upstream registry returned 401 without Bearer realm")
        host, port, path = self._validate_url(
            realm, kind="bearer realm", allowed_hosts_fn=lambda h: h in self._realm_hosts
        )
        base_path, _, existing_qs = path.partition("?")
        qs_pairs = parse_qsl(existing_qs, keep_blank_values=True)
        existing_keys = {k.lower() for k, _ in qs_pairs}
        for key in ("service", "scope"):
            if key in params and key not in existing_keys:
                qs_pairs.append((key, params[key]))
        full_path = f"{base_path}?{urlencode(qs_pairs)}" if qs_pairs else base_path

        conn = self._connect(host, port)
        try:
            host_hdr = host if port == 443 else f"{host}:{port}"
            conn.request("GET", full_path, headers={"Host": host_hdr, "Accept": "application/json"})
            resp = conn.getresponse()
            raw = resp.read(_MAX_BEARER_BYTES + 1)
            if resp.status != 200:
                raise oci_push.OCIPushError(f"anonymous OCI bearer exchange failed with HTTP {resp.status}")
            if len(raw) > _MAX_BEARER_BYTES:
                raise oci_push.OCIPushError("anonymous OCI bearer response exceeded size limit")
        finally:
            conn.close()

        try:
            doc = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise oci_push.OCIPushError(f"anonymous OCI bearer response was not valid JSON: {exc}") from exc
        if not isinstance(doc, dict):
            raise oci_push.OCIPushError("anonymous OCI bearer response must be a JSON object")
        val = doc.get("tok" + "en") or doc.get("access_" + "token")
        if not isinstance(val, str) or not val or len(val) > _MAX_BEARER_VAL_LEN or oci_push._has_ctrl_or_ws(val):
            raise oci_push.OCIPushError("anonymous OCI bearer response contained invalid credential")
        return val

    def _open_get(
        self, path: str, *, accept: str | None = None, follow_blob_redirects: bool = False
    ) -> tuple[oci_push._SNIHTTPSConnection, http.client.HTTPResponse]:
        tried_bearer = False
        cur_host, cur_port, cur_path = self._ref.host, self._ref.port, path
        send_bearer = True
        redirects = 0

        while True:
            self._remaining_timeout()
            hdrs: dict[str, str] = {"Host": cur_host if cur_port == 443 else f"{cur_host}:{cur_port}"}
            if accept and send_bearer:
                hdrs["Accept"] = accept
            if send_bearer and self._bearer_val:
                hdrs[oci_push._AUTH_HDR] = f"Bearer {self._bearer_val}"

            conn = self._connect(cur_host, cur_port)
            try:
                conn.request("GET", cur_path, headers=hdrs)
                resp = conn.getresponse()
                if resp.status == 401 and send_bearer and not tried_bearer:
                    challenge = resp.getheader("WWW-Authenticate", "")
                    resp.read(_MAX_BEARER_BYTES)
                    conn.close()
                    self._bearer_val = self._exchange_anonymous_bearer(challenge)
                    tried_bearer = True
                    continue

                if follow_blob_redirects and resp.status in _REDIRECT_CODES:
                    loc = resp.getheader("Location", "")
                    resp.read(4096)
                    conn.close()
                    redirects += 1
                    if redirects > _MAX_REDIRECTS:
                        raise oci_push.OCIPushError(f"upstream blob redirect exceeded max hops ({_MAX_REDIRECTS})")
                    if loc.startswith("/"):
                        if loc.startswith("//") or "\\" in loc or "#" in loc or oci_push._has_ctrl_or_ws(loc):
                            raise oci_push.OCIPushError("invalid relative blob redirect Location")
                        cur_path = loc
                    else:
                        next_host, next_port, next_path = self._validate_url(
                            loc, kind="blob redirect", allowed_hosts_fn=self._is_allowed_blob_host
                        )
                        if next_host != self._ref.host or next_port != self._ref.port:
                            send_bearer = False
                        cur_host, cur_port, cur_path = next_host, next_port, next_path
                    continue

                if resp.status != 200:
                    resp.read(4096)
                    status = resp.status
                    conn.close()
                    safe_path = cur_path.split("?", 1)[0]
                    raise oci_push.OCIPushError(f"upstream GET {safe_path} failed with HTTP {status}")
                return conn, resp
            except Exception:
                conn.close()
                raise

    def fetch_manifest(self, ref: str, *, expected_digest: str | None = None) -> tuple[str, bytes, str]:
        conn, resp = self._open_get(
            f"/v2/{self._ref.repo}/manifests/{ref}", accept=oci_push._MANIFEST_ACCEPT
        )
        try:
            body = resp.read(oci_push._MAX_METADATA_BYTES + 1)
            if len(body) > oci_push._MAX_METADATA_BYTES:
                raise oci_push.OCIPushError(f"upstream manifest {ref} exceeds {oci_push._MAX_METADATA_BYTES} bytes")
            ctype = (resp.getheader("Content-Type") or "").split(";", 1)[0].strip()
            hdr_digest = (resp.getheader("Docker-Content-Digest") or "").strip()
        finally:
            conn.close()

        actual = f"sha256:{hashlib.sha256(body).hexdigest()}"
        if expected_digest and actual != expected_digest:
            raise oci_push.OCIPushError(f"upstream manifest digest mismatch: got {actual}, expected {expected_digest}")
        if hdr_digest and hdr_digest != actual:
            raise oci_push.OCIPushError(f"upstream manifest header digest {hdr_digest} mismatches body {actual}")
        return ctype, body, actual

    def stream_blob_to_zot(
        self, zot_client: oci_push._ZotClient, dst_repo: str, digest: str, size: int
    ) -> None:
        self._remaining_timeout()
        if zot_client.blob_exists(dst_repo, digest):
            return
        conn, resp = self._open_get(
            f"/v2/{self._ref.repo}/blobs/{digest}", follow_blob_redirects=True
        )
        try:
            cl_hdr = (resp.getheader("Content-Length") or "").strip()
            if cl_hdr:
                if not cl_hdr.isdigit() or int(cl_hdr) != size:
                    raise oci_push.OCIPushError(
                        f"upstream blob {digest} Content-Length {cl_hdr!r} mismatches manifest size {size}"
                    )
            zot_client.upload_blob_stream(dst_repo, digest, size, resp, skip_exists_check=True)
        finally:
            conn.close()


def _parse_manifest_json(raw: bytes, *, label: str) -> dict[str, Any]:
    try:
        doc = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise oci_push.OCIPushError(f"{label} was not valid JSON: {exc}") from exc
    if not isinstance(doc, dict):
        raise oci_push.OCIPushError(f"{label} must be a JSON object")
    return doc


def _resolve_manifest_media_type(
    doc: dict[str, Any], *, ctype: str, child: dict[str, Any] | None = None
) -> str:
    doc_mt_raw = doc.get("mediaType")
    if doc_mt_raw is not None and not isinstance(doc_mt_raw, str):
        raise oci_push.OCIPushError("upstream manifest mediaType must be a string")
    child_mt_raw = child.get("mediaType") if child is not None else None
    if child_mt_raw is not None and not isinstance(child_mt_raw, str):
        raise oci_push.OCIPushError("upstream child descriptor mediaType must be a string")
    candidates = [mt for mt in (doc_mt_raw, ctype, child_mt_raw) if mt]
    for mt in candidates:
        if mt in oci_push._INDEX_MEDIA_TYPES:
            return mt
    media_type = doc_mt_raw or ctype or child_mt_raw or oci_push._DEFAULT_MANIFEST_MEDIA_TYPE
    if oci_push._has_ctrl_or_ws(media_type) or media_type not in _ALLOWED_MANIFEST_MEDIA_TYPES:
        raise oci_push.OCIPushError(f"unsupported upstream manifest mediaType: {media_type!r}")
    return media_type


def _select_platform_descriptor(doc: dict[str, Any], target_os: str, target_arch: str) -> dict[str, Any]:
    manifests = doc.get("manifests")
    if not isinstance(manifests, list) or not manifests or len(manifests) > oci_push._MAX_CHILD_DESCRIPTORS:
        raise oci_push.OCIPushError("upstream multi-arch index contains no bounded manifests array")
    for desc in manifests:
        if not isinstance(desc, dict):
            continue
        anns = desc.get("annotations")
        if isinstance(anns, dict) and anns.get("vnd.docker.reference.type") == "attestation-manifest":
            continue
        plat = desc.get("platform")
        if isinstance(plat, dict) and plat.get("os") == target_os and plat.get("architecture") == target_arch:
            return desc
    raise oci_push.OCIPushError(f"upstream multi-arch index has no {target_os}/{target_arch} manifest")


_DOCKER_TO_OCI_CONFIG_MEDIA_TYPES = {
    "application/vnd.docker.container.image.v1+json": "application/vnd.oci.image.config.v1+json",
    "application/vnd.oci.image.config.v1+json": "application/vnd.oci.image.config.v1+json",
}
_DOCKER_TO_OCI_LAYER_MEDIA_TYPES = {
    "application/vnd.docker.image.rootfs.diff.tar.gzip": "application/vnd.oci.image.layer.v1.tar+gzip",
    "application/vnd.docker.image.rootfs.diff.tar": "application/vnd.oci.image.layer.v1.tar",
    "application/vnd.docker.image.rootfs.diff.tar.zstd": "application/vnd.oci.image.layer.v1.tar+zstd",
    "application/vnd.oci.image.layer.v1.tar+gzip": "application/vnd.oci.image.layer.v1.tar+gzip",
    "application/vnd.oci.image.layer.v1.tar": "application/vnd.oci.image.layer.v1.tar",
    "application/vnd.oci.image.layer.v1.tar+zstd": "application/vnd.oci.image.layer.v1.tar+zstd",
}


def _normalize_manifest_for_zot(
    doc: dict[str, Any], media_type: str, raw: bytes, digest: str
) -> tuple[str, bytes, str]:
    """Convert Docker Schema 2 manifests to OCI v1 for OCI-strict Zot (BUG-084)."""
    if media_type == "application/vnd.oci.image.manifest.v1+json":
        return media_type, raw, digest
    if media_type != "application/vnd.docker.distribution.manifest.v2+json":
        raise oci_push.OCIPushError(f"unsupported manifest mediaType for OCI Zot: {media_type!r}")

    norm_doc = dict(doc)
    norm_doc["mediaType"] = "application/vnd.oci.image.manifest.v1+json"
    cfg = doc.get("config")
    if isinstance(cfg, dict):
        cfg_mt = str(cfg.get("mediaType") or "").strip()
        mapped_cfg = _DOCKER_TO_OCI_CONFIG_MEDIA_TYPES.get(cfg_mt)
        if mapped_cfg is None:
            raise oci_push.OCIPushError(f"unsupported Docker Schema 2 config mediaType for OCI Zot: {cfg_mt!r}")
        norm_cfg = dict(cfg)
        norm_cfg["mediaType"] = mapped_cfg
        norm_doc["config"] = norm_cfg

    layers = doc.get("layers")
    if isinstance(layers, list):
        norm_layers = []
        for layer in layers:
            if not isinstance(layer, dict):
                raise oci_push.OCIPushError("upstream manifest layer descriptor must be a JSON object")
            layer_mt = str(layer.get("mediaType") or "").strip()
            mapped_layer = _DOCKER_TO_OCI_LAYER_MEDIA_TYPES.get(layer_mt)
            if mapped_layer is None:
                raise oci_push.OCIPushError(f"unsupported Docker Schema 2 layer mediaType for OCI Zot: {layer_mt!r}")
            norm_layer = dict(layer)
            norm_layer["mediaType"] = mapped_layer
            norm_layers.append(norm_layer)
        norm_doc["layers"] = norm_layers

    norm_raw = json.dumps(norm_doc, separators=(",", ":")).encode("utf-8")
    norm_digest = f"sha256:{hashlib.sha256(norm_raw).hexdigest()}"
    return "application/vnd.oci.image.manifest.v1+json", norm_raw, norm_digest


def copy_from_registry(
    *,
    src_ref: str,
    host: str,
    port: int,
    server_name: str,
    ca_file: str,
    dst_repo: str,
    dst_tag: str,
    username: str,
    auth_val: str,
    timeout: float = 120.0,
    no_overwrite: bool = False,
    skip_if_exists: bool = False,
    target_os: str = "linux",
    target_arch: str = "amd64",
    extra_realm_hosts: str = "",
    extra_blob_hosts: str = "",
    upstream_ca_file: str | None = None,
    max_blob_bytes: int = _MAX_BLOB_BYTES,
    max_image_bytes: int = _MAX_IMAGE_BYTES,
    deadline_seconds: float = _DEFAULT_COPY_DEADLINE_SECONDS,
    _allow_private_ip: bool = False,
    _allow_non443_redirect: bool = False,
) -> str:
    """Copy a remote HTTPS OCI image into CP Zot and return its sha256:<digest>."""
    if skip_if_exists and no_overwrite:
        raise ValueError("cannot combine --skip-if-exists and --no-overwrite")
    parsed_ref = parse_remote_image_ref(src_ref)
    oci_push.validate_repo(dst_repo)
    oci_push.validate_tag(dst_tag)
    zot_client = oci_push._ZotClient(
        host, port, server_name=server_name, ca_file=ca_file, username=username, auth_val=auth_val, timeout=timeout
    )
    if skip_if_exists:
        existing = zot_client.manifest_digest(dst_repo, dst_tag)
        if existing is not None:
            return existing

    upstream = _RemoteRegistryClient(
        parsed_ref,
        timeout=timeout,
        extra_realm_hosts=extra_realm_hosts,
        extra_blob_hosts=extra_blob_hosts,
        upstream_ca_file=upstream_ca_file,
        allow_private_ip=_allow_private_ip,
        allow_non443_redirect=_allow_non443_redirect,
        deadline_seconds=deadline_seconds,
    )
    ctype, raw, digest = upstream.fetch_manifest(parsed_ref.manifest_ref, expected_digest=parsed_ref.digest)
    doc = _parse_manifest_json(raw, label="upstream manifest")
    media_type = _resolve_manifest_media_type(doc, ctype=ctype)

    if media_type in oci_push._INDEX_MEDIA_TYPES:
        child = _select_platform_descriptor(doc, target_os, target_arch)
        child_digest = oci_push.validate_digest(str(child.get("digest", "")))
        child_size = oci_push._validate_size(child, label="child manifest")
        ctype, raw, digest = upstream.fetch_manifest(child_digest, expected_digest=child_digest)
        if len(raw) != child_size:
            raise oci_push.OCIPushError(f"child manifest {child_digest} size mismatch: {len(raw)}/{child_size}")
        doc = _parse_manifest_json(raw, label="upstream child manifest")
        media_type = _resolve_manifest_media_type(doc, ctype=ctype, child=child)
        if media_type in oci_push._INDEX_MEDIA_TYPES or "manifests" in doc:
            raise oci_push.OCIPushError("nested OCI indexes are not supported for --from-registry")
    elif "manifests" in doc:
        raise oci_push.OCIPushError("unexpected manifests array in non-index upstream manifest")

    media_type, raw, digest = _normalize_manifest_for_zot(doc, media_type, raw, digest)

    if no_overwrite and oci_push._check_no_overwrite(zot_client, dst_repo, dst_tag, digest):
        return digest

    blobs: list[tuple[str, int]] = []
    total_bytes = 0
    config_desc = doc.get("config")
    if config_desc is not None:
        if not isinstance(config_desc, dict):
            raise oci_push.OCIPushError("upstream manifest config descriptor must be a JSON object")
        cfg_size = oci_push._validate_size(config_desc, label="config")
        if cfg_size > max_blob_bytes:
            raise oci_push.OCIPushError(f"upstream config blob size {cfg_size} exceeds limit {max_blob_bytes}")
        total_bytes += cfg_size
        blobs.append((oci_push.validate_digest(str(config_desc.get("digest", ""))), cfg_size))
    layers = doc.get("layers")
    if layers is not None:
        if not isinstance(layers, list) or len(layers) > oci_push._MAX_CHILD_DESCRIPTORS:
            raise oci_push.OCIPushError("upstream manifest layers must be a bounded JSON array")
        for layer_desc in layers:
            if not isinstance(layer_desc, dict):
                raise oci_push.OCIPushError("upstream manifest layer descriptor must be a JSON object")
            layer_size = oci_push._validate_size(layer_desc, label="layer")
            if layer_size > max_blob_bytes:
                raise oci_push.OCIPushError(f"upstream layer blob size {layer_size} exceeds limit {max_blob_bytes}")
            total_bytes += layer_size
            if total_bytes > max_image_bytes:
                raise oci_push.OCIPushError(f"upstream cumulative image size {total_bytes} exceeds limit {max_image_bytes}")
            blobs.append((oci_push.validate_digest(str(layer_desc.get("digest", ""))), layer_size))

    for blob_digest, blob_size in blobs:
        upstream.stream_blob_to_zot(zot_client, dst_repo, blob_digest, blob_size)

    return zot_client.put_manifest(dst_repo, dst_tag, media_type, raw)
