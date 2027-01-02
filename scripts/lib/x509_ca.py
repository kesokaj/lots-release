"""Stdlib-only ASN.1 DER verifier for Lots internal Zot CA extensions.

Avoids OpenSSL vs. macOS LibreSSL CLI differences (LibreSSL 3.3.6 lacks
`openssl x509 -ext`) and avoids brittle substring greps over `-text` output.

CLI usage:
  python3 scripts/lib/x509_ca.py <ca.crt> <permitted-constraint> [<permitted-constraint> ...]
Exits 0 only when the single PEM certificate is a critical CA:TRUE, pathlen:0
certificate with critical keyUsage (keyCertSign, cRLSign) and critical
nameConstraints containing exclusively the exact permitted dNSName and URI
(`URI:<value>`) constraint set (no excludedSubtrees, no other GeneralName
types).
"""

from __future__ import annotations

import base64
import binascii
import ssl
import sys
from typing import Sequence

OID_KEY_USAGE = b"\x55\x1d\x0f"  # 2.5.29.15
OID_BASIC_CONSTRAINTS = b"\x55\x1d\x13"  # 2.5.29.19
OID_NAME_CONSTRAINTS = b"\x55\x1d\x1e"  # 2.5.29.30


class _DERError(ValueError):
    """Raised when a certificate fails strict DER or extension parsing."""


def _read_tlv(buf: bytes, pos: int) -> tuple[int, bytes, int]:
    if pos + 2 > len(buf):
        raise _DERError("truncated TLV header")
    tag = buf[pos]
    if (tag & 0x1F) == 0x1F:
        raise _DERError("unsupported high-tag-number form")
    first = buf[pos + 1]
    pos += 2
    if first < 0x80:
        length = first
    elif first == 0x80:
        raise _DERError("indefinite DER length")
    else:
        nbytes = first & 0x7F
        if nbytes > 4 or pos + nbytes > len(buf):
            raise _DERError("invalid DER length")
        len_bytes = buf[pos : pos + nbytes]
        if len_bytes[0] == 0:
            raise _DERError("non-minimal DER length")
        length = int.from_bytes(len_bytes, "big")
        if length < 0x80:
            raise _DERError("non-minimal DER length")
        pos += nbytes
    end = pos + length
    if end > len(buf):
        raise _DERError("truncated TLV value")
    return tag, buf[pos:end], end


def _read_children(buf: bytes) -> list[tuple[int, bytes]]:
    out: list[tuple[int, bytes]] = []
    pos = 0
    while pos < len(buf):
        tag, val, pos = _read_tlv(buf, pos)
        out.append((tag, val))
    return out


def _read_single(buf: bytes, want_tag: int) -> bytes:
    tag, val, end = _read_tlv(buf, 0)
    if tag != want_tag or end != len(buf):
        raise _DERError(f"expected single tag 0x{want_tag:02x}")
    return val


def _parse_single_pem_cert(pem_text: str) -> bytes:
    lines = [ln.strip() for ln in pem_text.splitlines() if ln.strip()]
    if lines.count(ssl.PEM_HEADER) != 1 or lines.count(ssl.PEM_FOOTER) != 1:
        raise _DERError("expected exactly one PEM CERTIFICATE block")
    if lines[0] != ssl.PEM_HEADER or lines[-1] != ssl.PEM_FOOTER or len(lines) < 3:
        raise _DERError("unexpected data outside PEM CERTIFICATE block")
    try:
        return base64.b64decode("".join(lines[1:-1]), validate=True)
    except (binascii.Error, ValueError) as exc:
        raise _DERError("invalid PEM base64") from exc


def _extract_extensions(der: bytes) -> dict[bytes, tuple[bool, bytes]]:
    cert_fields = _read_children(_read_single(der, 0x30))
    if len(cert_fields) != 3 or cert_fields[0][0] != 0x30:
        raise _DERError("invalid Certificate SEQUENCE")
    tbs_fields = _read_children(cert_fields[0][1])
    if not tbs_fields or tbs_fields[0] != (0xA0, b"\x02\x01\x02"):
        raise _DERError("certificate is not X.509v3")
    ext_wrappers = [val for tag, val in tbs_fields if tag == 0xA3]
    if len(ext_wrappers) != 1:
        raise _DERError("missing or duplicate X.509v3 extensions")
    exts: dict[bytes, tuple[bool, bytes]] = {}
    for tag, raw_ext in _read_children(_read_single(ext_wrappers[0], 0x30)):
        if tag != 0x30:
            raise _DERError("invalid Extension entry")
        parts = _read_children(raw_ext)
        if len(parts) == 2:
            (oid_t, oid), (val_t, val) = parts
            critical = False
        elif len(parts) == 3:
            (oid_t, oid), (crit_t, crit_v), (val_t, val) = parts
            if crit_t != 0x01 or crit_v not in (b"\x00", b"\xff"):
                raise _DERError("invalid Extension critical flag")
            critical = crit_v == b"\xff"
        else:
            raise _DERError("invalid Extension field count")
        if oid_t != 0x06 or val_t != 0x04 or oid in exts:
            raise _DERError("invalid or duplicate Extension OID")
        exts[oid] = (critical, val)
    return exts


def _valid_basic_constraints(ext: tuple[bool, bytes] | None) -> bool:
    if ext is None or not ext[0]:
        return False
    parts = _read_children(_read_single(ext[1], 0x30))
    return parts == [(0x01, b"\xff"), (0x02, b"\x00")]


def _valid_key_usage(ext: tuple[bool, bytes] | None) -> bool:
    if ext is None or not ext[0]:
        return False
    bits = _read_single(ext[1], 0x03)
    if len(bits) < 2 or bits[0] > 7:
        return False
    unused = bits[0]
    if unused and (bits[-1] & ((1 << unused) - 1)) != 0:
        return False
    if len(bits) > 2 and bits[-1] == 0:
        return False
    if len(bits) == 2 and unused > 1:
        return False
    # Bit 5 (0x04) = keyCertSign, bit 6 (0x02) = cRLSign.
    return (bits[1] & 0x06) == 0x06


def _parse_expected_constraints(expected_constraints: Sequence[str]) -> list[tuple[int, str]] | None:
    parsed: list[tuple[int, str]] = []
    for entry in expected_constraints:
        if entry.startswith("URI:"):
            val = entry[4:]
            if not val or val.startswith("URI:") or not val.isascii() or any(ord(ch) <= 0x20 or ord(ch) == 0x7F for ch in val):
                return None
            parsed.append((0x86, val))
        else:
            if not entry or ":" in entry or not entry.isascii() or any(ord(ch) <= 0x20 or ord(ch) == 0x7F for ch in entry):
                return None
            parsed.append((0x82, entry))
    if len(parsed) != len(set(parsed)):
        return None
    return parsed


def _valid_name_constraints(
    ext: tuple[bool, bytes] | None, expected_constraints: Sequence[str]
) -> bool:
    if ext is None or not ext[0] or not expected_constraints:
        return False
    expected_pairs = _parse_expected_constraints(expected_constraints)
    if expected_pairs is None:
        return False
    nc_parts = _read_children(_read_single(ext[1], 0x30))
    if len(nc_parts) != 1 or nc_parts[0][0] != 0xA0:
        return False
    permitted: list[tuple[int, str]] = []
    for tag, subtree_raw in _read_children(nc_parts[0][1]):
        if tag != 0x30:
            return False
        st_parts = _read_children(subtree_raw)
        if len(st_parts) != 1 or st_parts[0][0] not in (0x82, 0x86):
            return False
        try:
            raw_val = st_parts[0][1].decode("ascii")
        except UnicodeDecodeError:
            return False
        if not raw_val:
            return False
        permitted.append((st_parts[0][0], raw_val))
    if len(permitted) != len(set(permitted)):
        return False
    return sorted(permitted) == sorted(expected_pairs)


def check_ca_pem(pem_text: str, expected_constraints: Sequence[str]) -> bool:
    """Return True iff pem_text is a constrained CA matching expected_constraints."""
    try:
        exts = _extract_extensions(_parse_single_pem_cert(pem_text))
        return (
            _valid_basic_constraints(exts.get(OID_BASIC_CONSTRAINTS))
            and _valid_key_usage(exts.get(OID_KEY_USAGE))
            and _valid_name_constraints(exts.get(OID_NAME_CONSTRAINTS), expected_constraints)
        )
    except _DERError:
        return False


def check_ca_file(path: str, expected_constraints: Sequence[str]) -> bool:
    """Read a PEM certificate file and verify its CA extensions."""
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return check_ca_pem(fh.read(), expected_constraints)
    except (OSError, UnicodeDecodeError):
        return False


def main(argv: Sequence[str]) -> int:
    if len(argv) < 3:
        print("usage: x509_ca.py <ca.crt> <permitted-constraint> [...]", file=sys.stderr)
        return 2
    return 0 if check_ca_file(argv[1], argv[2:]) else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
