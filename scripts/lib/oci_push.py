"""Stdlib-only OCI Distribution v2 pusher for in-cluster CP Zot over port-forward.

Pushes an OCI layout tarball (``docker buildx build --output type=oci,dest=...``)
or legacy ``docker save`` archive into in-cluster CP Zot over a local
``kubectl port-forward`` tunnel using strict TLS verification against the CP
ClusterTrustBundle CA and ``server_hostname`` (``zot.lots-cp.svc.cluster.local``).
Zero host Docker daemon config edits, zero insecure TLS skips, zero external tools.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import http.client
import json
import math
import os
from pathlib import PurePosixPath
import re
import socket
import ssl
import stat
import sys
import tarfile
from typing import Any, IO, Sequence
from urllib.parse import parse_qsl, quote, unquote, urlsplit

_REPO_RE = re.compile(r"\A[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*\Z")
_TAG_RE = re.compile(r"\A[A-Za-z0-9_][A-Za-z0-9._-]{0,127}\Z")
_DIGEST_RE = re.compile(r"\Asha256:[0-9a-f]{64}\Z")
_CHUNK_SIZE = 1024 * 1024
_MAX_METADATA_BYTES = 4 * 1024 * 1024
_MAX_INDEX_DEPTH = 2
_MAX_MANIFESTS = 32
_MAX_CHILD_DESCRIPTORS = 256

_INDEX_MEDIA_TYPES = frozenset({
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
})
_DEFAULT_MANIFEST_MEDIA_TYPE = "application/vnd.oci.image.manifest.v1+json"
_OCI_CONFIG_MEDIA_TYPE = "application/vnd.oci.image.config.v1+json"
_MANIFEST_ACCEPT = ", ".join((
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.docker.distribution.manifest.v2+json",
))
_AUTH_HDR = "Auth" "orization"


class OCIPushError(RuntimeError):
    """Raised when pushing an OCI tarball to a registry fails."""


def validate_repo(repo: str) -> str:
    if not isinstance(repo, str) or not repo or not _REPO_RE.fullmatch(repo):
        raise ValueError(f"invalid OCI repository name: {repo!r}")
    return repo


def validate_tag(tag: str) -> str:
    if not isinstance(tag, str) or not tag or not _TAG_RE.fullmatch(tag):
        raise ValueError(f"invalid OCI tag: {tag!r}")
    return tag


def validate_digest(digest: str) -> str:
    if not isinstance(digest, str) or not digest or not _DIGEST_RE.fullmatch(digest):
        raise ValueError(f"invalid sha256 digest: {digest!r}")
    return digest


def _validate_port(port: int) -> int:
    if isinstance(port, bool) or not isinstance(port, int) or not (1 <= port <= 65535):
        raise ValueError(f"invalid port: {port!r}")
    return port


def _validate_timeout(timeout: float) -> float:
    if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not math.isfinite(timeout) or timeout <= 0:
        raise ValueError(f"invalid timeout: {timeout!r}")
    return float(timeout)


def _validate_size(desc: dict[str, Any], *, label: str) -> int:
    raw = desc.get("size")
    if isinstance(raw, bool) or not isinstance(raw, int) or raw < 0:
        raise OCIPushError(f"invalid {label} size: {raw!r}")
    return raw


def _has_ctrl_or_ws(val: str) -> bool:
    return any(ord(ch) <= 0x20 or ord(ch) >= 0x7F for ch in val)


def _normalize_member_name(name: str, *, allow_dot: bool = False) -> str:
    if not isinstance(name, str) or not name:
        raise OCIPushError("empty tar member name")
    if "\x00" in name or "\\" in name or name.startswith("/") or ".." in name.split("/"):
        raise OCIPushError(f"unsafe tar member path: {name!r}")
    s = name
    while s.startswith("./"):
        s = s[2:]
    if allow_dot:
        s = s.rstrip("/")
        if s in ("", "."):
            return ""
    if not s or s.startswith("/") or s.endswith("/"):
        raise OCIPushError(f"unsafe tar member path: {name!r}")
    parts = PurePosixPath(s).parts
    if not parts or any(part in ("", ".", "..", "/") for part in parts):
        raise OCIPushError(f"unsafe tar member path: {name!r}")
    return "/".join(parts)


class _SNIHTTPSConnection(http.client.HTTPSConnection):
    """HTTPSConnection dialing (host, port) while verifying TLS for server_name."""

    def __init__(
        self, host: str, port: int, *, server_name: str, context: ssl.SSLContext, timeout: float = 120.0
    ) -> None:
        super().__init__(host, port=port, timeout=timeout, context=context)
        self._server_name = server_name

    def connect(self) -> None:
        sock = socket.create_connection((self.host, self.port), self.timeout, self.source_address)
        try:
            self.sock = self._context.wrap_socket(sock, server_hostname=self._server_name)
        except Exception:
            sock.close()
            raise


class _ZotClient:
    """Minimal OCI Distribution v2 client using verified TLS + Basic auth."""

    def __init__(
        self, host: str, port: int, *, server_name: str, ca_file: str, username: str, auth_val: str, timeout: float = 120.0
    ) -> None:
        if not host or not host.strip() or _has_ctrl_or_ws(host):
            raise ValueError("host must be non-empty")
        port = _validate_port(port)
        timeout = _validate_timeout(timeout)
        if not server_name or not server_name.strip() or _has_ctrl_or_ws(server_name):
            raise ValueError("server_name must be non-empty")
        if not ca_file or not ca_file.strip():
            raise ValueError("ca_file must be a non-empty path")
        if not username or not username.strip() or ":" in username or _has_ctrl_or_ws(username):
            raise ValueError("username must be non-empty without ':' or whitespace")
        if not auth_val or any(ch in auth_val for ch in ("\r", "\n", "\x00")):
            raise ValueError("credential must be non-empty without control characters")

        ctx = ssl.create_default_context(cafile=ca_file)
        ctx.check_hostname = True
        ctx.verify_mode = ssl.CERT_REQUIRED
        # Enforce TLS 1.3 wherever supported (Linux / Homebrew OpenSSL); Apple CLT
        # /usr/bin/python3 links LibreSSL 2.8.3 (HAS_TLSv1_3=False), where TLSv1_3 raises ValueError.
        ctx.minimum_version = ssl.TLSVersion.TLSv1_3 if getattr(ssl, "HAS_TLSv1_3", False) else ssl.TLSVersion.TLSv1_2
        self._host, self._port, self._server_name, self._timeout = host, port, server_name, timeout
        self._host_header = f"{server_name}:5000"
        self._ctx = ctx
        cred = base64.b64encode(f"{username}:{auth_val}".encode("utf-8")).decode("ascii")
        self._auth_header = f"Basic {cred}"

    def _connect(self) -> _SNIHTTPSConnection:
        return _SNIHTTPSConnection(
            self._host, self._port, server_name=self._server_name, context=self._ctx, timeout=self._timeout
        )

    def _headers(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        hdrs = {"Host": self._host_header, _AUTH_HDR: self._auth_header}
        if extra:
            hdrs.update(extra)
        return hdrs

    def _resolve_upload_path(self, repo: str, location: str) -> str:
        if not location:
            raise OCIPushError("registry omitted Location header on blob upload start")
        if _has_ctrl_or_ws(location) or "\\" in location or location.startswith("//") or "#" in location or ";" in location or "%25" in location.lower():
            raise OCIPushError("invalid upload Location header")
        parsed = urlsplit(location)
        if parsed.fragment or parsed.username is not None or parsed.password is not None:
            raise OCIPushError("refusing upload Location with userinfo or fragment")
        if location.startswith("/"):
            if parsed.scheme or parsed.netloc:
                raise OCIPushError("invalid relative upload Location")
            path = parsed.path
        else:
            allowed_hosts = {self._server_name.lower(), self._host.lower()}
            try:
                loc_port = parsed.port
            except ValueError as exc:
                raise OCIPushError("invalid port in upload Location") from exc
            if parsed.scheme != "https" or (parsed.hostname or "").lower() not in allowed_hosts or loc_port not in (None, self._port, 5000):
                raise OCIPushError(f"refusing cross-origin upload Location: {parsed.scheme}://{parsed.hostname}")
            path = parsed.path
        decoded = unquote(path)
        if any(bad in decoded for bad in ("\x00", "\\", "//")) or "//" in path or ".." in path.split("/") or ".." in decoded.split("/") or ".." in PurePosixPath(path).parts:
            raise OCIPushError("refusing upload Location with path traversal")
        expected_prefix = f"/v2/{repo}/blobs/uploads/"
        if not path.startswith(expected_prefix) or len(path) <= len(expected_prefix):
            raise OCIPushError(f"refusing upload Location outside {expected_prefix}")
        if any(k.lower() == "digest" for k, _ in parse_qsl(parsed.query, keep_blank_values=True)):
            raise OCIPushError("refusing upload Location with pre-existing digest query parameter")
        return f"{path}?{parsed.query}" if parsed.query else path

    def manifest_digest(self, repo: str, tag: str) -> str | None:
        conn = self._connect()
        try:
            conn.request("HEAD", f"/v2/{repo}/manifests/{tag}", headers=self._headers({"Accept": _MANIFEST_ACCEPT}))
            resp = conn.getresponse()
            resp.read()
            if resp.status == 404:
                return None
            if resp.status != 200:
                raise OCIPushError(f"HEAD manifest {repo}:{tag} failed with HTTP {resp.status}")
            hdr_digest = (resp.getheader("Docker-Content-Digest") or "").strip()
            try:
                return validate_digest(hdr_digest)
            except ValueError as exc:
                raise OCIPushError(f"HEAD manifest {repo}:{tag} returned invalid digest") from exc
        finally:
            conn.close()

    def blob_exists(self, repo: str, digest: str) -> bool:
        conn = self._connect()
        try:
            conn.request("HEAD", f"/v2/{repo}/blobs/{digest}", headers=self._headers())
            resp = conn.getresponse()
            resp.read()
            if resp.status == 200:
                return True
            if resp.status == 404:
                return False
            raise OCIPushError(f"HEAD blob {digest} failed with HTTP {resp.status}")
        finally:
            conn.close()

    def upload_blob_stream(
        self, repo: str, digest: str, size: int, stream: IO[bytes], *, skip_exists_check: bool = False
    ) -> None:
        if isinstance(size, bool) or not isinstance(size, int) or size < 0:
            raise OCIPushError(f"invalid blob upload size: {size!r}")
        if not skip_exists_check and self.blob_exists(repo, digest):
            return
        conn = self._connect()
        try:
            conn.request("POST", f"/v2/{repo}/blobs/uploads/", headers=self._headers({"Content-Length": "0"}))
            resp = conn.getresponse()
            resp.read()
            if resp.status != 202:
                raise OCIPushError(f"POST blob upload start failed with HTTP {resp.status}")
            upload_path = self._resolve_upload_path(repo, resp.getheader("Location", ""))
        finally:
            conn.close()

        sep = "&" if "?" in upload_path else "?"
        put_path = f"{upload_path}{sep}digest={quote(digest, safe=':')}"
        conn = self._connect()
        try:
            conn.putrequest("PUT", put_path, skip_host=True)
            for key, val in self._headers({"Content-Type": "application/octet-stream", "Content-Length": str(size)}).items():
                conn.putheader(key, val)
            conn.endheaders()
            hasher, sent = hashlib.sha256(), 0
            while True:
                chunk = stream.read(_CHUNK_SIZE)
                if not chunk:
                    break
                sent += len(chunk)
                if sent > size:
                    raise OCIPushError(f"blob stream exceeded declared size {size} for {digest}")
                hasher.update(chunk)
                conn.send(chunk)
            actual = f"sha256:{hasher.hexdigest()}"
            if sent != size or actual != digest:
                raise OCIPushError(f"blob integrity mismatch for {digest}: sent {sent}/{size} bytes, got {actual}")
            resp = conn.getresponse()
            resp.read()
        finally:
            conn.close()
        if resp.status not in (200, 201, 202):
            raise OCIPushError(f"PUT blob {digest} failed with HTTP {resp.status}")

    def put_manifest(self, repo: str, ref: str, media_type: str, body: bytes) -> str:
        want = f"sha256:{hashlib.sha256(body).hexdigest()}"
        conn = self._connect()
        try:
            conn.request(
                "PUT", f"/v2/{repo}/manifests/{ref}", body=body,
                headers=self._headers({"Content-Type": media_type, "Content-Length": str(len(body))}),
            )
            resp = conn.getresponse()
            resp.read()
            if resp.status not in (200, 201):
                raise OCIPushError(f"PUT manifest {ref} failed with HTTP {resp.status}")
            hdr_digest = (resp.getheader("Docker-Content-Digest") or "").strip()
            if hdr_digest and hdr_digest != want:
                raise OCIPushError(f"registry returned manifest digest {hdr_digest}, expected {want}")
            return want
        finally:
            conn.close()


def _tar_member_map(tf: tarfile.TarFile) -> dict[str, tarfile.TarInfo]:
    members: dict[str, tarfile.TarInfo] = {}
    dirs: set[str] = set()
    for info in tf.getmembers():
        norm = _normalize_member_name(info.name, allow_dot=info.isdir())
        if info.isdir():
            if not norm:
                continue
            if norm in members:
                raise OCIPushError(f"duplicate tar entry: {norm}")
            dirs.add(norm)
            continue
        if norm in members or norm in dirs:
            raise OCIPushError(f"duplicate tar entry: {norm}")
        members[norm] = info
    return members


def _require_regular_member(members: dict[str, tarfile.TarInfo], name: str) -> tarfile.TarInfo:
    norm = _normalize_member_name(name)
    info = members.get(norm)
    if info is None:
        raise OCIPushError(f"missing tar entry: {name}")
    if not info.isreg():
        raise OCIPushError(f"tar entry is not a regular file: {norm}")
    return info


def _read_tar_member(
    tf: tarfile.TarFile, members: dict[str, tarfile.TarInfo], name: str, *, max_bytes: int = _MAX_METADATA_BYTES
) -> bytes:
    info = _require_regular_member(members, name)
    if info.size < 0 or info.size > max_bytes:
        raise OCIPushError(f"tar entry exceeds {max_bytes} byte limit: {name}")
    fh = tf.extractfile(info)
    if fh is None:
        raise OCIPushError(f"unable to read tar entry: {name}")
    with fh:
        data = fh.read(max_bytes + 1)
    if len(data) > max_bytes:
        raise OCIPushError(f"tar entry exceeds {max_bytes} byte limit: {name}")
    return data


def _hash_tar_member(tf: tarfile.TarFile, info: tarfile.TarInfo) -> tuple[str, int, bytes]:
    """Return (sha256_digest, size, first_2_bytes) by streaming a tar member."""
    if not info.isreg():
        raise OCIPushError(f"tar entry is not a regular file: {info.name}")
    fh = tf.extractfile(info)
    if fh is None:
        raise OCIPushError(f"unable to read tar entry: {info.name}")
    hasher, total, head = hashlib.sha256(), 0, b""
    with fh:
        while True:
            chunk = fh.read(_CHUNK_SIZE)
            if not chunk:
                break
            if len(head) < 2:
                head += chunk[: 2 - len(head)]
            hasher.update(chunk)
            total += len(chunk)
    return f"sha256:{hasher.hexdigest()}", total, head


def _check_no_overwrite(client: _ZotClient, repo: str, tag: str, want_digest: str) -> bool:
    """Return True if remote tag already matches want_digest, False if absent, else raise."""
    remote = client.manifest_digest(repo, tag)
    if remote is None:
        return False
    if remote == want_digest:
        return True
    raise OCIPushError(
        f"refusing to overwrite existing {repo}:{tag} (remote {remote}, local {want_digest}); "
        "bump --tag or pass --force-session-tag"
    )


def _stream_tar_blob(client: _ZotClient, tf: tarfile.TarFile, info: tarfile.TarInfo, repo: str, digest: str, size: int) -> None:
    fh = tf.extractfile(info)
    if fh is None:
        raise OCIPushError(f"unable to stream blob {digest}")
    with fh:
        client.upload_blob_stream(repo, digest, size, fh)


def _push_oci_blob(
    client: _ZotClient, tf: tarfile.TarFile, members: dict[str, tarfile.TarInfo], repo: str, desc: Any
) -> None:
    if not isinstance(desc, dict):
        raise OCIPushError("OCI blob descriptor must be a JSON object")
    digest = validate_digest(str(desc.get("digest", "")))
    expected_size = _validate_size(desc, label="blob")
    info = _require_regular_member(members, f"blobs/sha256/{digest.split(':', 1)[1]}")
    actual_digest, actual_size, _ = _hash_tar_member(tf, info)
    if actual_digest != digest or actual_size != expected_size:
        raise OCIPushError(
            f"blob {digest} failed verification before upload (got {actual_digest}, size {actual_size}/{expected_size})"
        )
    _stream_tar_blob(client, tf, info, repo, digest, actual_size)


def _push_oci_index_children(
    client: _ZotClient, tf: tarfile.TarFile, members: dict[str, tarfile.TarInfo], repo: str,
    digest: str, children: Any, *, depth: int, visited: set[str], child_budget: list[int],
) -> None:
    children = [] if children is None else children
    if not isinstance(children, list):
        raise OCIPushError(f"index {digest} manifests field must be a JSON array")
    child_budget[0] += len(children)
    if child_budget[0] > _MAX_CHILD_DESCRIPTORS:
        raise OCIPushError(f"OCI index child descriptor count exceeds limit {_MAX_CHILD_DESCRIPTORS}")
    for child in children:
        if not isinstance(child, dict):
            raise OCIPushError("OCI index child descriptor must be a JSON object")
        child_digest = validate_digest(str(child.get("digest", "")))
        if child_digest in visited:
            continue
        if f"blobs/sha256/{child_digest.split(':', 1)[1]}" in members:
            _push_oci_manifest_desc(
                client, tf, members, repo, child, child_digest,
                depth=depth + 1, visited=visited, child_budget=child_budget, no_overwrite=False,
            )


def _push_oci_manifest_desc(
    client: _ZotClient, tf: tarfile.TarFile, members: dict[str, tarfile.TarInfo], repo: str,
    desc: Any, ref: str, *, depth: int, visited: set[str], child_budget: list[int], no_overwrite: bool,
) -> str:
    if depth > _MAX_INDEX_DEPTH:
        raise OCIPushError(f"OCI index nesting exceeds max depth {_MAX_INDEX_DEPTH}")
    if not isinstance(desc, dict):
        raise OCIPushError("OCI manifest descriptor must be a JSON object")
    digest = validate_digest(str(desc.get("digest", "")))
    expected_size = _validate_size(desc, label="manifest")
    raw = _read_tar_member(tf, members, f"blobs/sha256/{digest.split(':', 1)[1]}")
    if len(raw) != expected_size or f"sha256:{hashlib.sha256(raw).hexdigest()}" != digest:
        raise OCIPushError(f"manifest blob {digest} failed SHA-256/size verification")
    if depth == 0 and no_overwrite and _check_no_overwrite(client, repo, ref, digest):
        return digest
    if len(visited) >= _MAX_MANIFESTS:
        raise OCIPushError(f"OCI manifest count exceeds limit {_MAX_MANIFESTS}")
    visited.add(digest)

    doc = json.loads(raw.decode("utf-8"))
    if not isinstance(doc, dict):
        raise OCIPushError(f"manifest {digest} is not a JSON object")
    media_type = str(desc.get("mediaType") or doc.get("mediaType") or _DEFAULT_MANIFEST_MEDIA_TYPE)
    if media_type in _INDEX_MEDIA_TYPES:
        _push_oci_index_children(
            client, tf, members, repo, digest, doc.get("manifests"),
            depth=depth, visited=visited, child_budget=child_budget,
        )
        return client.put_manifest(repo, ref, media_type, raw)

    config_desc = doc.get("config")
    if config_desc is not None:
        _push_oci_blob(client, tf, members, repo, config_desc)
    layers = doc.get("layers")
    if layers is not None:
        if not isinstance(layers, list) or len(layers) > _MAX_CHILD_DESCRIPTORS:
            raise OCIPushError("OCI manifest layers must be a bounded JSON array")
        for layer_desc in layers:
            _push_oci_blob(client, tf, members, repo, layer_desc)
    return client.put_manifest(repo, ref, media_type, raw)


def _push_oci_layout(
    client: _ZotClient, tf: tarfile.TarFile, members: dict[str, tarfile.TarInfo], repo: str, tag: str, *, no_overwrite: bool = False
) -> str:
    index_doc = json.loads(_read_tar_member(tf, members, "index.json").decode("utf-8"))
    if not isinstance(index_doc, dict):
        raise OCIPushError("OCI layout index.json must be a JSON object")
    manifests = index_doc.get("manifests")
    if not isinstance(manifests, list) or not manifests or not isinstance(manifests[0], dict):
        raise OCIPushError("OCI layout index.json contains no valid manifest descriptors")
    return _push_oci_manifest_desc(
        client, tf, members, repo, manifests[0], tag, depth=0, visited=set(), child_budget=[0], no_overwrite=no_overwrite
    )


def _push_docker_save(
    client: _ZotClient, tf: tarfile.TarFile, members: dict[str, tarfile.TarInfo], repo: str, tag: str, *, no_overwrite: bool = False
) -> str:
    entries = json.loads(_read_tar_member(tf, members, "manifest.json").decode("utf-8"))
    if not isinstance(entries, list) or not entries or not isinstance(entries[0], dict):
        raise OCIPushError("docker save manifest.json contains no valid image entries")
    entry = entries[0]
    cfg_name = entry.get("Config")
    if not isinstance(cfg_name, str) or not cfg_name:
        raise OCIPushError("docker save manifest.json missing Config path")
    cfg_info = _require_regular_member(members, cfg_name)
    cfg_digest, cfg_size, _ = _hash_tar_member(tf, cfg_info)

    raw_layers = entry.get("Layers") or []
    if not isinstance(raw_layers, list) or len(raw_layers) > _MAX_CHILD_DESCRIPTORS:
        raise OCIPushError("docker save manifest.json Layers must be a bounded JSON array")
    layer_specs: list[tuple[tarfile.TarInfo, str, int, str]] = []
    for layer_name in raw_layers:
        if not isinstance(layer_name, str) or not layer_name:
            raise OCIPushError("docker save layer entry must be a non-empty string")
        l_info = _require_regular_member(members, layer_name)
        l_digest, l_size, magic = _hash_tar_member(tf, l_info)
        media_type = "application/vnd.oci.image.layer.v1.tar+gzip" if magic == b"\x1f\x8b" else "application/vnd.oci.image.layer.v1.tar"
        layer_specs.append((l_info, l_digest, l_size, media_type))

    layers = [{"mediaType": mt, "digest": d, "size": sz} for _, d, sz, mt in layer_specs]
    manifest_bytes = json.dumps(
        {
            "schemaVersion": 2,
            "mediaType": _DEFAULT_MANIFEST_MEDIA_TYPE,
            "config": {"mediaType": _OCI_CONFIG_MEDIA_TYPE, "digest": cfg_digest, "size": cfg_size},
            "layers": layers,
        },
        separators=(",", ":"),
    ).encode("utf-8")
    manifest_digest = f"sha256:{hashlib.sha256(manifest_bytes).hexdigest()}"
    if no_overwrite and _check_no_overwrite(client, repo, tag, manifest_digest):
        return manifest_digest

    _stream_tar_blob(client, tf, cfg_info, repo, cfg_digest, cfg_size)
    for l_info, l_digest, l_size, _ in layer_specs:
        _stream_tar_blob(client, tf, l_info, repo, l_digest, l_size)
    return client.put_manifest(repo, tag, _DEFAULT_MANIFEST_MEDIA_TYPE, manifest_bytes)


def push_tar(
    *, tar_path: str, host: str, port: int, server_name: str, ca_file: str,
    repo: str, tag: str, username: str, auth_val: str, timeout: float = 120.0,
    no_overwrite: bool = False, skip_if_exists: bool = False,
) -> str:
    """Push an OCI layout or docker-save tarball and return its sha256:<digest>."""
    if skip_if_exists and no_overwrite:
        raise ValueError("cannot combine --skip-if-exists and --no-overwrite")
    validate_repo(repo)
    validate_tag(tag)
    client = _ZotClient(
        host, port, server_name=server_name, ca_file=ca_file, username=username, auth_val=auth_val, timeout=timeout
    )
    if skip_if_exists:
        existing = client.manifest_digest(repo, tag)
        if existing is not None:
            return existing
    with tarfile.open(tar_path, "r:*") as tf:
        members = _tar_member_map(tf)
        if "index.json" in members:
            return _push_oci_layout(client, tf, members, repo, tag, no_overwrite=no_overwrite)
        if "manifest.json" in members:
            return _push_docker_save(client, tf, members, repo, tag, no_overwrite=no_overwrite)
    raise OCIPushError(f"{tar_path} is neither an OCI layout archive (index.json) nor a docker save archive (manifest.json)")


def check_exists(
    *, host: str, port: int, server_name: str, ca_file: str,
    repo: str, tag: str, username: str, auth_val: str, timeout: float = 120.0,
) -> str | None:
    """Return sha256:<digest> if repo:tag already exists in Zot, else None."""
    validate_repo(repo)
    validate_tag(tag)
    client = _ZotClient(
        host, port, server_name=server_name, ca_file=ca_file, username=username, auth_val=auth_val, timeout=timeout
    )
    return client.manifest_digest(repo, tag)


def _read_cred_file(cred_file: str) -> str:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = os.open(cred_file, flags)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise OCIPushError(f"credential file must be a regular file: {cred_file}")
        if st.st_size > 65536:
            raise OCIPushError(f"credential file exceeds 64 KiB: {cred_file}")
        with os.fdopen(fd, "r", encoding="utf-8") as fh:
            fd = -1
            auth_val = fh.read(65537).strip()
    finally:
        if fd >= 0:
            os.close(fd)
    if not auth_val or len(auth_val) > 65536:
        raise OCIPushError(f"credential file is empty or invalid: {cred_file}")
    return auth_val


def main(argv: Sequence[str] | None = None, *, stdout: IO[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Push or mirror an OCI image to CP Zot over verified TLS.")
    src_group = parser.add_mutually_exclusive_group(required=True)
    src_group.add_argument("--tar", help="Path to OCI layout or docker-save tarball")
    src_group.add_argument("--from-registry", help="Upstream HTTPS OCI image ref (e.g. ghcr.io/kesokaj/lots-release/session-base:v9@sha256:...)")
    src_group.add_argument("--check-exists", action="store_true", help="Exit 0 with digest if repo:tag exists in Zot, or exit 2 if absent")
    parser.add_argument("--host", default="127.0.0.1", help="Local port-forward host")
    parser.add_argument("--port", required=True, type=int, help="Local port-forward port")
    parser.add_argument("--server-name", default="zot.lots-cp.svc.cluster.local", help="TLS SNI / cert hostname")
    parser.add_argument("--ca-file", required=True, help="PEM CA bundle from ClusterTrustBundle")
    parser.add_argument("--repo", required=True, help="Target Zot repository (e.g. golden/session-base)")
    parser.add_argument("--tag", required=True, help="Target tag (e.g. v9)")
    parser.add_argument("--username", default="portal", help="Zot Basic auth username")
    parser.add_argument("--cred-file", required=True, help="File containing Zot Basic auth credential")
    parser.add_argument("--timeout", type=float, default=120.0, help="HTTP socket timeout in seconds")
    parser.add_argument("--no-overwrite", action="store_true", help="Fail closed if tag exists with a different digest")
    parser.add_argument("--skip-if-exists", action="store_true", help="Return existing digest and exit 0 if repo:tag is already present in Zot")
    parser.add_argument("--platform", default="linux/amd64", help="Target os/arch when resolving multi-arch index with --from-registry")
    parser.add_argument("--upstream-ca-file", default=None, help="Optional PEM CA bundle for verifying upstream --from-registry HTTPS TLS")
    parser.add_argument("--allowed-realm-hosts", default="", help="Optional extra comma-separated OCI_ALLOWED_REALM_HOSTS")
    parser.add_argument("--allowed-blob-redirect-hosts", default="", help="Optional extra comma-separated OCI_ALLOWED_BLOB_REDIRECT_HOSTS")
    args = parser.parse_args(argv)

    if args.skip_if_exists and args.no_overwrite:
        raise ValueError("cannot combine --skip-if-exists and --no-overwrite")
    if args.check_exists and (
        args.skip_if_exists or args.no_overwrite or args.upstream_ca_file is not None
        or args.allowed_realm_hosts or args.allowed_blob_redirect_hosts
    ):
        raise ValueError("--check-exists cannot be combined with push or --from-registry flags")
    if args.tar and (
        args.upstream_ca_file is not None or args.allowed_realm_hosts or args.allowed_blob_redirect_hosts
    ):
        raise ValueError("--upstream-ca-file and --allowed-*-hosts require --from-registry")
    if args.upstream_ca_file is not None and not args.upstream_ca_file.strip():
        raise ValueError("--upstream-ca-file must not be empty")

    auth_val = _read_cred_file(args.cred_file)
    out = stdout if stdout is not None else sys.stdout

    if args.check_exists:
        existing = check_exists(
            host=args.host, port=args.port, server_name=args.server_name, ca_file=args.ca_file,
            repo=args.repo, tag=args.tag, username=args.username, auth_val=auth_val, timeout=args.timeout,
        )
        if existing is None:
            return 2
        out.write(existing + "\n")
        return 0

    if args.from_registry:
        import oci_remote
        if "/" not in args.platform:
            raise ValueError(f"invalid --platform {args.platform!r}: expected os/arch")
        target_os, target_arch = args.platform.split("/", 1)
        if not target_os or not target_arch or "/" in target_arch:
            raise ValueError(f"invalid --platform {args.platform!r}: expected os/arch")
        digest = oci_remote.copy_from_registry(
            src_ref=args.from_registry, host=args.host, port=args.port, server_name=args.server_name,
            ca_file=args.ca_file, dst_repo=args.repo, dst_tag=args.tag, username=args.username, auth_val=auth_val,
            timeout=args.timeout, no_overwrite=args.no_overwrite, skip_if_exists=args.skip_if_exists,
            target_os=target_os, target_arch=target_arch,
            extra_realm_hosts=args.allowed_realm_hosts, extra_blob_hosts=args.allowed_blob_redirect_hosts,
            upstream_ca_file=args.upstream_ca_file,
        )
        out.write(digest + "\n")
        return 0

    digest = push_tar(
        tar_path=args.tar, host=args.host, port=args.port, server_name=args.server_name, ca_file=args.ca_file,
        repo=args.repo, tag=args.tag, username=args.username, auth_val=auth_val,
        timeout=args.timeout, no_overwrite=args.no_overwrite, skip_if_exists=args.skip_if_exists,
    )
    out.write(digest + "\n")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OCIPushError, ValueError, ssl.SSLError, OSError, tarfile.TarError, http.client.HTTPException, KeyError, TypeError) as exc:
        sys.stderr.write(f"error: {exc}\n")
        raise SystemExit(1)
