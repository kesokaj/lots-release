#!/usr/bin/env python3
"""Kubernetes manifest, Secret, template, OAuth, and OTel bridge helpers."""

from __future__ import annotations

import base64
import binascii
import json
import os
from pathlib import Path
import re
import sys
import tempfile
from urllib.parse import urlsplit

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)


def cmd_harden_atenet_egress_envoy(args: list[str]) -> None:
    from atenet_egress_envoy import cmd_harden_atenet_egress_envoy as _harden

    _harden(args)

PLACEHOLDER_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}")
DOC_SPLIT_RE = re.compile(r"(?m)^---\s*$")
DOMAIN_SAFE_RE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$")
DEFAULT_OIDC_ISSUER_URL = "https://accounts.google.com"

OTEL_EXPORTER_NAME = "otlp_http/lots"
OTEL_TARGET_PIPELINES = {"traces", "metrics", "logs", "metrics/count-out"}
QUOTE_CHARS = "'\""
ZOT_REGISTRY_HOST_PORT = "zot.lots-cp.svc.cluster.local:5000"
LEGACY_ZOT_REGISTRY_HOST_PORT = "zot.lots.svc.cluster.local:5000"
ANNOTATION_MANAGED_BY = "lots.dev/managed-by"
ANNOTATION_MANAGED_BY_VALUE = "lots"
ANNOTATION_CONTROL_PLANE = "lots.dev/control-plane"
CONTROL_PLANE_URL_RE = re.compile(
    r"\Ahttps://[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?(?::[1-9][0-9]{0,4})?\Z"
)
MANAGED_BY_ANNOTATION_LINE_RE = re.compile(r'(?m)^([ \t]*)(lots\.dev/managed-by:[ \t]*"?lots"?[ \t]*)$')
CONTROL_PLANE_ANNOTATION_LINE_RE = re.compile(r"^[ \t]*lots\.dev/control-plane\s*:")
MAX_ADDON_REGISTRY_AUTH_BYTES = 1 << 20
DOCKER_HUB_CANONICAL_HOST = "docker.io"
DOCKER_HUB_MATCH_ALIAS = "registry-1.docker.io"
DOCKER_HUB_ALIASES = frozenset({DOCKER_HUB_CANONICAL_HOST, "index.docker.io", DOCKER_HUB_MATCH_ALIAS})
RFC1123_LABEL_RE = re.compile(r"\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")
ALLOWED_ADDON_AUTH_KEYS = frozenset({"username", "password", "auth"})


class _StrictJSONError(ValueError):
    """Raised when strict JSON parsing encounters duplicate keys or constants."""


def parse_kv_pairs(specs: list[str]) -> dict[str, str]:
    mapping: dict[str, str] = {}
    for spec in specs:
        if "=" not in spec:
            raise SystemExit(f"expected KEY=VAL argument, got: {spec!r}")
        key, val = spec.split("=", 1)
        if not key:
            raise SystemExit(f"empty key in argument: {spec!r}")
        mapping[key] = val
    return mapping


def render_template_text(raw: str, mapping: dict[str, str], source: str) -> str:
    missing: list[str] = []

    def replace(match: re.Match[str]) -> str:
        key = match.group(1)
        if key not in mapping:
            missing.append(key)
            return match.group(0)
        return mapping[key]

    out = PLACEHOLDER_RE.sub(replace, raw)
    if missing:
        names = ", ".join(sorted(set(missing)))
        raise SystemExit(f"unsubstituted placeholder(s) in {source}: {names}")
    if "${" in out:
        raise SystemExit(f"unsubstituted placeholder remains in {source}")
    return out


def _validate_control_plane_url(raw_cp: str) -> str:
    if (
        len(raw_cp) > 2048
        or raw_cp != raw_cp.strip()
        or any(ord(ch) < 0x20 or ord(ch) >= 0x7F for ch in raw_cp)
        or any(ch in "\"'\\ \t\r\n?#" for ch in raw_cp)
    ):
        raise SystemExit(
            "invalid LOTS_CONTROL_PLANE_URL: must be <=2048 ASCII bytes without whitespace, control chars, quotes, query, or fragment"
        )
    lowered = raw_cp.lower()
    parts = urlsplit(lowered)
    if (
        not lowered.startswith("https://")
        or parts.scheme != "https"
        or parts.username is not None
        or parts.password is not None
        or "@" in parts.netloc
        or parts.query
        or parts.fragment
        or parts.path not in ("", "/")
    ):
        raise SystemExit(
            "invalid LOTS_CONTROL_PLANE_URL: must be an https:// origin without userinfo, path, query, or fragment"
        )
    netloc = parts.netloc
    port_str = ""
    if ":" in netloc:
        host, port_str = netloc.split(":", 1)
        if not _is_valid_strict_port(port_str):
            raise SystemExit("invalid LOTS_CONTROL_PLANE_URL: invalid port")
        if port_str == "443":
            port_str = ""
    else:
        host = netloc
    if (
        not host
        or len(host) > 253
        or host.startswith(".")
        or host.endswith(".")
        or ".." in host
        or not all(RFC1123_LABEL_RE.fullmatch(label) for label in host.split("."))
    ):
        raise SystemExit("invalid LOTS_CONTROL_PLANE_URL: invalid host")
    cp = f"https://{host}:{port_str}" if port_str else f"https://{host}"
    if not CONTROL_PLANE_URL_RE.fullmatch(cp):
        raise SystemExit("invalid LOTS_CONTROL_PLANE_URL: does not match canonical origin format")
    return cp


def ownership_annotations() -> dict[str, str]:
    """Return Lots ownership annotations (ADR-042 A5) for generated K8s objects."""
    ann: dict[str, str] = {ANNOTATION_MANAGED_BY: ANNOTATION_MANAGED_BY_VALUE}
    raw_cp = os.environ.get("LOTS_CONTROL_PLANE_URL", "")
    if raw_cp:
        ann[ANNOTATION_CONTROL_PLANE] = _validate_control_plane_url(raw_cp)
    return ann


def cmd_secret_from_files(args: list[str]) -> None:
    if len(args) < 3:
        raise SystemExit(
            "usage: k8s_helpers.py secret-from-files <namespace> <secret_name> key=path ..."
        )
    ns, name, pairs = args[0], args[1], args[2:]
    data: dict[str, str] = {}
    for spec in pairs:
        if "=" not in spec:
            raise SystemExit(f"expected key=path argument, got: {spec!r}")
        key, path = spec.split("=", 1)
        with open(path, "rb") as fh:
            raw = fh.read().replace(b"\r", b"").replace(b"\n", b"")
        if not raw:
            raise SystemExit(f"secret file is empty for key {key}: {path}")
        data[key] = base64.b64encode(raw).decode("ascii")
    secret = {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {
            "name": name,
            "namespace": ns,
            "annotations": ownership_annotations(),
        },
        "type": "Opaque",
        "data": data,
    }
    print(json.dumps(secret))


def cmd_oauth2_proxy_secret(args: list[str]) -> None:
    if len(args) != 1:
        raise SystemExit("usage: k8s_helpers.py oauth2-proxy-secret <cookie_secret_path>")
    parts = sys.stdin.read().split("\0")
    client_id = parts[0].strip() if len(parts) > 0 else ""
    client_secret = parts[1].strip() if len(parts) > 1 else ""
    with open(args[0], "r", encoding="utf-8") as fh:
        cookie_secret = fh.read().strip()
    if not client_id or not client_secret or not cookie_secret:
        raise SystemExit("oauth2-proxy credentials must be non-empty")

    def b64(text: str) -> str:
        return base64.b64encode(text.encode("utf-8")).decode("ascii")

    secret = {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {
            "name": "oauth2-proxy-creds",
            "namespace": "lots-cp",
            "annotations": ownership_annotations(),
        },
        "type": "Opaque",
        "data": {
            "OAUTH2_PROXY_CLIENT_ID": b64(client_id),
            "OAUTH2_PROXY_CLIENT_SECRET": b64(client_secret),
            "OAUTH2_PROXY_COOKIE_SECRET": b64(cookie_secret),
        },
    }
    print(json.dumps(secret))


def cmd_render_template(args: list[str]) -> None:
    if len(args) < 1:
        raise SystemExit("usage: k8s_helpers.py render-template <tmpl_path> [KEY=VAL ...]")
    tmpl_path, pairs = args[0], parse_kv_pairs(args[1:])
    with open(tmpl_path, "r", encoding="utf-8") as fh:
        raw = fh.read()
    out = render_template_text(raw, pairs, tmpl_path)
    out = re.sub(r"\n{3,}", "\n\n", out).rstrip("\n") + "\n"
    sys.stdout.write(out)


def cmd_split_yaml_docs(args: list[str]) -> None:
    if len(args) < 2:
        raise SystemExit(
            "usage: k8s_helpers.py split-yaml-docs <tmpl_path> <out_dir> [KEY=VAL ...]"
        )
    tmpl_path, out_dir, pairs = args[0], args[1], parse_kv_pairs(args[2:])
    with open(tmpl_path, "r", encoding="utf-8") as fh:
        raw = fh.read()
    rendered = render_template_text(raw, pairs, tmpl_path)
    docs = [
        d.strip()
        for d in DOC_SPLIT_RE.split(rendered)
        if d.strip() and not all(
            line.strip().startswith("#") or not line.strip()
            for line in d.splitlines()
        )
    ]
    if not docs:
        raise SystemExit(f"no YAML documents found in {tmpl_path}")
    os.makedirs(out_dir, exist_ok=True)
    for i, doc in enumerate(docs):
        with open(os.path.join(out_dir, f"patch-{i}.yaml"), "w", encoding="utf-8") as fh:
            fh.write(doc + "\n")


def _validate_issuer_url(raw: str) -> str:
    try:
        from .dotenv import validate_issuer_url
    except ImportError:
        from dotenv import validate_issuer_url

    return validate_issuer_url(raw)


def _find_metadata_annotations_span(lines: list[str]) -> tuple[int, int] | None:
    in_metadata = False
    ann_indent: int | None = None
    ann_start: int | None = None
    for idx, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" \t"))
        if ann_start is not None:
            if indent <= ann_indent:
                return ann_start, idx
            continue
        if not in_metadata:
            if indent == 0 and stripped == "metadata:":
                in_metadata = True
            continue
        if indent == 0:
            break
        if stripped == "annotations:":
            ann_indent = indent
            ann_start = idx + 1
    if ann_start is not None:
        return ann_start, len(lines)
    return None


def _inject_control_plane_annotation(rendered: str, cp_url: str, source: str) -> str:
    lines = rendered.splitlines(keepends=True)
    span = _find_metadata_annotations_span(lines)
    if span is None:
        raise SystemExit(
            f"unable to inject {ANNOTATION_CONTROL_PLANE} into {source}: missing metadata.annotations"
        )
    start, end = span
    ann_lines = lines[start:end]
    if any(
        not ln.lstrip(" \t").startswith("#") and CONTROL_PLANE_ANNOTATION_LINE_RE.match(ln)
        for ln in ann_lines
    ):
        return rendered
    ann_block = "".join(ann_lines)
    updated, count = MANAGED_BY_ANNOTATION_LINE_RE.subn(
        lambda m: f'{m.group(1)}{m.group(2).rstrip()}\n{m.group(1)}{ANNOTATION_CONTROL_PLANE}: "{cp_url}"',
        ann_block,
        count=1,
    )
    if count == 0:
        raise SystemExit(
            f"unable to inject {ANNOTATION_CONTROL_PLANE} into {source}: "
            f"missing {ANNOTATION_MANAGED_BY} in metadata.annotations"
        )
    return "".join(lines[:start]) + updated + "".join(lines[end:])


def cmd_oauth2_proxy_cm(args: list[str]) -> None:
    if len(args) not in (2, 3):
        raise SystemExit(
            "usage: k8s_helpers.py oauth2-proxy-cm <tmpl_path> <domain> [issuer_url]"
        )
    tmpl_path, domain = args[0], args[1].strip().lower()
    if not DOMAIN_SAFE_RE.fullmatch(domain):
        raise SystemExit(f"invalid PORTAL_DOMAIN for oauth2-proxy config: {domain!r}")
    raw_issuer = args[2] if len(args) == 3 else ""
    issuer_url = (
        _validate_issuer_url(raw_issuer)
        if raw_issuer.strip(" \t")
        else DEFAULT_OIDC_ISSUER_URL
    )

    with open(tmpl_path, "r", encoding="utf-8") as fh:
        raw = fh.read()

    rendered = render_template_text(
        raw,
        {"PORTAL_DOMAIN": domain, "OIDC_ISSUER_URL": issuer_url},
        tmpl_path,
    )
    ann = ownership_annotations()
    cp_url = ann.get(ANNOTATION_CONTROL_PLANE)
    if cp_url:
        rendered = _inject_control_plane_annotation(rendered, cp_url, tmpl_path)
    sys.stdout.write(rendered)


def _upsert_otel_exporter(lines: list[str], endpoint: str, bearer_env: str = "") -> None:
    exp_hdr = None
    exp_child_indent = None
    exporter_idx = None

    for i, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 0:
            if exp_hdr is not None:
                break
            if re.match(r"^exporters:\s*(\{\}\s*)?(#.*)?$", line):
                exp_hdr = i
        elif exp_hdr is not None:
            if exp_child_indent is None:
                exp_child_indent = indent
            if indent == exp_child_indent and re.match(
                r"^" + re.escape(OTEL_EXPORTER_NAME) + r":(?:\s|$)", stripped
            ):
                exporter_idx = i

    if exp_hdr is None:
        raise SystemExit("opentelemetry-collector-config missing top-level exporters section")

    step = exp_child_indent if exp_child_indent is not None else 2
    child_pad, sub_pad, hdr_pad = " " * step, " " * (step * 2), " " * (step * 3)
    block = [
        f"{child_pad}{OTEL_EXPORTER_NAME}:",
        f"{sub_pad}endpoint: {endpoint}",
    ]
    if bearer_env:
        block.extend(
            [
                f"{sub_pad}headers:",
                f'{hdr_pad}Authorization: "Bearer ${{env:{bearer_env}}}"',
            ]
        )

    if exporter_idx is None:
        if re.match(r"^exporters:\s*\{\}\s*(#.*)?$", lines[exp_hdr]):
            lines[exp_hdr] = "exporters:"
        lines[exp_hdr + 1 : exp_hdr + 1] = block
        return

    # Replace the full exporter entry (endpoint + optional headers) idempotently.
    end = exporter_idx + 1
    while end < len(lines):
        s = lines[end].strip()
        if not s or s.startswith("#"):
            end += 1
            continue
        j_indent = len(lines[end]) - len(lines[end].lstrip(" "))
        if exp_child_indent is not None and j_indent <= exp_child_indent:
            break
        end += 1
    # Preserve trailing blank/comment lines belonging to the next sibling.
    while end > exporter_idx + 1 and (
        not lines[end - 1].strip() or lines[end - 1].strip().startswith("#")
    ):
        end -= 1
    lines[exporter_idx:end] = block


def _append_exporter_block_list(lines: list[str], idx: int, key_indent: int) -> int:
    j = idx + 1
    last_item_idx = idx
    item_pad = " " * (key_indent + 2)
    found = False
    while j < len(lines):
        s = lines[j].strip()
        if not s or s.startswith("#"):
            j += 1
            continue
        j_indent = len(lines[j]) - len(lines[j].lstrip(" "))
        if j_indent < key_indent or (j_indent == key_indent and not s.startswith("-")):
            break
        m_item = re.match(r"^(\s*)-\s+(.+?)(?:\s+#.*)?$", lines[j])
        if m_item:
            item_pad = m_item.group(1)
            if m_item.group(2).strip().strip(QUOTE_CHARS) == OTEL_EXPORTER_NAME:
                found = True
            last_item_idx = j
        j += 1
    if not found:
        lines.insert(last_item_idx + 1, f"{item_pad}- {OTEL_EXPORTER_NAME}")
        return last_item_idx + 2
    return idx + 1


def _add_exporter_to_pipelines(lines: list[str]) -> None:
    in_service, in_pipelines = False, False
    pipelines_indent: int | None = None
    pipe_indent: int | None = None
    cur_pipe: str | None = None
    i = 0
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            i += 1
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 0:
            in_service = bool(re.match(r"^service:\s*(#.*)?$", stripped))
            in_pipelines, pipelines_indent, pipe_indent, cur_pipe = False, None, None, None
            i += 1
            continue
        if not in_service:
            i += 1
            continue
        if not in_pipelines:
            if re.match(r"^pipelines:\s*(#.*)?$", stripped):
                in_pipelines, pipelines_indent = True, indent
            i += 1
            continue
        if pipelines_indent is not None and indent <= pipelines_indent:
            in_pipelines, pipe_indent, cur_pipe = False, None, None
            i += 1
            continue
        if pipe_indent is None:
            pipe_indent = indent
        if indent == pipe_indent:
            m = re.match(r"^([A-Za-z0-9_./-]+):\s*(#.*)?$", stripped)
            cur_pipe = m.group(1) if m else None
            i += 1
            continue
        if cur_pipe in OTEL_TARGET_PIPELINES:
            m_inline = re.match(r"^(\s*exporters:\s*\[)([^\]]*)(\].*)$", line)
            if m_inline:
                prefix, inner, suffix = m_inline.groups()
                items = [x.strip() for x in inner.split(",") if x.strip()]
                if OTEL_EXPORTER_NAME not in [x.strip(QUOTE_CHARS) for x in items]:
                    items.append(OTEL_EXPORTER_NAME)
                    lines[i] = f"{prefix}{', '.join(items)}{suffix}"
                i += 1
                continue
            m_block = re.match(r"^(\s*)exporters:\s*(#.*)?$", line)
            if m_block:
                i = _append_exporter_block_list(lines, i, len(m_block.group(1)))
                continue
        i += 1


def cmd_substrate_otel_bridge(args: list[str]) -> None:
    bearer_env = ""
    if len(args) == 4 and args[2] == "--bearer-env":
        cm_source, target_url, _, bearer_env = args
        if not re.match(r"^[A-Z][A-Z0-9_]*$", bearer_env):
            raise SystemExit(f"invalid --bearer-env name: {bearer_env}")
    elif len(args) == 2:
        cm_source, target_url = args
    else:
        raise SystemExit(
            "usage: k8s_helpers.py substrate-otel-bridge <configmap_json|-> <target_url> [--bearer-env ENV_VAR]"
        )
    if cm_source == "-":
        cm = json.load(sys.stdin)
    else:
        with open(cm_source, "r", encoding="utf-8") as fh:
            cm = json.load(fh)
    data = cm.get("data") or {}
    raw = data.get("otel-collector-config.yaml")
    if not raw:
        raise SystemExit("opentelemetry-collector-config missing otel-collector-config.yaml")

    lines = raw.splitlines()
    _upsert_otel_exporter(lines, target_url, bearer_env=bearer_env)
    _add_exporter_to_pipelines(lines)

    updated = "\n".join(lines) + ("\n" if raw.endswith("\n") else "")
    if updated == raw:
        return

    out_meta = {
        "name": cm["metadata"]["name"],
        "namespace": cm["metadata"]["namespace"],
    }
    if cm["metadata"].get("labels"):
        out_meta["labels"] = cm["metadata"]["labels"]
    data["otel-collector-config.yaml"] = updated
    out_cm = {
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": out_meta,
        "data": data,
    }
    print(json.dumps(out_cm))


def cmd_ensure_toleration(args: list[str]) -> None:
    """Print an RFC 6902 JSON patch adding a toleration if absent (empty output when already present)."""
    if len(args) not in (4, 5):
        raise SystemExit(
            "usage: k8s_helpers.py ensure-toleration <workload-json|-> <key> <operator> <effect> [value]"
        )
    src, key, operator, effect = args[0], args[1], args[2], args[3]
    value = args[4] if len(args) == 5 else ""
    if operator not in ("Exists", "Equal"):
        raise SystemExit(f"invalid toleration operator: {operator}")
    if effect not in ("NoSchedule", "PreferNoSchedule", "NoExecute"):
        raise SystemExit(f"invalid toleration effect: {effect}")
    raw = sys.stdin.read() if src == "-" else Path(src).read_text(encoding="utf-8")
    obj = json.loads(raw)
    pod_spec = (((obj.get("spec") or {}).get("template") or {}).get("spec") or {})
    existing = pod_spec.get("tolerations")
    want: dict[str, str] = {"key": key, "operator": operator, "effect": effect}
    if operator == "Equal":
        want["value"] = value
    if isinstance(existing, list):
        for t in existing:
            if not isinstance(t, dict):
                continue
            t_key = t.get("key") or ""
            t_op = t.get("operator") or "Equal"
            t_val = t.get("value") or ""
            t_effect = t.get("effect") or ""
            if t_effect not in ("", effect):
                continue
            if t_op == "Exists" and t_key in ("", key):
                return
            if operator == "Equal" and t_op == "Equal" and t_key == key and t_val == value:
                return
        print(json.dumps([{"op": "add", "path": "/spec/template/spec/tolerations/-", "value": want}]))
    else:
        print(json.dumps([{"op": "add", "path": "/spec/template/spec/tolerations", "value": [want]}]))


def _is_zot_internal_host(host: str) -> bool:
    return (
        host in ("zot.lots-cp.svc", "zot.lots.svc")
        or host.startswith("zot.lots-cp.svc.")
        or host.startswith("zot.lots.svc.")
    )


def _reject_json_constant(val: str) -> object:
    raise _StrictJSONError(f"non-standard JSON constant {val!r}")


def _no_dup_object_pairs(pairs: list[tuple[str, object]]) -> dict[str, object]:
    out: dict[str, object] = {}
    for k, v in pairs:
        if k in out:
            raise _StrictJSONError("duplicate JSON object key")
        out[k] = v
    return out


MAX_STRICT_JSON_DEPTH = 64


def _max_json_depth_exceeded(obj: object, limit: int = MAX_STRICT_JSON_DEPTH) -> bool:
    stack: list[tuple[object, int]] = [(obj, 0)]
    while stack:
        cur, depth = stack.pop()
        if depth > limit:
            return True
        if isinstance(cur, dict):
            for v in cur.values():
                stack.append((v, depth + 1))
        elif isinstance(cur, list):
            for item in cur:
                stack.append((item, depth + 1))
    return False


def _loads_strict_json(text: str) -> object:
    try:
        obj = json.loads(
            text,
            object_pairs_hook=_no_dup_object_pairs,
            parse_constant=_reject_json_constant,
        )
    except RecursionError:
        raise _StrictJSONError("JSON nesting too deep") from None
    if _max_json_depth_exceeded(obj):
        raise _StrictJSONError("JSON nesting too deep")
    return obj


def _has_control_char(obj: object) -> bool:
    stack: list[object] = [obj]
    while stack:
        cur = stack.pop()
        if isinstance(cur, str):
            if any(
                ord(ch) < 0x20 or 0x7F <= ord(ch) <= 0x9F or 0xD800 <= ord(ch) <= 0xDFFF
                for ch in cur
            ):
                return True
        elif isinstance(cur, dict):
            for k, v in cur.items():
                stack.append(k)
                stack.append(v)
        elif isinstance(cur, list):
            stack.extend(cur)
    return False


def _validate_top_level_auths(doc: object, label: str) -> dict[str, object]:
    if not isinstance(doc, dict):
        raise SystemExit(f'{label} must be a JSON object with an "auths" map')
    for k in doc:
        if isinstance(k, str) and k.casefold() == "auths" and k != "auths":
            raise SystemExit(f'{label} contains unsupported case-variant top-level "auths" key')
    auths = doc.get("auths")
    if not isinstance(auths, dict):
        raise SystemExit(f'{label} must be a JSON object with an "auths" map')
    return auths


def _validate_existing_auths(auths: dict[str, object]) -> None:
    for host, entry in auths.items():
        if not isinstance(entry, dict):
            raise SystemExit(f"existing registry auth entry for {host!r} must be a JSON object")
        seen_folded: set[str] = set()
        for k, v in entry.items():
            kf = k.casefold()
            if kf in seen_folded:
                raise SystemExit(f"existing registry auth entry for {host!r} contains duplicate key")
            seen_folded.add(kf)
            if kf in ALLOWED_ADDON_AUTH_KEYS and not isinstance(v, str):
                raise SystemExit(f"existing registry auth entry for {host!r} field {k!r} must be a string")


def _has_c1_control(text: str) -> bool:
    return any(0x80 <= ord(ch) <= 0x9F for ch in text)


def _read_bounded_bytes(path: Path, limit: int, label: str) -> bytes:
    with path.open("rb") as fh:
        raw = fh.read(limit + 1)
    if len(raw) > limit:
        raise SystemExit(f"{label} exceeds {limit} byte limit")
    return raw


def _is_valid_strict_port(port_str: str) -> bool:
    if not port_str or len(port_str) > 5 or not port_str.isascii() or not port_str.isdigit():
        return False
    if port_str[0] == "0":
        return False
    return 1 <= int(port_str) <= 65535


def _canonical_registry_host(raw: str) -> str:
    s = raw.strip(" \t")
    if not s or any(ord(ch) < 0x20 or 0x7F <= ord(ch) <= 0x9F for ch in s):
        return ""
    s = s.lower()
    if s.startswith("https://"):
        s = s[len("https://") :]
    elif s.startswith("http://"):
        s = s[len("http://") :]
    scheme_idx = s.find("://")
    if scheme_idx >= 0:
        slash_idx = s.find("/")
        if slash_idx < 0 or scheme_idx < slash_idx:
            return ""
    slash_idx = s.find("/")
    if slash_idx >= 0:
        s = s[:slash_idx]
    s = s.strip(" \t")
    if not s or s in ("https:", "http:"):
        return ""
    if any(ch.isspace() or ord(ch) < 0x20 or 0x7F <= ord(ch) <= 0x9F or ch in "?#@\\" for ch in s):
        return ""
    if s.count(":") > 1:
        return ""
    host, sep, port_str = s.partition(":")
    if sep:
        if not host or not _is_valid_strict_port(port_str):
            return ""
        if port_str == "443":
            s = host
            sep = ""
    if not sep and s in DOCKER_HUB_ALIASES:
        return DOCKER_HUB_CANONICAL_HOST
    return s


def _normalize_addon_registry_host(raw: object) -> str:
    if not isinstance(raw, str):
        raise SystemExit("invalid registry host: must be a string")
    if any(ord(ch) < 0x20 or 0x7F <= ord(ch) <= 0x9F for ch in raw):
        raise SystemExit("invalid registry host: contains control character")
    s = raw.strip(" \t")
    if not s:
        raise SystemExit("invalid registry host: empty")
    if any(ch.isspace() or ch in "*?#@\\" for ch in s):
        raise SystemExit("invalid registry host: contains forbidden character")
    lower = s.lower()
    if lower.startswith("http://"):
        raise SystemExit("invalid registry host: plaintext http:// scheme is forbidden")
    if lower.startswith("https://"):
        s = s[len("https://") :]
    elif "://" in s:
        raise SystemExit("invalid registry host: unsupported URL scheme")
    s = s.split("/", 1)[0].lower()
    if s.count(":") > 1:
        raise SystemExit("invalid registry host: invalid port syntax")
    host, sep, port_str = s.partition(":")
    if sep:
        if not _is_valid_strict_port(port_str):
            raise SystemExit("invalid registry host: port must be 1..65535")
    if not (1 <= len(host) <= 253) or not all(RFC1123_LABEL_RE.match(lbl) for lbl in host.split(".")):
        raise SystemExit("invalid registry host: must be an RFC 1123 hostname")
    if sep and port_str == "443":
        sep, port_str, s = "", "", host
    if not sep and host in DOCKER_HUB_ALIASES:
        return DOCKER_HUB_CANONICAL_HOST
    if _is_zot_internal_host(host):
        raise SystemExit(f"refusing to override reserved internal registry host {s!r}")
    return s


def _decode_auth_b64(enc: str) -> bytes | None:
    compact = "".join(ch for ch in enc if ch not in " \t\r\n")
    if not compact:
        return b""
    if len(compact) % 4 == 1:
        return None
    try:
        padded = compact + ("=" * (-len(compact) % 4))
        return base64.b64decode(padded.encode("ascii"), validate=True)
    except (UnicodeEncodeError, binascii.Error, ValueError):
        return None


def _is_lots_pull_decoded_auth(decoded: bytes) -> bool:
    if b":" not in decoded:
        return False
    user = decoded.split(b":", 1)[0]
    try:
        return user.decode("utf-8").strip() == "lots-pull"
    except UnicodeDecodeError:
        return False


def _is_lots_pull_entry(entry: object) -> bool:
    if not isinstance(entry, dict):
        return False
    for k, v in entry.items():
        if not isinstance(k, str):
            continue
        kf = k.casefold()
        if kf == "username" and isinstance(v, str) and v.strip() == "lots-pull":
            return True
        if kf == "auth" and isinstance(v, str):
            decoded = _decode_auth_b64(v)
            if decoded is None or _is_lots_pull_decoded_auth(decoded):
                return True
    return False


def _parse_merge_addon_args(args: list[str]) -> tuple[Path, Path, Path, bool, set[str]]:
    usage = (
        "usage: k8s_helpers.py merge-addon-registry-auth "
        "<auth_json_path> <cri_yaml_path> <addon_json_path> "
        "[--colocated 0|1] [--reserved-host HOST ...]"
    )
    if len(args) < 3:
        raise SystemExit(usage)
    auth_path, cri_path, addon_path = Path(args[0]), Path(args[1]), Path(args[2])
    colocated = False
    reserved: set[str] = {ZOT_REGISTRY_HOST_PORT}
    i = 3
    while i < len(args):
        flag = args[i]
        if i + 1 >= len(args):
            raise SystemExit(usage)
        val = args[i + 1]
        if flag == "--colocated":
            if val not in ("0", "1"):
                raise SystemExit(usage)
            colocated = val == "1"
        elif flag == "--reserved-host":
            canon = _canonical_registry_host(val)
            if not canon:
                raise SystemExit("invalid --reserved-host value")
            reserved.add(canon)
        else:
            raise SystemExit(usage)
        i += 2
    return auth_path, cri_path, addon_path, colocated, reserved


def _validate_addon_entry(norm: str, entry: object) -> dict[str, str]:
    if not isinstance(entry, dict):
        raise SystemExit(f"addon registry auth entry for {norm!r} must be a JSON object")
    if _has_control_char(entry):
        raise SystemExit(f"addon registry auth entry for {norm!r} contains forbidden control character")
    seen_folded: set[str] = set()
    for k in entry:
        if not isinstance(k, str):
            raise SystemExit(f"addon registry auth entry for {norm!r} contains unsupported key")
        kf = k.casefold()
        if kf in seen_folded:
            raise SystemExit(f"addon registry auth entry for {norm!r} contains duplicate key")
        seen_folded.add(kf)
    for k, v in entry.items():
        kf = k.casefold()
        if kf == "username" and isinstance(v, str) and v.strip() == "lots-pull":
            raise SystemExit(f"addon registry auth entry for {norm!r} must not use reserved username 'lots-pull'")
        if kf == "auth" and isinstance(v, str):
            decoded = _decode_auth_b64(v)
            if decoded is not None and _is_lots_pull_decoded_auth(decoded):
                raise SystemExit(f"addon registry auth entry for {norm!r} must not use reserved username 'lots-pull'")
    cleaned: dict[str, str] = {}
    for k, v in entry.items():
        if k not in ALLOWED_ADDON_AUTH_KEYS:
            raise SystemExit(f"addon registry auth entry for {norm!r} contains unsupported key")
        if not isinstance(v, str):
            raise SystemExit(f"addon registry auth entry for {norm!r} field {k!r} must be a string")
        cleaned[k] = v
    if "auth" in cleaned and _decode_auth_b64(cleaned["auth"]) is None:
        raise SystemExit(f"addon registry auth entry for {norm!r} contains invalid base64 in 'auth'")
    return cleaned


def _load_addon_registry_auth(
    path: Path, reserved: set[str] | frozenset[str] = frozenset()
) -> dict[str, dict[str, str]]:
    raw = _read_bounded_bytes(path, MAX_ADDON_REGISTRY_AUTH_BYTES, "addon registry auth")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise SystemExit("addon registry auth must be valid JSON") from None
    if _has_c1_control(text):
        raise SystemExit("addon registry auth contains forbidden control character")
    try:
        doc = _loads_strict_json(text)
    except _StrictJSONError as exc:
        raise SystemExit(f"addon registry auth is invalid: {exc}") from None
    except json.JSONDecodeError:
        raise SystemExit("addon registry auth must be valid JSON") from None
    doc_auths = _validate_top_level_auths(doc, "addon registry auth")
    if _has_control_char(doc):
        raise SystemExit("addon registry auth contains forbidden control character")
    out: dict[str, dict[str, str]] = {}
    for raw_host in sorted(doc_auths.keys(), key=str):
        norm = _normalize_addon_registry_host(raw_host)
        if norm in reserved:
            raise SystemExit(f"refusing to override reserved registry host {norm!r}")
        if norm in out:
            raise SystemExit(f"duplicate normalized addon registry host {norm!r}")
        out[norm] = _validate_addon_entry(norm, doc_auths[raw_host])
    return out


def _unquote_yaml_scalar(text: str) -> str:
    s = text.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in QUOTE_CHARS:
        return s[1:-1]
    return s


def _merge_match_images_block(
    lines: list[str], start: int, key_indent: int, colocated: bool, extra_sorted: list[str]
) -> tuple[list[str], int]:
    block: list[str] = []
    item_indent = " " * (key_indent + 2)
    seen: set[str] = set()
    i = start
    while i < len(lines):
        cur = lines[i]
        stripped = cur.strip()
        if not stripped or stripped.startswith("#"):
            block.append(cur)
            i += 1
            continue
        im = re.match(r"^(\s*)-\s*(.+?)\s*(#.*)?$", cur.rstrip("\r\n"))
        if not im or len(im.group(1)) < key_indent:
            break
        item_indent = im.group(1)
        val = _unquote_yaml_scalar(im.group(2)).lower()
        i += 1
        if (val in (ZOT_REGISTRY_HOST_PORT, LEGACY_ZOT_REGISTRY_HOST_PORT) and not colocated) or val in seen:
            continue
        seen.add(val)
        block.append(cur)
    if colocated and ZOT_REGISTRY_HOST_PORT not in seen:
        if block and not block[-1].endswith("\n"):
            block[-1] += "\n"
        block.append(f'{item_indent}- "{ZOT_REGISTRY_HOST_PORT}"\n')
        seen.add(ZOT_REGISTRY_HOST_PORT)
    for host in extra_sorted:
        if host not in seen and (colocated or host != ZOT_REGISTRY_HOST_PORT):
            if block and not block[-1].endswith("\n"):
                block[-1] += "\n"
            block.append(f'{item_indent}- "{host}"\n')
            seen.add(host)
    return block, i


def _update_cri_match_images(cri_text: str, colocated: bool, addon_hosts: list[str]) -> str:
    extra_set: set[str] = set()
    for host in addon_hosts:
        if host != ZOT_REGISTRY_HOST_PORT:
            extra_set.add(host)
            if host == DOCKER_HUB_CANONICAL_HOST:
                extra_set.add(DOCKER_HUB_MATCH_ALIAS)
    extra_sorted = sorted(extra_set)
    lines = cri_text.splitlines(keepends=True)
    out: list[str] = []
    found_blocks = 0
    i = 0
    while i < len(lines):
        line = lines[i]
        m = re.match(r"^(\s*)matchImages:\s*(\[\s*\])?\s*(#.*)?$", line.rstrip("\r\n"))
        if not m:
            out.append(line)
            i += 1
            continue
        found_blocks += 1
        out.append(f"{m.group(1)}matchImages:\n" if m.group(2) else (line if line.endswith("\n") else line + "\n"))
        block, i = _merge_match_images_block(lines, i + 1, len(m.group(1)), colocated, extra_sorted)
        out.extend(block)
    if found_blocks == 0:
        raise SystemExit("cri auth config YAML is missing a matchImages block")
    if not colocated:
        for ln in out:
            code_part = ln.split("#", 1)[0].lower()
            if "zot.lots-cp.svc" in code_part or "zot.lots.svc" in code_part:
                raise SystemExit("forbidden internal zot entry remained in remote cri-auth-config")
    return "".join(out)


def _write_atomic_bytes(path: Path, data: bytes, mode: int) -> None:
    tmp_name = ""
    try:
        with tempfile.NamedTemporaryFile(dir=str(path.parent), prefix=f".{path.name}.", delete=False) as fh:
            tmp_name = fh.name
            os.chmod(tmp_name, 0o600)
            fh.write(data)
            fh.flush()
        os.chmod(tmp_name, mode)
        os.replace(tmp_name, path)
    except Exception:
        if tmp_name and os.path.exists(tmp_name):
            os.unlink(tmp_name)
        raise


def cmd_merge_addon_registry_auth(args: list[str]) -> None:
    """Validate and merge broker-local addon registry auth into auth.json and cri-auth-config."""
    auth_path, cri_path, addon_path, colocated, reserved = _parse_merge_addon_args(args)
    try:
        existing_raw = _read_bounded_bytes(auth_path, MAX_ADDON_REGISTRY_AUTH_BYTES, "existing registry auth")
        existing_text = existing_raw.decode("utf-8")
        if _has_c1_control(existing_text):
            raise SystemExit("existing registry auth contains forbidden control character")
        existing_doc = _loads_strict_json(existing_text)
    except (UnicodeDecodeError, json.JSONDecodeError, _StrictJSONError):
        raise SystemExit("existing registry auth JSON is malformed") from None
    existing_auths = _validate_top_level_auths(existing_doc, "existing registry auth JSON")
    if _has_control_char(existing_doc):
        raise SystemExit("existing registry auth contains forbidden control character")
    _validate_existing_auths(existing_auths)
    auths: dict[str, object] = dict(existing_auths)
    for key, val in auths.items():
        if _is_lots_pull_entry(val):
            canon = _canonical_registry_host(str(key))
            if canon:
                reserved.add(canon)
    addons = _load_addon_registry_auth(addon_path, reserved)
    for host in sorted(addons.keys()):
        if host in reserved:
            raise SystemExit(f"refusing to override reserved registry host {host!r}")
    for host in sorted(addons.keys()):
        for existing_key in list(auths.keys()):
            if _canonical_registry_host(str(existing_key)) == host:
                del auths[existing_key]
        auths[host] = addons[host]
    existing_doc["auths"] = auths
    try:
        auth_bytes = json.dumps(existing_doc, sort_keys=True, allow_nan=False).encode("utf-8")
    except ValueError:
        raise SystemExit("merged registry auth contains non-standard JSON value") from None
    if len(auth_bytes) > MAX_ADDON_REGISTRY_AUTH_BYTES:
        raise SystemExit(f"merged registry auth exceeds {MAX_ADDON_REGISTRY_AUTH_BYTES} byte limit")
    cri_raw = _read_bounded_bytes(cri_path, MAX_ADDON_REGISTRY_AUTH_BYTES, "cri auth config")
    try:
        cri_text = cri_raw.decode("utf-8")
    except UnicodeDecodeError:
        raise SystemExit("cri auth config must be valid UTF-8") from None
    cri_mode = os.stat(cri_path).st_mode & 0o777
    cri_bytes = _update_cri_match_images(cri_text, colocated, sorted(addons.keys())).encode("utf-8")
    _write_atomic_bytes(auth_path, auth_bytes, 0o600)
    _write_atomic_bytes(cri_path, cri_bytes, cri_mode)


def main(argv: list[str]) -> None:
    if len(argv) < 2:
        raise SystemExit(
            "usage: k8s_helpers.py <secret-from-files|oauth2-proxy-secret|"
            "render-template|split-yaml-docs|oauth2-proxy-cm|"
            "substrate-otel-bridge|harden-atenet-egress-envoy|ensure-toleration|"
            "merge-addon-registry-auth> ..."
        )
    dispatch = {
        "secret-from-files": cmd_secret_from_files,
        "oauth2-proxy-secret": cmd_oauth2_proxy_secret,
        "render-template": cmd_render_template,
        "split-yaml-docs": cmd_split_yaml_docs,
        "oauth2-proxy-cm": cmd_oauth2_proxy_cm,
        "substrate-otel-bridge": cmd_substrate_otel_bridge,
        "harden-atenet-egress-envoy": cmd_harden_atenet_egress_envoy,
        "ensure-toleration": cmd_ensure_toleration,
        "merge-addon-registry-auth": cmd_merge_addon_registry_auth,
    }
    cmd = argv[1]
    fn = dispatch.get(cmd)
    if fn is None:
        raise SystemExit(f"unknown k8s_helpers.py subcommand: {cmd}")
    fn(argv[2:])


if __name__ == "__main__":
    main(sys.argv)
