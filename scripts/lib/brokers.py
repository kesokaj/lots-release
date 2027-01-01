#!/usr/bin/env python3
"""ADR-014 broker ES256 JWK, allowlist enrollment, and adopt bundle helpers."""

from __future__ import annotations

import base64
import binascii
import hashlib
import json
import os
import re
import stat
import sys
import urllib.parse

BROKER_ID_RE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?")
RESERVED_BROKER_DB_IDS = frozenset(
    {
        "control_plane",
        "portal",
        "postgres",
        "template0",
        "template1",
        "public",
        "portal_app",
        "portal_migrate",
        "portal_backup",
        "portal_db_admin",
        "model_gateway_app",
    }
)
EC_PUBKEY_OID_VAL = bytes.fromhex("2a8648ce3d0201")
P256_OID_VAL = bytes.fromhex("2a8648ce3d030107")
MAX_JWK_BYTES = 4096
MAX_CA_PEM_BYTES = 65536
MAX_BUNDLE_BYTES = 128 * 1024
# NIST P-256 (secp256r1 / prime256v1) curve parameters: y^2 = x^3 - 3x + b (mod p).
_P256_P = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
_P256_B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
_B64URL_32_RE = re.compile(r"^[A-Za-z0-9_-]{43}\Z")
_KID_RE = re.compile(r"^[A-Za-z0-9_.-]{1,128}\Z")
_ALLOWED_JWK_KEYS = frozenset({"kty", "crv", "use", "alg", "kid", "x", "y"})
_PEM_DASHES = "-" * 5
_PRIV_KEY_MARKER = "PRIVATE " + "KEY"


def validate_broker_id(bid: str, label: str = "broker id") -> None:
    """Validate a lowercase RFC 1123 broker ID and reject reserved DB/role names."""
    if not BROKER_ID_RE.fullmatch(bid):
        raise SystemExit(f"invalid {label}: {bid!r}")
    normalized = bid.replace("-", "_")
    if normalized.startswith("pg_"):
        raise SystemExit(f"invalid {label}: {bid!r} uses reserved pg_ prefix")
    if normalized.endswith(("_owner", "_rw")):
        raise SystemExit(f"invalid {label}: {bid!r} uses reserved _owner/_rw suffix")
    if normalized in RESERVED_BROKER_DB_IDS:
        raise SystemExit(f"invalid {label}: {bid!r} is a reserved database/role name")


def _b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def _rfc7638_p256_kid(x: str, y: str) -> str:
    canonical = json.dumps(
        {"crv": "P-256", "kty": "EC", "x": x, "y": y},
        separators=(",", ":"),
        sort_keys=True,
    ).encode("utf-8")
    return _b64url(hashlib.sha256(canonical).digest())


def _read_der_tlv(data: bytes, offset: int) -> tuple[int, bytes, int]:
    """Decode one canonical ASN.1 DER TLV element."""
    if offset >= len(data):
        raise SystemExit("invalid DER: unexpected end of input")
    tag = data[offset]
    offset += 1
    if offset >= len(data):
        raise SystemExit("invalid DER: truncated length")
    first = data[offset]
    offset += 1
    if first < 0x80:
        length = first
    else:
        num_octets = first & 0x7F
        if num_octets == 0 or num_octets > 4 or offset + num_octets > len(data):
            raise SystemExit("invalid DER: malformed length encoding")
        if data[offset] == 0:
            raise SystemExit("invalid DER: non-canonical length encoding")
        length = int.from_bytes(data[offset : offset + num_octets], "big")
        if length < 0x80:
            raise SystemExit("invalid DER: non-canonical long length")
        offset += num_octets
    end = offset + length
    if end > len(data):
        raise SystemExit("invalid DER: element exceeds buffer")
    return tag, data[offset:end], end


def _validate_p256_point(x_bytes: bytes, y_bytes: bytes) -> None:
    if len(x_bytes) != 32 or len(y_bytes) != 32:
        raise SystemExit("EC P-256 public key coordinates must be 32 bytes each")
    x = int.from_bytes(x_bytes, "big")
    y = int.from_bytes(y_bytes, "big")
    if (x == 0 and y == 0) or x >= _P256_P or y >= _P256_P:
        raise SystemExit("EC P-256 public key point is out of field bounds")
    if (y * y - (x * x * x - 3 * x + _P256_B)) % _P256_P != 0:
        raise SystemExit("EC P-256 public key point is not on the P-256 curve")


def _split_strict_pem_lines(pem_text: str, label: str) -> list[str]:
    normalized = pem_text.replace("\r\n", "\n")
    if any(ch != "\n" and (ord(ch) < 0x20 or ord(ch) > 0x7E) for ch in normalized):
        raise SystemExit(f"{label} contains disallowed control or non-ASCII characters")
    return normalized.split("\n")


def _decode_single_pem_block(pem: str, label: str) -> bytes:
    lines = [line.strip(" \t") for line in _split_strict_pem_lines(pem, label)]
    lines = [line for line in lines if line]
    begin = f"{_PEM_DASHES}BEGIN {label}{_PEM_DASHES}"
    end = f"{_PEM_DASHES}END {label}{_PEM_DASHES}"
    if len(lines) < 3 or lines[0] != begin or lines[-1] != end:
        raise SystemExit(f"expected single {label} PEM block")
    body_lines = lines[1:-1]
    if any(line.startswith(_PEM_DASHES) for line in body_lines):
        raise SystemExit(f"unexpected PEM boundary inside {label} block")
    try:
        der = base64.b64decode("".join(body_lines), validate=True)
    except (binascii.Error, ValueError) as exc:
        raise SystemExit(f"invalid base64 in {label} PEM: {exc}") from exc
    if not der:
        raise SystemExit(f"empty {label} PEM")
    return der


def pem_to_p256_jwk(pub_pem: str, kid: str = "") -> dict[str, str]:
    """Strictly parse an ECDSA P-256 SubjectPublicKeyInfo PEM into an ES256 JWK."""
    der = _decode_single_pem_block(pub_pem, "PUBLIC KEY")
    outer_tag, spki, outer_end = _read_der_tlv(der, 0)
    if outer_tag != 0x30 or outer_end != len(der):
        raise SystemExit("public key PEM is not a valid ASN.1 SubjectPublicKeyInfo SEQUENCE")

    alg_tag, alg_seq, pos = _read_der_tlv(spki, 0)
    if alg_tag != 0x30:
        raise SystemExit("public key SPKI missing AlgorithmIdentifier SEQUENCE")
    oid1_tag, oid1_val, alg_pos = _read_der_tlv(alg_seq, 0)
    oid2_tag, oid2_val, alg_end = _read_der_tlv(alg_seq, alg_pos)
    if (
        oid1_tag != 0x06
        or oid1_val != EC_PUBKEY_OID_VAL
        or oid2_tag != 0x06
        or oid2_val != P256_OID_VAL
        or alg_end != len(alg_seq)
    ):
        raise SystemExit("public key SPKI is not an ECDSA P-256 key")

    bs_tag, bs_val, spki_end = _read_der_tlv(spki, pos)
    if bs_tag != 0x03 or spki_end != len(spki):
        raise SystemExit("public key SPKI missing trailing BIT STRING")
    if len(bs_val) != 66 or bs_val[0] != 0x00 or bs_val[1] != 0x04:
        raise SystemExit("public key SPKI BIT STRING is not an uncompressed P-256 point")
    x_raw = bs_val[2:34]
    y_raw = bs_val[34:66]
    _validate_p256_point(x_raw, y_raw)

    x = _b64url(x_raw)
    y = _b64url(y_raw)
    jwk: dict[str, object] = {
        "kty": "EC",
        "crv": "P-256",
        "use": "sig",
        "alg": "ES256",
        "x": x,
        "y": y,
    }
    if kid:
        jwk["kid"] = kid
    return validate_public_p256_jwk(jwk)


def _validate_b64url_coord(val: object, field: str) -> tuple[str, bytes]:
    if not isinstance(val, str) or not _B64URL_32_RE.fullmatch(val):
        raise SystemExit(f"JWK coordinate {field!r} must be a 32-byte unpadded base64url string")
    try:
        raw = base64.urlsafe_b64decode(val + "=")
    except (binascii.Error, ValueError) as exc:
        raise SystemExit(f"JWK coordinate {field!r} has invalid base64url: {exc}") from exc
    if len(raw) != 32 or _b64url(raw) != val:
        raise SystemExit(f"JWK coordinate {field!r} must decode to canonical 32 bytes")
    return val, raw


def validate_public_p256_jwk(jwk: object) -> dict[str, str]:
    """Validate and canonicalize a public-only ECDSA P-256 ES256 JWK."""
    if not isinstance(jwk, dict):
        raise SystemExit("public JWK must be a JSON object")
    if "d" in jwk:
        raise SystemExit("public JWK must not contain private key parameter 'd'")
    extra = sorted(set(jwk.keys()) - _ALLOWED_JWK_KEYS)
    if extra:
        raise SystemExit(f"public JWK contains unsupported fields: {', '.join(extra)}")
    if jwk.get("kty") != "EC" or jwk.get("crv") != "P-256":
        raise SystemExit("public JWK must specify kty='EC' and crv='P-256'")
    use = jwk.get("use", "sig")
    if use != "sig":
        raise SystemExit(f"public JWK use must be 'sig', got {use!r}")
    alg = jwk.get("alg", "ES256")
    if alg != "ES256":
        raise SystemExit(f"public JWK alg must be 'ES256', got {alg!r}")
    x, x_bytes = _validate_b64url_coord(jwk.get("x"), "x")
    y, y_bytes = _validate_b64url_coord(jwk.get("y"), "y")
    _validate_p256_point(x_bytes, y_bytes)
    if "kid" in jwk:
        kid = jwk["kid"]
        if not isinstance(kid, str) or not _KID_RE.fullmatch(kid):
            raise SystemExit("public JWK kid must be 1..128 safe ASCII characters")
    else:
        kid = _rfc7638_p256_kid(x, y)
    out = {
        "kty": "EC",
        "crv": "P-256",
        "use": "sig",
        "alg": "ES256",
        "kid": kid,
        "x": x,
        "y": y,
    }
    encoded = json.dumps(out, separators=(",", ":"), sort_keys=True).encode("utf-8")
    if len(encoded) > MAX_JWK_BYTES:
        raise SystemExit(f"public JWK exceeds maximum size of {MAX_JWK_BYTES} bytes")
    return out


def validate_bundle_address(raw: object) -> str:
    """Validate a bundle broker host:port address."""
    if not isinstance(raw, str):
        raise SystemExit("bundle address must be a string")
    if not raw or len(raw) > 260 or any(ord(c) <= 0x20 or ord(c) >= 0x7F for c in raw):
        raise SystemExit(f"invalid bundle address: {raw!r}")
    addr = raw
    if "://" in addr or any(ch in addr for ch in "/?#@\\"):
        raise SystemExit(f"bundle address must be host:port without scheme or path: {addr!r}")
    try:
        parsed = urllib.parse.urlsplit(f"https://{addr}")
        port = parsed.port
    except ValueError as exc:
        raise SystemExit(f"invalid bundle address {addr!r}: {exc}") from exc
    if (
        not parsed.hostname
        or parsed.hostname.endswith(".")
        or port is None
        or not (1 <= port <= 65535)
        or parsed.path
        or parsed.query
        or parsed.fragment
        or parsed.username is not None
        or parsed.password is not None
    ):
        raise SystemExit(f"invalid bundle address (expected host:port): {addr!r}")
    return addr


def validate_ca_pem(raw: object) -> str:
    """Validate one or more PEM-encoded X.509 CERTIFICATE blocks and return canonical LF PEM."""
    if not isinstance(raw, str) or not raw.strip():
        raise SystemExit("bundle caPEM must be a non-empty PEM string")
    if len(raw.encode("utf-8")) > MAX_CA_PEM_BYTES:
        raise SystemExit(f"bundle caPEM exceeds maximum size of {MAX_CA_PEM_BYTES} bytes")
    if _PRIV_KEY_MARKER in raw:
        raise SystemExit("bundle caPEM must not contain private key material")
    begin = f"{_PEM_DASHES}BEGIN CERTIFICATE{_PEM_DASHES}"
    end = f"{_PEM_DASHES}END CERTIFICATE{_PEM_DASHES}"
    canonical_blocks: list[str] = []
    in_block = False
    buf: list[str] = []
    for raw_line in _split_strict_pem_lines(raw, "bundle caPEM"):
        line = raw_line.strip(" \t")
        if not line:
            continue
        if not in_block:
            if line != begin:
                raise SystemExit("bundle caPEM must contain only CERTIFICATE PEM blocks")
            in_block = True
            buf = []
        elif line == end:
            if not buf:
                raise SystemExit("bundle caPEM contains empty CERTIFICATE block")
            try:
                der = base64.b64decode("".join(buf), validate=True)
            except (binascii.Error, ValueError) as exc:
                raise SystemExit(f"bundle caPEM contains invalid base64: {exc}") from exc
            tag, _, der_end = _read_der_tlv(der, 0)
            if tag != 0x30 or der_end != len(der):
                raise SystemExit("bundle caPEM block is not a valid DER SEQUENCE")
            b64 = base64.b64encode(der).decode("ascii")
            wrapped = "\n".join(b64[i : i + 64] for i in range(0, len(b64), 64))
            canonical_blocks.append(f"{begin}\n{wrapped}\n{end}\n")
            in_block = False
            buf = []
        else:
            if line.startswith(_PEM_DASHES):
                raise SystemExit("unexpected PEM boundary inside bundle caPEM")
            buf.append(line)
    if in_block or not canonical_blocks:
        raise SystemExit("bundle caPEM missing complete CERTIFICATE PEM block")
    return "".join(canonical_blocks)


def write_private_file(path: str, content: str, mode: int = 0o600) -> None:
    flags = (
        os.O_WRONLY
        | os.O_CREAT
        | os.O_TRUNC
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_NONBLOCK", 0)
    )
    fd = os.open(path, flags, mode)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise OSError(f"refusing to write non-regular file: {path}")
        os.fchmod(fd, mode)
        fh = os.fdopen(fd, "w", encoding="utf-8")
    except BaseException:
        os.close(fd)
        raise
    with fh:
        fh.write(content)


def cmd_pubkey_jwk(args: list[str]) -> None:
    if len(args) not in (1, 2):
        raise SystemExit("usage: brokers.py pubkey-jwk <pub_pem_file> [kid]")
    pub_path = args[0]
    kid = args[1] if len(args) == 2 else ""
    with open(pub_path, "r", encoding="utf-8") as fh:
        pub_pem = fh.read()
    print(json.dumps(pem_to_p256_jwk(pub_pem, kid), separators=(",", ":")))


def cmd_validate_jwk(args: list[str]) -> None:
    if len(args) > 1:
        raise SystemExit("usage: brokers.py validate-jwk [jwk_file|-]")
    if not args or args[0] == "-":
        raw = sys.stdin.buffer.read(MAX_JWK_BYTES + 1)
    else:
        with open(args[0], "rb") as fh:
            raw = fh.read(MAX_JWK_BYTES + 1)
    if len(raw) > MAX_JWK_BYTES:
        raise SystemExit(f"public JWK exceeds maximum size of {MAX_JWK_BYTES} bytes")
    try:
        parsed = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise SystemExit(f"invalid JWK JSON: {exc}") from exc
    canonical = validate_public_p256_jwk(parsed)
    print(json.dumps(canonical, separators=(",", ":"), sort_keys=True))


def cmd_allowlist_payload(args: list[str]) -> None:
    if len(args) not in (2, 3):
        raise SystemExit("usage: brokers.py allowlist-payload <broker_id> <pub_pem_file> [label]")
    bid, pub_path = args[0].strip(), args[1]
    label = args[2].strip() if len(args) == 3 else bid
    validate_broker_id(bid)
    with open(pub_path, "r", encoding="utf-8") as fh:
        pub_pem = fh.read()
    jwk = pem_to_p256_jwk(pub_pem)
    payload = {
        "brokerId": bid,
        "publicJwk": jwk,
        "label": label,
        "enabled": True,
    }
    print(json.dumps(payload, separators=(",", ":")))


def cmd_export_bundle(args: list[str]) -> None:
    if len(args) != 3:
        raise SystemExit("usage: brokers.py export-bundle <broker_dir> <broker_id> <out_json>")
    bdir, bid, out_path = args
    validate_broker_id(bid)
    with open(os.path.join(bdir, "address"), "r", encoding="utf-8") as fh:
        address = fh.read().strip()
    ca_pem: str | None = None
    ca_path = os.path.join(bdir, "ca.crt")
    try:
        with open(ca_path, "r", encoding="utf-8") as fh:
            ca_pem = fh.read()
    except FileNotFoundError:
        ca_pem = None
    pub_path = os.path.join(bdir, "signing.pub.pem")
    with open(pub_path, "r", encoding="utf-8") as fh:
        pub_pem = fh.read()
    jwk = pem_to_p256_jwk(pub_pem)
    bundle: dict[str, object] = {
        "id": bid,
        "name": bid,
        "address": address,
        "serverName": f"{bid}.lots.internal",
        "publicJwk": jwk,
        "atespaces": ["global", "scenario", "lab", "demo1", "demo2", "burst"],
    }
    if ca_pem is not None:
        bundle["caPEM"] = ca_pem
    write_private_file(out_path, json.dumps(bundle, indent=2) + "\n", 0o600)


def cmd_import_bundle(args: list[str]) -> None:
    if len(args) != 2:
        raise SystemExit("usage: brokers.py import-bundle <bundle_json> <brokers_dir>")
    bundle_path, brokers_dir = args
    fd = os.open(bundle_path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise SystemExit(f"broker bundle must be a regular file: {bundle_path}")
        fh = os.fdopen(fd, "rb")
    except BaseException:
        os.close(fd)
        raise
    with fh:
        raw_bytes = fh.read(MAX_BUNDLE_BYTES + 1)
    if len(raw_bytes) > MAX_BUNDLE_BYTES:
        raise SystemExit(f"broker bundle exceeds maximum size of {MAX_BUNDLE_BYTES} bytes")
    try:
        bundle = json.loads(raw_bytes.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise SystemExit(f"invalid broker bundle JSON: {exc}") from exc
    if not isinstance(bundle, dict):
        raise SystemExit("broker bundle must be a JSON object")
    raw_id = bundle.get("id")
    if not isinstance(raw_id, str):
        raise SystemExit("broker id in bundle must be a string")
    bid = raw_id.strip()
    validate_broker_id(bid, "broker id in bundle")
    base = os.path.realpath(brokers_dir)
    bdir = os.path.realpath(os.path.join(base, bid))
    if os.path.commonpath([base, bdir]) != base or bdir == base:
        raise SystemExit(f"broker id escapes brokers dir: {bid!r}")
    jwk = validate_public_p256_jwk(bundle.get("publicJwk"))
    address = validate_bundle_address(bundle.get("address"))
    raw_ca_pem = bundle.get("caPEM")
    ca_pem = validate_ca_pem(raw_ca_pem) if raw_ca_pem is not None else None
    os.makedirs(bdir, mode=0o700, exist_ok=True)
    os.chmod(bdir, 0o700)
    write_private_file(os.path.join(bdir, "address"), address + "\n", 0o644)
    if ca_pem is not None:
        write_private_file(os.path.join(bdir, "ca.crt"), ca_pem, 0o644)
    write_private_file(
        os.path.join(bdir, "public.jwk.json"),
        json.dumps(jwk, separators=(",", ":"), sort_keys=True) + "\n",
        0o600,
    )
    print(bid)


def main(argv: list[str]) -> None:
    if len(argv) < 2:
        raise SystemExit(
            "usage: brokers.py <pubkey-jwk|validate-jwk|allowlist-payload|export-bundle|import-bundle> ..."
        )
    dispatch = {
        "pubkey-jwk": cmd_pubkey_jwk,
        "validate-jwk": cmd_validate_jwk,
        "allowlist-payload": cmd_allowlist_payload,
        "export-bundle": cmd_export_bundle,
        "import-bundle": cmd_import_bundle,
    }
    cmd = argv[1]
    fn = dispatch.get(cmd)
    if fn is None:
        raise SystemExit(f"unknown brokers.py subcommand: {cmd}")
    fn(argv[2:])


if __name__ == "__main__":
    main(sys.argv)
