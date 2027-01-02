"""Idempotent hardening for Agent Substrate atenet-egress Envoy ConfigMap."""

from __future__ import annotations

import json
import re
import sys

INTERNAL_SNI_REGEX = (
    r"(?i)^([^.]+\.?|(.*\.)?(svc|cluster\.local|internal|local|localhost|"
    r"default|kube-system|kube-public|kube-node-lease|ate-system|podcertificate-controller-system|"
    r"lots-cp|lots-builders|lots-agent|lots-agent-probe|lots-agent-hostprep|"
    r"lots-broker-gateway|lots-taskd|lots-sessions|grafana|otel-system|otel-logs|"
    r"lots|lots-logs|broker-gateway|taskd|agent-sessions|lots-tasks|ax-system|"
    r"opentelemetry|local-path-storage|u-[a-z0-9-]+)\.?)$"
)

PUBLIC_EXTRA_DENY_RANGES: tuple[tuple[str, int], ...] = (
    ("10.0.0.0", 8),
    ("172.16.0.0", 12),
    ("192.168.0.0", 16),
    ("100.64.0.0", 10),
    ("224.0.0.0", 4),
    ("240.0.0.0", 4),
    ("::ffff:10.0.0.0", 104),
    ("::ffff:172.16.0.0", 108),
    ("::ffff:192.168.0.0", 112),
    ("::ffff:100.64.0.0", 106),
    ("::ffff:224.0.0.0", 100),
    ("::ffff:240.0.0.0", 100),
    ("fc00::", 7),
    ("ff00::", 8),
)

_TLS_MATCHER_CHAINS: dict[str, str] = {
    "mitm": "egress_tls_mitm",
    "passthrough": "egress_passthrough",
}

_PUBLIC_ALIAS_OWNERS = frozenset({
    "egress_passthrough",
    "egress_forward_proxy",
    "egress_forward_proxy_grpc",
    "egress_forward_proxy_passthrough",
    "egress_forward_proxy_websocket",
})

_EXPECTED_ALIAS_OWNERS = _PUBLIC_ALIAS_OWNERS | frozenset({
    "egress_cleartext",
    "egress_forward_proxy_cleartext",
})

_MAP_ENTRY_RE = re.compile(r'^(\s*)"?(mitm|passthrough)"?:\s*(?:#.*)?$')
_ANCHOR_RE = re.compile(r"^(\s*)dns_cache_config:\s*&egress_dns_cache\s*(?:#.*)?$")
_PUBLIC_ANCHOR_RE = re.compile(r"^(\s*)dns_cache_config:\s*&egress_public_dns_cache\s*(?:#.*)?$")
_ALIAS_RE = re.compile(r"^(\s*)dns_cache_config:\s*\*egress_dns_cache\s*(?:#.*)?$")
_PUBLIC_ALIAS_RE = re.compile(r"^(\s*)dns_cache_config:\s*\*egress_public_dns_cache\s*(?:#.*)?$")
_ITEM_NAME_RE = re.compile(r"^-\s+name:\s*([A-Za-z0-9_.-]+)\s*(?:#.*)?$")
_LOTS_RANGES_MARKER = (
    "# Private, CGNAT, multicast, reserved, ULA, and IPv4-mapped ranges (Lots egress isolation)."
)


def _indent_of(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def _block_end(lines: list[str], start_idx: int, base_indent: int) -> int:
    end = start_idx
    j = start_idx + 1
    while j < len(lines):
        stripped = lines[j].strip()
        if not stripped:
            j += 1
            continue
        indent = _indent_of(lines[j])
        if stripped.startswith("#"):
            if indent > base_indent:
                end = j
                j += 1
                continue
            break
        if indent <= base_indent:
            break
        end = j
        j += 1
    return end


def _build_sni_deny_matcher(indent: int, chain_name: str) -> list[str]:
    p = " " * indent
    return [
        f"{p}  matcher:",
        f"{p}    matcher_list:",
        f"{p}      matchers:",
        f"{p}      - predicate:",
        f"{p}          single_predicate:",
        f"{p}            input:",
        f"{p}              name: envoy.matching.inputs.server_name",
        f"{p}              typed_config:",
        f'{p}                "@type": type.googleapis.com/envoy.extensions.matching.common_inputs.network.v3.ServerNameInput',
        f"{p}            value_match:",
        f"{p}              safe_regex:",
        f"{p}                google_re2: {{}}",
        f"{p}                regex: '{INTERNAL_SNI_REGEX}'",
        f"{p}        on_match:",
        f"{p}          action:",
        f"{p}            name: non_existent_filter_chain",
        f"{p}            typed_config:",
        f'{p}              "@type": type.googleapis.com/google.protobuf.StringValue',
        f"{p}              value: denied",
        f"{p}    on_no_match:",
        f"{p}      action:",
        f"{p}        name: {chain_name}",
        f"{p}        typed_config:",
        f'{p}          "@type": type.googleapis.com/google.protobuf.StringValue',
        f"{p}          value: {chain_name}",
    ]


def _find_matcher_map_bounds(lines: list[str]) -> tuple[int, int, int]:
    fcm_indices = [
        i for i, line in enumerate(lines)
        if re.match(r"^\s*filter_chain_matcher:\s*(?:#.*)?$", line)
    ]
    if len(fcm_indices) != 1:
        raise SystemExit(f"expected 1 filter_chain_matcher block, found {len(fcm_indices)}")
    fcm_start = fcm_indices[0]
    fcm_end = _block_end(lines, fcm_start, _indent_of(lines[fcm_start]))
    for i in range(fcm_start + 1, fcm_end + 1):
        if re.match(r"^\s*map:\s*(?:#.*)?$", lines[i]):
            map_indent = _indent_of(lines[i])
            return i, _block_end(lines, i, map_indent), map_indent
    raise SystemExit("filter_chain_matcher missing exact_match_map.map block")


def _harden_filter_chain_matcher(lines: list[str]) -> list[str]:
    map_start, map_end, map_indent = _find_matcher_map_bounds(lines)
    out = list(lines[: map_start + 1])
    seen: set[str] = set()
    i = map_start + 1
    while i <= map_end:
        m = _MAP_ENTRY_RE.match(lines[i])
        entry_indent = _indent_of(lines[i])
        if m and entry_indent > map_indent:
            key = m.group(2)
            chain = _TLS_MATCHER_CHAINS[key]
            end = _block_end(lines, i, entry_indent)
            body = "\n".join(lines[i + 1 : end + 1])
            if (
                key in seen
                or "action:" not in body
                or f"name: {chain}" not in body
                or f"value: {chain}" not in body
            ):
                raise SystemExit(f"unexpected filter_chain_matcher entry for {key!r}")
            seen.add(key)
            out.append(lines[i])
            out.extend(_build_sni_deny_matcher(entry_indent, chain))
            i = end + 1
            continue
        out.append(lines[i])
        i += 1
    if seen != set(_TLS_MATCHER_CHAINS):
        raise SystemExit(f"filter_chain_matcher missing entries: {sorted(set(_TLS_MATCHER_CHAINS) - seen)}")
    out.extend(lines[map_end + 1 :])
    return out


def _format_cidr_range(prefix: str, prefix_len: int) -> str:
    formatted = f'"{prefix}"' if ":" in prefix else prefix
    return f"- {{ address_prefix: {formatted}, prefix_len: {prefix_len} }}"


def _build_public_dns_cache_block(orig_block: list[str]) -> list[str]:
    out = list(orig_block)
    out[0] = re.sub(r"&egress_dns_cache\b", "&egress_public_dns_cache", out[0], count=1)
    name_hits = 0
    ranges_idx: int | None = None
    for idx, line in enumerate(out[1:], start=1):
        if re.match(r"^\s*name:\s*egress_dns_cache\s*(?:#.*)?$", line):
            out[idx] = line.replace("egress_dns_cache", "egress_public_dns_cache", 1)
            name_hits += 1
        elif re.match(r"^\s*ranges:\s*(?:#.*)?$", line):
            ranges_idx = idx
    if name_hits != 1 or ranges_idx is None:
        raise SystemExit("egress_dns_cache block missing name or resolved_address_filter.ranges")

    ranges_indent = _indent_of(out[ranges_idx])
    last_item_idx: int | None = None
    item_indent = ranges_indent
    for j in range(ranges_idx + 1, len(out)):
        s = out[j].strip()
        if not s or s.startswith("#"):
            continue
        ind = _indent_of(out[j])
        if ind < ranges_indent or (ind == ranges_indent and not s.startswith("-")):
            break
        if s.startswith("-"):
            last_item_idx = j
            item_indent = ind
    if last_item_idx is None:
        raise SystemExit("egress_dns_cache resolved_address_filter.ranges has no entries")

    pad = " " * item_indent
    extra = [f"{pad}{_LOTS_RANGES_MARKER}"]
    extra.extend(f"{pad}{_format_cidr_range(p, n)}" for p, n in PUBLIC_EXTRA_DENY_RANGES)
    out[last_item_idx + 1 : last_item_idx + 1] = extra
    return out


def _reconcile_public_dns_cache_block(existing_block: list[str]) -> list[str]:
    out = list(existing_block)
    ranges_idx: int | None = None
    for idx, line in enumerate(out[1:], start=1):
        if re.match(r"^\s*ranges:\s*(?:#.*)?$", line):
            ranges_idx = idx
            break
    if ranges_idx is None:
        raise SystemExit("egress_public_dns_cache block missing resolved_address_filter.ranges")

    ranges_indent = _indent_of(out[ranges_idx])
    ranges_end = ranges_idx
    item_indent = ranges_indent
    marker_idx: int | None = None
    for j in range(ranges_idx + 1, len(out)):
        s = out[j].strip()
        if not s:
            continue
        ind = _indent_of(out[j])
        if ind < ranges_indent or (ind == ranges_indent and not s.startswith("-") and not s.startswith("#")):
            break
        if s == _LOTS_RANGES_MARKER:
            marker_idx = j
        elif s.startswith("-") and marker_idx is None:
            item_indent = ind
        ranges_end = j

    base_end = marker_idx - 1 if marker_idx is not None else ranges_end
    if base_end <= ranges_idx:
        raise SystemExit("egress_public_dns_cache resolved_address_filter.ranges has no base entries")
    # Strip any duplicate entries of PUBLIC_EXTRA_DENY_RANGES from base_lines if marker was absent.
    extra_set = {_format_cidr_range(p, n) for p, n in PUBLIC_EXTRA_DENY_RANGES}
    base_lines = [
        line for line in out[ranges_idx + 1 : base_end + 1]
        if line.strip() not in extra_set and line.strip() != _LOTS_RANGES_MARKER
    ]
    pad = " " * item_indent
    extra = [f"{pad}{_LOTS_RANGES_MARKER}"]
    extra.extend(f"{pad}{_format_cidr_range(p, n)}" for p, n in PUBLIC_EXTRA_DENY_RANGES)
    out[ranges_idx + 1 : ranges_end + 1] = base_lines + extra
    return out


def _reindent_block(block: list[str], old_indent: int, new_indent: int) -> list[str]:
    delta = new_indent - old_indent
    if delta == 0:
        return list(block)
    out: list[str] = []
    for line in block:
        if not line.strip():
            out.append("")
        elif delta > 0:
            out.append((" " * delta) + line)
        else:
            strip = -delta
            out.append(line[strip:] if line.startswith(" " * strip) else line.lstrip(" "))
    return out


def _update_section_owner(
    line: str,
    section_indent: int | None,
    item_indent: int | None,
    owner: str | None,
) -> tuple[int | None, int | None, str | None]:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        return section_indent, item_indent, owner
    indent = _indent_of(line)
    if re.match(r"^(filter_chains|clusters):\s*(?:#.*)?$", stripped):
        return indent, None, None
    if section_indent is not None:
        if indent < section_indent or (indent == section_indent and not stripped.startswith("-")):
            return None, None, None
        if item_indent is None and stripped.startswith("-"):
            item_indent = indent
        if item_indent is not None and indent == item_indent and stripped.startswith("-"):
            m_name = _ITEM_NAME_RE.match(stripped)
            owner = m_name.group(1) if m_name else None
    return section_indent, item_indent, owner


def _rewrite_dns_cache_alias(
    line: str,
    owner: str | None,
    orig_block: list[str] | None,
    anchor_indent: int,
    line_indent: int,
    seen_aliases: set[str],
) -> list[str]:
    if orig_block is None or owner not in _EXPECTED_ALIAS_OWNERS or owner in seen_aliases:
        raise SystemExit(f"unexpected *egress_dns_cache alias in owner={owner!r}")
    seen_aliases.add(owner)
    if owner == "egress_cleartext":
        return _reindent_block(orig_block, anchor_indent, line_indent)
    if owner in _PUBLIC_ALIAS_OWNERS:
        return [line.replace("*egress_dns_cache", "*egress_public_dns_cache", 1)]
    return [line]


def _split_dns_cache_config(lines: list[str]) -> list[str]:
    out: list[str] = []
    section_indent: int | None = None
    item_indent: int | None = None
    owner: str | None = None
    orig_block: list[str] | None = None
    already_split = False
    anchor_indent = 0
    seen_aliases: set[str] = set()

    i = 0
    while i < len(lines):
        line = lines[i]
        section_indent, item_indent, owner = _update_section_owner(
            line, section_indent, item_indent, owner
        )
        m_pub_anchor = _PUBLIC_ANCHOR_RE.match(line)
        if m_pub_anchor:
            if orig_block is not None or already_split or owner != "egress_tls_mitm":
                raise SystemExit(f"unexpected &egress_public_dns_cache anchor in owner={owner!r}")
            already_split = True
            end = _block_end(lines, i, len(m_pub_anchor.group(1)))
            out.extend(_reconcile_public_dns_cache_block(lines[i : end + 1]))
            i = end + 1
            continue
        m_anchor = _ANCHOR_RE.match(line)
        if m_anchor:
            if already_split:
                if owner != "egress_cleartext" or owner in seen_aliases:
                    raise SystemExit(f"unexpected &egress_dns_cache anchor in owner={owner!r}")
                seen_aliases.add(owner)
                out.append(line)
                i += 1
                continue
            if orig_block is not None or owner != "egress_tls_mitm":
                raise SystemExit(f"unexpected &egress_dns_cache anchor in owner={owner!r}")
            anchor_indent = len(m_anchor.group(1))
            end = _block_end(lines, i, anchor_indent)
            orig_block = lines[i : end + 1]
            out.extend(_build_public_dns_cache_block(orig_block))
            i = end + 1
            continue
        m_pub_alias = _PUBLIC_ALIAS_RE.match(line)
        if m_pub_alias:
            if not already_split or owner not in _PUBLIC_ALIAS_OWNERS or owner in seen_aliases:
                raise SystemExit(f"unexpected *egress_public_dns_cache alias in owner={owner!r}")
            seen_aliases.add(owner)
            out.append(line)
            i += 1
            continue
        m_alias = _ALIAS_RE.match(line)
        if m_alias:
            if already_split:
                if owner != "egress_forward_proxy_cleartext" or owner in seen_aliases:
                    raise SystemExit(f"unexpected *egress_dns_cache alias in owner={owner!r}")
                seen_aliases.add(owner)
                out.append(line)
                i += 1
                continue
            out.extend(
                _rewrite_dns_cache_alias(
                    line, owner, orig_block, anchor_indent, len(m_alias.group(1)), seen_aliases
                )
            )
            i += 1
            continue
        out.append(line)
        i += 1

    if orig_block is None and not already_split:
        raise SystemExit("atenet-egress envoy.yaml missing &egress_dns_cache anchor")
    if seen_aliases != _EXPECTED_ALIAS_OWNERS:
        missing = sorted(_EXPECTED_ALIAS_OWNERS - seen_aliases)
        raise SystemExit(f"atenet-egress envoy.yaml missing *egress_dns_cache aliases: {missing}")
    return out


def harden_envoy_yaml(raw: str) -> str:
    if not raw or not isinstance(raw, str):
        raise SystemExit("atenet-egress envoy.yaml must be a non-empty string")
    trailing_nl = "\n" if raw.endswith("\n") else ""
    lines = raw.splitlines()
    lines = _harden_filter_chain_matcher(lines)
    lines = _split_dns_cache_config(lines)
    return "\n".join(lines) + trailing_nl


def cmd_harden_atenet_egress_envoy(args: list[str]) -> None:
    if len(args) != 1:
        raise SystemExit("usage: k8s_helpers.py harden-atenet-egress-envoy <configmap_json|->")
    cm_source = args[0]
    if cm_source == "-":
        cm = json.load(sys.stdin)
    else:
        with open(cm_source, "r", encoding="utf-8") as fh:
            cm = json.load(fh)
    data = dict(cm.get("data") or {})
    raw = data.get("envoy.yaml")
    if not raw:
        raise SystemExit("atenet-egress ConfigMap missing envoy.yaml")

    updated = harden_envoy_yaml(raw)
    if updated == raw:
        return

    meta = cm.get("metadata") or {}
    name, namespace = meta.get("name"), meta.get("namespace")
    if not name or not namespace:
        raise SystemExit("atenet-egress ConfigMap missing metadata.name or metadata.namespace")
    out_meta: dict[str, object] = {"name": name, "namespace": namespace}
    if meta.get("labels"):
        out_meta["labels"] = meta["labels"]
    data["envoy.yaml"] = updated
    out_cm = {
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": out_meta,
        "data": data,
    }
    print(json.dumps(out_cm))
