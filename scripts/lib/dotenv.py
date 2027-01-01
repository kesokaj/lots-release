#!/usr/bin/env python3
"""Shared dotenv parser, formatter, and ingress validator for Lots scripts.

Subcommands:
  export <dotenv_file> [KEY ...]
      Parses KEY=VALUE assignments safely without executing shell code and
      writes NUL-delimited pairs (key\\0value\\0) to stdout. When KEY arguments
      are provided, emits only those keys that are present and non-empty.
  validate <domain|emails|domains|issuer-url|oci-realm-hosts|oci-blob-redirect-hosts> <raw>
      Validates and normalizes a portal DNS hostname, comma-separated email /
      domain allowlist, HTTPS OIDC issuer URL, or OCI realm / blob-redirect
      host allowlist, printing the normalized value to stdout or exiting 1.
  format-env <KEY> [KEY ...]
      Reads NUL-delimited values from stdin and writes shell-quoted KEY=VALUE
      lines to stdout for staging restricted secret env files.
"""

import re
import shlex
import sys
from urllib.parse import urlsplit

HOST_RE = re.compile(
    r"\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+\Z"
)
EMAIL_RE = re.compile(r"\A[^@\s,]+@[^@\s,]+\.[^@\s,]+\Z")
ENV_KEY_RE = re.compile(r"\A[A-Z][A-Z0-9_]*\Z")
HEX_LABEL_RE = re.compile(r"\A0[xX][0-9a-fA-F]+\Z")
MAX_ISSUER_URL_LEN = 2048
FORBIDDEN_ISSUER_CHARS = ('"', "'", "\\", "`", "?", "#")
VALIDATE_USAGE = (
    "usage: dotenv.py validate "
    "<domain|emails|domains|issuer-url|oci-realm-hosts|oci-blob-redirect-hosts> <raw>"
)
BLOCKED_WILDCARD_BLOB_BASES = frozenset(
    {
        "akamaized.net",
        "amazonaws.com",
        "amazonaws.com.cn",
        "azurecr.cn",
        "azurecr.io",
        "azurecr.us",
        "azureedge.net",
        "azurefd.net",
        "backblazeb2.com",
        "blob.core.chinacloudapi.cn",
        "blob.core.usgovcloudapi.net",
        "blob.core.windows.net",
        "cloudfront.net",
        "dfs.core.chinacloudapi.cn",
        "dfs.core.usgovcloudapi.net",
        "dfs.core.windows.net",
        "digitaloceanspaces.com",
        "docker.pkg.dev",
        "edgekey.net",
        "fastly.net",
        "github.io",
        "githubusercontent.com",
        "gitlab.io",
        "googleapis.com",
        "googleusercontent.com",
        "on.aws",
        "pkg.dev",
        "r2.cloudflarestorage.com",
        "r2.dev",
        "s3.amazonaws.com",
        "s3.dualstack.amazonaws.com",
        "storage.googleapis.com",
    }
)
BLOCKED_WILDCARD_BLOB_PATTERNS = (
    re.compile(r"\As3(?:-(?:accelerate|control))?(?:\.dualstack)?\.[a-z0-9-]+\.amazonaws\.com(?:\.cn)?\Z"),
    re.compile(r"\As3-accelerate(?:\.dualstack)?\.amazonaws\.com(?:\.cn)?\Z"),
    re.compile(r"\A[a-z0-9-]+-docker\.pkg\.dev\Z"),
    re.compile(r"\A[a-z0-9-]+\.(?:digitaloceanspaces\.com|backblazeb2\.com)\Z"),
)
BLOCKED_TWO_LABEL_PUBLIC_SUFFIXES = frozenset(
    {
        "eu.org",
        "gc.ca",
        "uk.com",
        "us.com",
        "de.com",
        "eu.com",
        "gb.com",
        "cn.com",
        "jpn.com",
        "ru.com",
    }
)
BLOCKED_CCTLD_SLDS = frozenset(
    {
        "ac", "ad", "art", "asso", "biz", "co", "com", "ed", "edu", "firm",
        "gen", "go", "gob", "gouv", "gov", "gr", "id", "in", "ind", "info",
        "int", "lg", "ltd", "me", "mil", "ne", "net", "nhs", "nom", "or",
        "org", "plc", "police", "priv", "pro", "rec", "sch", "srv", "store",
        "tm", "web",
    }
)


def _is_numeric_ipv4_part(label: str) -> bool:
    if not label:
        return False
    if label.isascii() and label.isdigit():
        return True
    return bool(HEX_LABEL_RE.fullmatch(label))


def _is_valid_dns_hostname(host: str) -> bool:
    if len(host) > 253 or not HOST_RE.fullmatch(host):
        return False
    labels = host.split(".")
    if labels[-1].isascii() and labels[-1].isdigit():
        return False
    if len(labels) <= 4 and all(_is_numeric_ipv4_part(lbl) for lbl in labels):
        return False
    return True


def _is_blocked_wildcard_blob_base(base: str) -> bool:
    if base in BLOCKED_WILDCARD_BLOB_BASES:
        return True
    if any(pat.fullmatch(base) for pat in BLOCKED_WILDCARD_BLOB_PATTERNS):
        return True
    labels = base.split(".")
    if len(labels) == 2:
        if base in BLOCKED_TWO_LABEL_PUBLIC_SUFFIXES:
            return True
        if len(labels[1]) == 2 and labels[0] in BLOCKED_CCTLD_SLDS:
            return True
    return False


def validate_oci_host_list(
    raw: str, *, allow_bindings: bool, allow_wildcards: bool, label: str
) -> str:
    """Validate comma-separated lowercase OCI host entries with no empty segments."""
    if _has_control_char(raw, allow_tab=True):
        raise SystemExit(f"invalid {label} (control characters are forbidden)")
    if not raw.strip(" \t"):
        return ""
    out: list[str] = []
    seen: set[str] = set()
    for part in raw.split(","):
        item = part.strip(" \t")
        if not item:
            raise SystemExit(f"invalid {label} (empty segment is forbidden)")
        if allow_bindings and "=" in item:
            origin, realm = item.split("=", 1)
            if "=" in realm or not _is_valid_dns_hostname(origin) or not _is_valid_dns_hostname(realm):
                raise SystemExit(f"invalid {label} binding {item!r}: expected lowercase origin=realm")
        elif allow_wildcards and item.startswith("*."):
            base = item[2:]
            if not _is_valid_dns_hostname(base):
                raise SystemExit(f"invalid {label} pattern {item!r}: expected lowercase hostname or *.domain")
            if _is_blocked_wildcard_blob_base(base):
                raise SystemExit(f"invalid {label} pattern {item!r}: overly broad wildcard base is forbidden")
        elif not _is_valid_dns_hostname(item):
            expected = (
                "lowercase hostname or origin=realm"
                if allow_bindings
                else "lowercase hostname or *.domain"
            )
            raise SystemExit(f"invalid {label} entry {item!r}: expected {expected}")
        if item not in seen:
            seen.add(item)
            out.append(item)
    return ",".join(out)


def _has_control_char(text: str, allow_tab: bool = False) -> bool:
    for ch in text:
        code = ord(ch)
        if allow_tab and code == 0x09:
            continue
        if code < 0x20 or 0x7F <= code <= 0x9F:
            return True
    return False


def validate_issuer_url(raw: str) -> str:
    """Validate an HTTPS OIDC issuer URL and normalize scheme/host case only."""
    if _has_control_char(raw, allow_tab=True):
        raise SystemExit(f"invalid OIDC issuer URL (control characters are forbidden): {raw!r}")
    val = raw.strip(" \t")
    if (
        not val
        or len(val) > MAX_ISSUER_URL_LEN
        or any(ch.isspace() for ch in val)
        or any(ch in val for ch in FORBIDDEN_ISSUER_CHARS)
    ):
        raise SystemExit(
            f"invalid OIDC issuer URL (expected https:// URL without quotes, whitespace, query, or fragment): {raw!r}"
        )
    parsed = urlsplit(val)
    if parsed.scheme != "https" or not parsed.netloc or "@" in parsed.netloc or parsed.query or parsed.fragment:
        raise SystemExit(
            f"invalid OIDC issuer URL (expected https://host[/path] without credentials, query, or fragment): {raw!r}"
        )
    host_raw, sep, port_str = parsed.netloc.partition(":")
    if sep:
        if (
            ":" in port_str
            or not port_str.isascii()
            or not port_str.isdigit()
            or port_str.startswith("0")
            or not (1 <= int(port_str) <= 65535)
        ):
            raise SystemExit(f"invalid OIDC issuer URL port: {raw!r}")
    host = host_raw.lower()
    if not _is_valid_dns_hostname(host):
        raise SystemExit(f"invalid OIDC issuer URL host (expected DNS hostname, no IP literal): {raw!r}")
    netloc = f"{host}:{port_str}" if sep else host
    return f"https://{netloc}{parsed.path}"


def parse_dotenv(path: str) -> dict[str, str]:
    """Parse KEY=VALUE lines from path without shell evaluation."""
    parsed: dict[str, str] = {}
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export ") or line.startswith("export\t"):
                line = line[7:].strip()
            if "=" not in line:
                continue
            key, val = line.split("=", 1)
            key = key.strip()
            if not key:
                continue
            val = val.strip()
            if val and val[0] in ("'", '"'):
                try:
                    parts = shlex.split(val, posix=True)
                    val = parts[0] if parts else ""
                except ValueError:
                    val = val.strip("'\"")
            elif " #" in val:
                val = val.split(" #", 1)[0].rstrip()
            parsed[key] = val
    return parsed


def cmd_export(args: list[str]) -> None:
    if not args:
        raise SystemExit("usage: dotenv.py export <dotenv_file> [KEY ...]")
    path, filter_keys = args[0], args[1:]
    try:
        parsed = parse_dotenv(path)
    except OSError as exc:
        raise SystemExit(f"cannot read dotenv file {path}: {exc}") from exc

    if filter_keys:
        for key in dict.fromkeys(filter_keys):
            val = parsed.get(key, "")
            if val:
                sys.stdout.write(f"{key}\0{val}\0")
    else:
        for key, val in parsed.items():
            sys.stdout.write(f"{key}\0{val}\0")


def cmd_validate(args: list[str]) -> None:
    if len(args) != 2:
        raise SystemExit(VALIDATE_USAGE)
    kind, raw = args[0], args[1]
    if kind == "domain":
        if _has_control_char(raw, allow_tab=True):
            raise SystemExit(
                f"invalid portal domain (expected clean DNS hostname, no scheme/port/wildcard): {raw!r}"
            )
        val = raw.strip(" \t").lower()
        if not _is_valid_dns_hostname(val):
            raise SystemExit(
                f"invalid portal domain (expected clean DNS hostname, no scheme/port/wildcard): {raw!r}"
            )
        print(val)
    elif kind == "emails":
        if _has_control_char(raw, allow_tab=True):
            raise SystemExit("invalid email allowlist (control characters are forbidden)")
        items = sorted({p.strip(" \t").lower() for p in raw.split(",") if p.strip(" \t")})
        for item in items:
            if "*" in item or not EMAIL_RE.fullmatch(item):
                raise SystemExit(f"invalid email in allowlist: {item!r}")
        print(",".join(items))
    elif kind == "domains":
        if _has_control_char(raw, allow_tab=True):
            raise SystemExit("invalid domain allowlist (control characters are forbidden)")
        items = sorted({p.strip(" \t").lower().lstrip("@") for p in raw.split(",") if p.strip(" \t")})
        for item in items:
            if "*" in item or "@" in item or not _is_valid_dns_hostname(item):
                raise SystemExit(
                    f"invalid domain in --allowed-domains / OAUTH_ALLOWED_DOMAINS (wildcards are forbidden): {item!r}"
                )
        print(",".join(items))
    elif kind == "issuer-url":
        print(validate_issuer_url(raw))
    elif kind == "oci-realm-hosts":
        print(
            validate_oci_host_list(
                raw, allow_bindings=True, allow_wildcards=False, label="OCI_ALLOWED_REALM_HOSTS"
            )
        )
    elif kind == "oci-blob-redirect-hosts":
        print(
            validate_oci_host_list(
                raw,
                allow_bindings=False,
                allow_wildcards=True,
                label="OCI_ALLOWED_BLOB_REDIRECT_HOSTS",
            )
        )
    else:
        raise SystemExit(f"unknown validation kind: {kind}")


def cmd_format_env(args: list[str]) -> None:
    if not args:
        raise SystemExit("usage: dotenv.py format-env <KEY> [KEY ...]")
    for key in args:
        if not ENV_KEY_RE.fullmatch(key):
            raise SystemExit(f"invalid env key for format-env: {key!r}")
    vals = sys.stdin.read().split("\0")
    for idx, key in enumerate(args):
        val = vals[idx] if idx < len(vals) else ""
        sys.stdout.write(f"{key}={shlex.quote(val)}\n")


def main(argv: list[str]) -> None:
    if len(argv) < 2:
        raise SystemExit("usage: dotenv.py <export|validate|format-env> ...")
    subcmd, rest = argv[1], argv[2:]
    if subcmd == "export":
        cmd_export(rest)
    elif subcmd == "validate":
        cmd_validate(rest)
    elif subcmd == "format-env":
        cmd_format_env(rest)
    else:
        raise SystemExit(f"unknown subcommand: {subcmd} (expected export, validate, or format-env)")


if __name__ == "__main__":
    main(sys.argv)
