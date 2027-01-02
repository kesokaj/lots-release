#!/usr/bin/env python3
"""Lots platform stack version lock utility (versions.env).

Invoked by scripts/versions.sh with:
  versions.py ROOT VERSIONS_FILE ENV_LOCKED_DATE [COMMAND [ARGS...]]
"""

import concurrent.futures
import datetime
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

ROOT = ""
DEFAULT_FILE = ""
ENV_LOCKED_DATE = ""

USAGE = """Lots platform stack version lock tool (versions.env)

Usage:
  scripts/versions.sh show [--file PATH]
      Print the lock date and a formatted table of every key/value in versions.env.

  scripts/versions.sh verify [--file PATH]
      Run offline structural checks: valid YYYY-MM-DD lock date, no duplicate or
      secret keys, @sha256: digests on every *_IMAGE, 40-hex commits, 64-hex
      SHA-256 checksums, valid semver tags, and all required platform keys.

  scripts/versions.sh pin [--all] [--dry-run] [--file PATH] [KEY ...]
      Resolve immutable @sha256: multi-arch digests via OCI registry HTTP v2 API
      (with docker buildx imagetools fallback) and write them into versions.env,
      refreshing VERSIONS_LOCKED_DATE to today.
      - Default (no KEY): pins any *_IMAGE missing @sha256: (and empty CILIUM_CLI_LINUX_{AMD64,ARM64}_SHA256 / METRICS_SERVER_COMPONENTS_SHA256 / SUBSTRATE_COMMIT).
      - With KEY...: re-resolves and updates the named keys.
      - With --all: refreshes all *_IMAGE digests and CILIUM_CLI_LINUX_{AMD64,ARM64}_SHA256 / METRICS_SERVER_COMPONENTS_SHA256.

  scripts/versions.sh check [--file PATH]
      Live read-only upstream audit comparing versions.env against upstream
      releases and container registries. Never mutates versions.env."""

EXPECTED_KEYS = (
    "VERSIONS_LOCKED_DATE",
    "KUBERNETES_VERSION",
    "CILIUM_VERSION",
    "CILIUM_CLI_VERSION",
    "CILIUM_CLI_LINUX_AMD64_SHA256",
    "CILIUM_CLI_LINUX_ARM64_SHA256",
    "METRICS_SERVER_VERSION",
    "METRICS_SERVER_COMPONENTS_SHA256",
    "LOCAL_PATH_PROVISIONER_VERSION",
    "LOCAL_PATH_PROVISIONER_IMAGE",
    "LOCAL_PATH_HELPER_IMAGE",
    "GO_VERSION",
    "GO_LINUX_AMD64_SHA256",
    "GO_LINUX_ARM64_SHA256",
    "SUBSTRATE_VERSION",
    "SUBSTRATE_COMMIT",
    "ATEWORKER_MICROVM_IMAGE",
    "KATA_VERSION",
    "KATA_LINUX_AMD64_SHA256",
    "KATA_LINUX_ARM64_SHA256",
    "KATA_SUBSTRATE_LINUX_AMD64_SHA256",
    "KATA_SUBSTRATE_LINUX_ARM64_SHA256",
    "CLOUD_HYPERVISOR_VERSION",
    "CLOUD_HYPERVISOR_LINUX_AMD64_SHA256",
    "CLOUD_HYPERVISOR_LINUX_ARM64_SHA256",
    "SEAWEEDFS_IMAGE",
    "POSTGRES_IMAGE",
    "POSTGRES_ALPINE_IMAGE",
    "ZOT_IMAGE",
    "BUILDKIT_IMAGE",
    "OTEL_COLLECTOR_IMAGE",
    "GRAFANA_IMAGE",
    "LOKI_IMAGE",
    "MIMIR_IMAGE",
    "TEMPO_IMAGE",
    "CADDY_IMAGE",
    "OAUTH2_PROXY_IMAGE",
    "SESSION_IMAGE_TAG",
)
FORBIDDEN_SECRETS = {
    "COOKIE_SECRET",
    "OAUTH_CLIENT_SECRET",
    "IMAGE_PULL_PASSWORD",
    "CLOUDFLARE_API_TOKEN",
    "KUBE_GATEWAY_TOKEN",
    "LOTS_UPDATER_TOKEN",
    "UPDATE_BUNDLE_SIGNING_KEY_FILE",
    "GHCR_TOKEN",
}
CHECKSUM_PIN_KEYS = (
    "CILIUM_CLI_LINUX_AMD64_SHA256",
    "CILIUM_CLI_LINUX_ARM64_SHA256",
    "METRICS_SERVER_COMPONENTS_SHA256",
)
MAX_SHA256SUM_BYTES = 4 * 1024
MAX_MANIFEST_BYTES = 16 * 1024 * 1024
ACCEPT_MANIFESTS = ", ".join(
    (
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    )
)
USER_AGENT = "lots-versions/1.0"
KEY_RE = re.compile(r"^[A-Z][A-Z0-9_]*$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
SEMVER_V_RE = re.compile(r"^v[0-9]+\.[0-9]+\.[0-9]+$")
KATA_VER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
CH_VER_RE = re.compile(r"^v[0-9]+\.[0-9]+(?:\.[0-9]+)?$")
SESSION_TAG_RE = re.compile(r"\Av[1-9][0-9]*\Z")
HEX40_RE = re.compile(r"^[0-9a-f]{40}$")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
PINNED_IMAGE_RE = re.compile(r"^[^\s@]+:[^\s@]+@sha256:[0-9a-f]{64}$")


def parse_file_arg(args):
    path = DEFAULT_FILE
    rest = []
    i = 0
    while i < len(args):
        if args[i] == "--file":
            if i + 1 >= len(args):
                raise SystemExit("error: --file requires a path")
            path = args[i + 1]
            i += 2
        else:
            rest.append(args[i])
            i += 1
    return path, rest


def parse_versions(path):
    if not os.path.isfile(path):
        raise SystemExit(f"error: versions file not found: {path}")
    entries = []
    seen = {}
    errors = []
    with open(path, "r", encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\r\n")
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            if "=" not in line:
                errors.append(f"{path}:{lineno}: expected KEY=VALUE line")
                continue
            key, val = line.split("=", 1)
            if not KEY_RE.fullmatch(key):
                errors.append(f"{path}:{lineno}: invalid key {key!r}")
                continue
            if key in FORBIDDEN_SECRETS:
                errors.append(f"{path}:{lineno}: secret key {key} is forbidden in versions.env")
                continue
            if key in seen:
                errors.append(f"{path}:{lineno}: duplicate key {key} (first seen at line {seen[key]})")
                continue
            seen[key] = lineno
            entries.append((key, val, lineno))
    return entries, dict((k, v) for k, v, _ in entries), errors


def split_image_ref(ref):
    digest = ""
    base = ref
    if "@sha256:" in ref:
        base, d = ref.split("@", 1)
        digest = d
    if ":" not in base.rsplit("/", 1)[-1]:
        raise ValueError(f"image reference has no tag: {ref!r}")
    name, tag = base.rsplit(":", 1)
    parts = name.split("/")
    if len(parts) == 1:
        registry, repo = "docker.io", f"library/{parts[0]}"
    elif "." in parts[0] or ":" in parts[0] or parts[0] == "localhost":
        registry, repo = parts[0], "/".join(parts[1:])
    else:
        registry, repo = "docker.io", name
    return registry, repo, tag, digest, base


def parse_www_authenticate(header):
    if not header or not header.lower().startswith("bearer "):
        return {}
    return dict(re.findall(r'([a-zA-Z0-9_]+)="([^"]*)"', header[7:]))


def http_request(url, method="GET", headers=None, timeout=20):
    req = urllib.request.Request(url, method=method, headers=headers or {})
    return urllib.request.urlopen(req, timeout=timeout)


def resolve_oci_digest_http(registry, repo, tag):
    scheme = "http" if registry.startswith(("127.0.0.1:", "localhost:")) or registry == "localhost" else "https"
    host = "registry-1.docker.io" if registry in ("docker.io", "index.docker.io") else registry
    url = f"{scheme}://{host}/v2/{repo}/manifests/{tag}"
    headers = {"Accept": ACCEPT_MANIFESTS, "User-Agent": USER_AGENT}
    token = None

    for method in ("HEAD", "GET"):
        req_headers = dict(headers)
        if token:
            req_headers["Authorization"] = f"Bearer {token}"
        try:
            with http_request(url, method=method, headers=req_headers) as resp:
                digest = (resp.headers.get("Docker-Content-Digest") or "").strip()
                if DIGEST_RE.fullmatch(digest):
                    return digest
                if method == "GET":
                    body = resp.read()
                    return "sha256:" + hashlib.sha256(body).hexdigest()
        except urllib.error.HTTPError as exc:
            if exc.code == 401 and token is None:
                auth = parse_www_authenticate(exc.headers.get("WWW-Authenticate", ""))
                realm = auth.get("realm")
                if not realm:
                    raise RuntimeError(f"HTTP 401 without bearer realm from {url}") from exc
                parsed_realm = urllib.parse.urlparse(realm)
                reg_host = registry.split(":", 1)[0]
                reg_is_local = reg_host in ("127.0.0.1", "localhost", "::1")
                is_local_http = reg_is_local and parsed_realm.scheme == "http" and parsed_realm.hostname in ("127.0.0.1", "localhost", "::1")
                if parsed_realm.scheme != "https" and not is_local_http:
                    raise RuntimeError(f"refusing non-HTTPS WWW-Authenticate realm: {realm!r}") from exc
                params = {k: auth[k] for k in ("service", "scope") if auth.get(k)}
                tok_url = realm + ("&" if "?" in realm else "?") + urllib.parse.urlencode(params) if params else realm
                with http_request(tok_url, headers={"User-Agent": USER_AGENT}) as tresp:
                    traw = tresp.read(MAX_MANIFEST_BYTES + 1)
                    if len(traw) > MAX_MANIFEST_BYTES:
                        raise RuntimeError(f"token response from {realm} exceeded size limit") from exc
                    tdata = json.loads(traw.decode("utf-8"))
                token = tdata.get("token") or tdata.get("access_token")
                if not token:
                    raise RuntimeError(f"no token returned from {realm}") from exc
                req_headers["Authorization"] = f"Bearer {token}"
                with http_request(url, method=method, headers=req_headers) as resp2:
                    digest = (resp2.headers.get("Docker-Content-Digest") or "").strip()
                    if DIGEST_RE.fullmatch(digest):
                        return digest
                    if method == "GET":
                        return "sha256:" + hashlib.sha256(resp2.read()).hexdigest()
                continue
            if method == "HEAD" and exc.code in (405, 501):
                continue
            raise RuntimeError(f"HTTP {exc.code} from {url}") from exc
    raise RuntimeError(f"failed to resolve digest for {registry}/{repo}:{tag}")


def resolve_oci_digest(ref):
    registry, repo, tag, _, base = split_image_ref(ref)
    try:
        return resolve_oci_digest_http(registry, repo, tag)
    except Exception as http_err:
        docker_bin = shutil.which("docker")
        if docker_bin:
            proc = subprocess.run(
                [docker_bin, "buildx", "imagetools", "inspect", base],
                capture_output=True,
                text=True,
                timeout=30,
            )
            if proc.returncode == 0:
                m = re.search(r"(?m)^Digest:\s+(sha256:[0-9a-f]{64})\s*$", proc.stdout)
                if m:
                    return m.group(1)
        raise RuntimeError(f"cannot resolve {base}: {http_err}") from http_err


GITHUB_TAG_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def github_json(api_path):
    gh_bin = shutil.which("gh")
    if gh_bin:
        proc = subprocess.run([gh_bin, "api", "--", api_path], capture_output=True, text=True, timeout=20)
        if proc.returncode == 0 and proc.stdout.strip():
            return json.loads(proc.stdout)
    url = f"https://api.github.com/{api_path.lstrip('/')}"
    headers = {"Accept": "application/vnd.github+json", "User-Agent": USER_AGENT}
    gh_tok = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if gh_tok:
        headers["Authorization"] = f"Bearer {gh_tok}"
    with http_request(url, headers=headers, timeout=20) as resp:
        return json.loads(resp.read().decode("utf-8"))


def resolve_github_tag_commit(repo, tag):
    if not tag or ".." in tag or not GITHUB_TAG_RE.fullmatch(tag):
        raise RuntimeError(f"invalid GitHub tag name for {repo}: {tag!r}")
    data = github_json(f"repos/{repo}/git/ref/tags/{tag}")
    obj = data.get("object") or {}
    if obj.get("type") == "tag" and obj.get("sha"):
        tag_sha = (obj.get("sha") or "").strip()
        if not HEX40_RE.fullmatch(tag_sha):
            raise RuntimeError(f"unexpected tag object sha for {repo}@{tag}: {tag_sha!r}")
        tag_obj = github_json(f"repos/{repo}/git/tags/{tag_sha}")
        obj = tag_obj.get("object") or {}
    sha = (obj.get("sha") or "").strip()
    if not HEX40_RE.fullmatch(sha):
        raise RuntimeError(f"unexpected commit sha for {repo}@{tag}: {sha!r}")
    return sha


def resolve_cilium_cli_sha256(cilium_cli_ver, arch="amd64"):
    if not cilium_cli_ver or not SEMVER_V_RE.fullmatch(cilium_cli_ver):
        raise RuntimeError(f"invalid CILIUM_CLI_VERSION: {cilium_cli_ver!r}")
    if arch not in ("amd64", "arm64"):
        raise RuntimeError(f"unsupported cilium-cli arch: {arch!r}")
    url = f"https://github.com/cilium/cilium-cli/releases/download/{cilium_cli_ver}/cilium-linux-{arch}.tar.gz.sha256sum"
    with http_request(url, headers={"User-Agent": USER_AGENT}, timeout=20) as resp:
        raw = resp.read(MAX_SHA256SUM_BYTES + 1)
    if len(raw) > MAX_SHA256SUM_BYTES:
        raise RuntimeError(f"sha256sum response from {url} exceeded {MAX_SHA256SUM_BYTES} bytes")
    text = raw.decode("utf-8").strip()
    sha = text.split()[0] if text else ""
    if not HEX64_RE.fullmatch(sha):
        raise RuntimeError(f"unexpected sha256sum from {url}: {text!r}")
    return sha


def resolve_metrics_server_components_sha256(metrics_server_ver):
    if not metrics_server_ver or not SEMVER_V_RE.fullmatch(metrics_server_ver):
        raise RuntimeError(f"invalid METRICS_SERVER_VERSION: {metrics_server_ver!r}")
    url = f"https://github.com/kubernetes-sigs/metrics-server/releases/download/{metrics_server_ver}/components.yaml"
    with http_request(url, headers={"User-Agent": USER_AGENT}, timeout=20) as resp:
        body = resp.read(MAX_MANIFEST_BYTES + 1)
    if len(body) > MAX_MANIFEST_BYTES:
        raise RuntimeError(f"components.yaml response from {url} exceeded {MAX_MANIFEST_BYTES} bytes")
    return hashlib.sha256(body).hexdigest()


def cmd_show(args):
    path, rest = parse_file_arg(args)
    if rest:
        raise SystemExit(f"error: show takes no positional arguments (got {' '.join(rest)})")
    entries, data, errors = parse_versions(path)
    if errors:
        raise SystemExit("\n".join(errors))
    locked = data.get("VERSIONS_LOCKED_DATE") or ENV_LOCKED_DATE or "unknown"
    print(f"Lots platform stack lock ({path})")
    print(f"Locked date: {locked}")
    print()
    width = max((len(k) for k, _, _ in entries), default=10)
    print(f"{'KEY':<{width}}  VALUE")
    print(f"{'-' * width}  {'-' * 40}")
    for key, val, _ in entries:
        print(f"{key:<{width}}  {val}")


def verify_lib_defaults(data, errors):
    lib_path = os.path.join(ROOT, "scripts", "lib.sh")
    if not os.path.isfile(lib_path):
        return
    with open(lib_path, "r", encoding="utf-8") as fh:
        lib_text = fh.read()
    for key in ("SUBSTRATE_VERSION", "SUBSTRATE_COMMIT"):
        m = re.search(rf"(?m)^readonly {key}_DEFAULT=(\S+)$", lib_text)
        if not m:
            errors.append(f"scripts/lib.sh: missing readonly {key}_DEFAULT=...")
        elif key in data and m.group(1) != data[key]:
            errors.append(
                f"scripts/lib.sh: {key}_DEFAULT={m.group(1)} disagrees with versions.env {key}={data[key]}"
            )


def cmd_verify(args):
    path, rest = parse_file_arg(args)
    if rest:
        raise SystemExit(f"error: verify takes no positional arguments (got {' '.join(rest)})")
    entries, data, errors = parse_versions(path)
    for key, val, lineno in entries:
        if not val or any(ch.isspace() for ch in val):
            errors.append(f"{path}:{lineno}: {key} must be a non-empty unspaced value")
        if val.startswith(("'", '"')) or val.endswith(("'", '"')):
            errors.append(f"{path}:{lineno}: {key} must not be quoted")
        if "${" in val or "$(" in val:
            errors.append(f"{path}:{lineno}: {key} must not contain shell expansions")
        if key == "VERSIONS_LOCKED_DATE":
            if not DATE_RE.fullmatch(val):
                errors.append(f"{path}:{lineno}: VERSIONS_LOCKED_DATE={val!r} must match YYYY-MM-DD")
            else:
                try:
                    datetime.date.fromisoformat(val)
                except ValueError:
                    errors.append(f"{path}:{lineno}: VERSIONS_LOCKED_DATE={val!r} is not a valid calendar date")
        elif key.endswith("_IMAGE"):
            if not PINNED_IMAGE_RE.fullmatch(val):
                errors.append(f"{path}:{lineno}: {key}={val!r} must include a tag and @sha256:<64-hex> digest")
        elif key.endswith("_COMMIT"):
            if not HEX40_RE.fullmatch(val):
                errors.append(f"{path}:{lineno}: {key}={val!r} must be a 40-char lowercase hex commit")
        elif key.endswith("_SHA256"):
            if not HEX64_RE.fullmatch(val):
                errors.append(f"{path}:{lineno}: {key}={val!r} must be a 64-char lowercase hex SHA-256")
        elif key in (
            "KUBERNETES_VERSION",
            "CILIUM_VERSION",
            "CILIUM_CLI_VERSION",
            "METRICS_SERVER_VERSION",
            "LOCAL_PATH_PROVISIONER_VERSION",
            "SUBSTRATE_VERSION",
        ):
            if not SEMVER_V_RE.fullmatch(val):
                errors.append(f"{path}:{lineno}: {key}={val!r} must match vX.Y.Z")
        elif key in ("KATA_VERSION", "GO_VERSION"):
            if not KATA_VER_RE.fullmatch(val):
                errors.append(f"{path}:{lineno}: {key}={val!r} must match X.Y.Z")
        elif key == "CLOUD_HYPERVISOR_VERSION":
            if not CH_VER_RE.fullmatch(val):
                errors.append(f"{path}:{lineno}: CLOUD_HYPERVISOR_VERSION={val!r} must match vX.Y[.Z]")
        elif key == "SESSION_IMAGE_TAG":
            if not SESSION_TAG_RE.fullmatch(val):
                errors.append(f"{path}:{lineno}: SESSION_IMAGE_TAG={val!r} must match ^v[1-9][0-9]*$")

    for req in EXPECTED_KEYS:
        if req not in data:
            errors.append(f"{path}: missing required key {req}")

    lpp_ver = data.get("LOCAL_PATH_PROVISIONER_VERSION", "")
    lpp_img = data.get("LOCAL_PATH_PROVISIONER_IMAGE", "")
    if lpp_ver and lpp_img and f":{lpp_ver}@sha256:" not in lpp_img:
        errors.append(
            f"{path}: LOCAL_PATH_PROVISIONER_IMAGE ({lpp_img}) tag does not match LOCAL_PATH_PROVISIONER_VERSION ({lpp_ver})"
        )

    pg_img = data.get("POSTGRES_IMAGE", "")
    pg_alpine = data.get("POSTGRES_ALPINE_IMAGE", "")
    if pg_img and pg_alpine and PINNED_IMAGE_RE.fullmatch(pg_img) and PINNED_IMAGE_RE.fullmatch(pg_alpine):
        _, _, pg_tag, _, _ = split_image_ref(pg_img)
        _, _, pg_alpine_tag, _, _ = split_image_ref(pg_alpine)
        pg_major = pg_tag.split(".", 1)[0]
        alpine_major = pg_alpine_tag.removesuffix("-alpine").split(".", 1)[0]
        if not re.fullmatch(r"[1-9][0-9]*(?:\.[0-9]+)*", pg_tag):
            errors.append(
                f"{path}: POSTGRES_IMAGE tag ({pg_tag}) must be a numeric PostgreSQL release tag"
            )
        elif not re.fullmatch(r"[1-9][0-9]*(?:\.[0-9]+)*-alpine", pg_alpine_tag):
            errors.append(
                f"{path}: POSTGRES_ALPINE_IMAGE tag ({pg_alpine_tag}) must be a numeric -alpine PostgreSQL release tag"
            )
        elif pg_major != alpine_major:
            errors.append(
                f"{path}: POSTGRES_ALPINE_IMAGE tag ({pg_alpine_tag}) major version does not match POSTGRES_IMAGE ({pg_tag})"
            )

    if os.path.abspath(path) == os.path.abspath(DEFAULT_FILE):
        verify_lib_defaults(data, errors)

    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        sys.exit(1)
    print(f"versions.env OK ({len(entries)} keys, locked {data['VERSIONS_LOCKED_DATE']})")


def rewrite_versions_file(path, updates):
    with open(path, "r", encoding="utf-8") as fh:
        lines = fh.readlines()
    out = []
    for raw in lines:
        line = raw.rstrip("\r\n")
        if line and not line.startswith("#") and "=" in line:
            key = line.split("=", 1)[0]
            if key in updates:
                ending = "\r\n" if raw.endswith("\r\n") else "\n"
                out.append(f"{key}={updates[key]}{ending}")
                continue
        out.append(raw)
    orig_mode = stat.S_IMODE(os.stat(path).st_mode)
    parent = os.path.dirname(os.path.abspath(path))
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=parent, prefix=".versions.", suffix=".tmp", delete=False) as fh:
            tmp_path = fh.name
            fh.writelines(out)
        os.chmod(tmp_path, orig_mode)
        os.replace(tmp_path, path)
    except Exception:
        if tmp_path and os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise


def cmd_pin(args):
    path, rest = parse_file_arg(args)
    pin_all = False
    dry_run = False
    target_keys = []
    for tok in rest:
        if tok == "--all":
            pin_all = True
        elif tok == "--dry-run":
            dry_run = True
        elif tok.startswith("-"):
            raise SystemExit(f"error: unknown flag for pin: {tok}")
        else:
            target_keys.append(tok)

    entries, data, errors = parse_versions(path)
    if errors:
        raise SystemExit("\n".join(errors))
    known = set(data.keys())
    pinnable_extra = (*CHECKSUM_PIN_KEYS, "SUBSTRATE_COMMIT")
    for key in target_keys:
        if key not in known:
            raise SystemExit(f"error: unknown key in {path}: {key}")
        if not (key.endswith("_IMAGE") or key in pinnable_extra):
            raise SystemExit(f"error: {key} is not a pinnable image/checksum/commit key")

    if target_keys:
        to_resolve = list(dict.fromkeys(target_keys))
    elif pin_all:
        to_resolve = [k for k, _, _ in entries if k.endswith("_IMAGE") or k in CHECKSUM_PIN_KEYS]
    else:
        to_resolve = []
        for key, val, _ in entries:
            if key.endswith("_IMAGE") and not PINNED_IMAGE_RE.fullmatch(val):
                to_resolve.append(key)
            elif key in CHECKSUM_PIN_KEYS and not HEX64_RE.fullmatch(val):
                to_resolve.append(key)
            elif key == "SUBSTRATE_COMMIT" and not HEX40_RE.fullmatch(val):
                to_resolve.append(key)

    if not to_resolve:
        print(
            "All image entries already have @sha256: digests. "
            "Remove a digest to auto-pin it, or pass KEY... / --all to refresh."
        )
        return

    updates = {}
    for key in to_resolve:
        cur = data[key]
        if key.endswith("_IMAGE"):
            _, _, _, _, base = split_image_ref(cur)
            digest = resolve_oci_digest(cur)
            new_val = f"{base}@{digest}"
        elif key in ("CILIUM_CLI_LINUX_AMD64_SHA256", "CILIUM_CLI_LINUX_ARM64_SHA256"):
            cli_ver = data.get("CILIUM_CLI_VERSION", "")
            if not cli_ver:
                raise SystemExit("error: CILIUM_CLI_VERSION is missing")
            arch = "amd64" if key.endswith("_AMD64_SHA256") else "arm64"
            new_val = resolve_cilium_cli_sha256(cli_ver, arch)
        elif key == "METRICS_SERVER_COMPONENTS_SHA256":
            ms_ver = data.get("METRICS_SERVER_VERSION", "")
            if not ms_ver:
                raise SystemExit("error: METRICS_SERVER_VERSION is missing")
            new_val = resolve_metrics_server_components_sha256(ms_ver)
        elif key == "SUBSTRATE_COMMIT":
            sub_ver = data.get("SUBSTRATE_VERSION", "")
            if not sub_ver:
                raise SystemExit("error: SUBSTRATE_VERSION is missing")
            new_val = resolve_github_tag_commit("agent-substrate/substrate", sub_ver)
        else:
            continue
        if new_val != cur:
            updates[key] = new_val
            print(f"pin {key}: {cur} -> {new_val}")
        else:
            print(f"unchanged {key}: {cur}")

    if not updates:
        print("No changes needed.")
        return

    today = datetime.date.today().isoformat()
    if "VERSIONS_LOCKED_DATE" in data and data["VERSIONS_LOCKED_DATE"] != today:
        updates["VERSIONS_LOCKED_DATE"] = today
        print(f"pin VERSIONS_LOCKED_DATE: {data['VERSIONS_LOCKED_DATE']} -> {today}")

    if dry_run:
        print(f"Dry run: {len(updates)} key(s) would be updated in {path}.")
        return

    rewrite_versions_file(path, updates)
    print(f"Updated {len(updates)} key(s) in {path}. Run `scripts/versions.sh verify` next.")


def parse_semver_tuple(tag):
    m = re.search(r"(\d+)\.(\d+)\.(\d+)", tag)
    return tuple(int(x) for x in m.groups()) if m else None


def latest_github_release(repo, prefix="", filter_fn=None):
    if not filter_fn and not prefix:
        rel = github_json(f"repos/{repo}/releases/latest")
        return rel.get("tag_name", "")
    rels = github_json(f"repos/{repo}/releases?per_page=30")
    candidates = []
    for r in rels:
        if r.get("draft") or r.get("prerelease"):
            continue
        tag = r.get("tag_name", "")
        if prefix and not tag.startswith(prefix):
            continue
        if filter_fn and not filter_fn(tag):
            continue
        ver = parse_semver_tuple(tag)
        if ver:
            candidates.append((ver, tag))
    if not candidates:
        return ""
    candidates.sort(key=lambda item: item[0], reverse=True)
    return candidates[0][1]


def check_image_release(name, data, key, gh_repo, tag_from_release, release_kwargs=None):
    cur = data.get(key, "")
    try:
        registry, repo, cur_tag, cur_digest, _ = split_image_ref(cur)
        rel_tag = latest_github_release(gh_repo, **(release_kwargs or {}))
        want_tag = tag_from_release(rel_tag) if rel_tag else cur_tag
        cand_ref = f"{registry}/{repo}:{want_tag}" if registry != "docker.io" else f"docker.io/{repo}:{want_tag}"
        cand_digest = ""
        try:
            cand_digest = resolve_oci_digest(cand_ref)
        except Exception as derr:
            cand_digest = f"(digest lookup failed: {derr})"
        if want_tag == cur_tag:
            status = "UP-TO-DATE" if cand_digest == cur_digest else "DIGEST-DRIFT"
        else:
            status = "UPDATE-AVAILABLE"
        note = cand_digest if status != "UP-TO-DATE" else "-"
        return (name, cur_tag, want_tag, status, note)
    except Exception as exc:
        return (name, cur, "?", "ERROR", str(exc))


def check_moving_image(name, data, key, tag_label=None):
    cur = data.get(key, "")
    try:
        _, _, cur_tag, cur_digest, _ = split_image_ref(cur)
        display = tag_label(cur_tag) if tag_label else name
        cand_digest = resolve_oci_digest(cur)
        if cand_digest == cur_digest:
            return (display, f"{cur_tag} ({cur_digest[7:19]})", f"{cur_tag} ({cand_digest[7:19]})", "UP-TO-DATE", "-")
        return (display, f"{cur_tag} ({cur_digest[7:19]})", f"{cur_tag} ({cand_digest[7:19]})", "DIGEST-DRIFT", cand_digest)
    except Exception as exc:
        return (name, cur, "?", "ERROR", str(exc))


def check_simple_release(name, data, key, gh_repo, update_note="-"):
    cur = data.get(key, "")
    try:
        latest = latest_github_release(gh_repo)
        status = "UP-TO-DATE" if latest == cur else "UPDATE-AVAILABLE"
        note = update_note if status != "UP-TO-DATE" else "-"
        return (name, cur, latest or "?", status, note)
    except Exception as exc:
        return (name, cur, "?", "ERROR", str(exc))


def check_kubernetes(data):
    cur = data.get("KUBERNETES_VERSION", "")
    minor = ".".join(cur.split(".")[:2]) if cur.startswith("v") else "v1.37"
    try:
        latest_k8s = latest_github_release("kubernetes/kubernetes", filter_fn=lambda t: t.startswith(minor + "."))
        want = latest_k8s or cur
        status = "UP-TO-DATE" if want == cur else "UPDATE-AVAILABLE"
        note = "-" if status == "UP-TO-DATE" else f"pkgs.k8s.io/core:/stable:/{minor}/deb/"
        return (f"Kubernetes ({minor}.x)", cur, want, status, note)
    except Exception as exc:
        return (f"Kubernetes ({minor}.x)", cur, "?", "ERROR", str(exc))


def check_substrate(data):
    cur_ver = data.get("SUBSTRATE_VERSION", "")
    cur_sha = data.get("SUBSTRATE_COMMIT", "")
    try:
        latest = latest_github_release("agent-substrate/substrate")
        latest_sha = resolve_github_tag_commit("agent-substrate/substrate", latest) if latest else ""
        if latest == cur_ver and latest_sha == cur_sha:
            return ("Agent Substrate", f"{cur_ver} ({cur_sha[:12]})", f"{latest} ({latest_sha[:12]})", "UP-TO-DATE", "-")
        return (
            "Agent Substrate",
            f"{cur_ver} ({cur_sha[:12]})",
            f"{latest} ({latest_sha[:12]})",
            "UPDATE-AVAILABLE",
            f"commit={latest_sha}",
        )
    except Exception as exc:
        return ("Agent Substrate", cur_ver, "?", "ERROR", str(exc))


def check_tempo(data):
    cur = data.get("TEMPO_IMAGE", "")
    try:
        _, _, cur_tag, cur_digest, _ = split_image_ref(cur)
        latest_3x = latest_github_release("grafana/tempo", filter_fn=lambda t: t.startswith("v3."))
        latest_all = latest_github_release("grafana/tempo")
        want_tag = latest_3x.lstrip("v") if latest_3x else cur_tag
        if not KATA_VER_RE.fullmatch(want_tag):
            raise RuntimeError(f"invalid Tempo release tag {want_tag!r}")
        cand_digest = ""
        lookup_failed = False
        try:
            cand_digest = resolve_oci_digest(f"docker.io/grafana/tempo:{want_tag}")
        except Exception as derr:
            lookup_failed = True
            cand_digest = f"(digest lookup failed: {derr})"
        if lookup_failed:
            status = "ERROR"
        elif want_tag == cur_tag:
            status = "UP-TO-DATE" if cand_digest == cur_digest else "DIGEST-DRIFT"
        else:
            status = "UPDATE-AVAILABLE"
        notes = []
        if status != "UP-TO-DATE":
            notes.append(cand_digest)
        if latest_all and latest_all.startswith("v") and not latest_all.startswith("v3."):
            latest_ver = parse_semver_tuple(latest_all)
            if latest_ver and latest_ver[0] > 3:
                notes.append(f"{latest_all} exists (major migration)")
        return ("Tempo (3.x)", cur_tag, want_tag, status, "; ".join(notes) if notes else "-")
    except Exception as exc:
        return ("Tempo (3.x)", cur, "?", "ERROR", str(exc))


def cmd_check(args):
    path, rest = parse_file_arg(args)
    if rest:
        raise SystemExit(f"error: check takes no positional arguments (got {' '.join(rest)})")
    _, data, errors = parse_versions(path)
    if errors:
        raise SystemExit("\n".join(errors))

    tasks = [
        lambda: check_kubernetes(data),
        lambda: check_simple_release("Cilium", data, "CILIUM_VERSION", "cilium/cilium"),
        lambda: check_simple_release("Cilium CLI", data, "CILIUM_CLI_VERSION", "cilium/cilium-cli"),
        lambda: check_simple_release("metrics-server", data, "METRICS_SERVER_VERSION", "kubernetes-sigs/metrics-server"),
        lambda: check_image_release(
            "local-path-provisioner",
            data,
            "LOCAL_PATH_PROVISIONER_IMAGE",
            "rancher/local-path-provisioner",
            lambda t: t,
        ),
        lambda: check_moving_image("local-path helper (busybox)", data, "LOCAL_PATH_HELPER_IMAGE"),
        lambda: check_substrate(data),
        lambda: check_image_release(
            "Substrate microVM worker",
            data,
            "ATEWORKER_MICROVM_IMAGE",
            "agent-substrate/substrate",
            lambda t: t,
        ),
        lambda: check_simple_release(
            "Kata Containers",
            data,
            "KATA_VERSION",
            "kata-containers/kata-containers",
            "coupled to SUBSTRATE_VERSION",
        ),
        lambda: check_simple_release(
            "Cloud Hypervisor",
            data,
            "CLOUD_HYPERVISOR_VERSION",
            "cloud-hypervisor/cloud-hypervisor",
            "coupled to SUBSTRATE_VERSION",
        ),
        lambda: check_image_release("SeaweedFS", data, "SEAWEEDFS_IMAGE", "seaweedfs/seaweedfs", lambda t: t.lstrip("v")),
        lambda: check_moving_image("PostgreSQL", data, "POSTGRES_IMAGE", tag_label=lambda t: f"PostgreSQL ({t})"),
        lambda: check_moving_image(
            "PostgreSQL Alpine",
            data,
            "POSTGRES_ALPINE_IMAGE",
            tag_label=lambda t: f"PostgreSQL Alpine ({t.removesuffix('-alpine')})",
        ),
        lambda: check_image_release("Zot", data, "ZOT_IMAGE", "project-zot/zot", lambda t: t),
        lambda: check_image_release(
            "OTel Collector Contrib",
            data,
            "OTEL_COLLECTOR_IMAGE",
            "open-telemetry/opentelemetry-collector-releases",
            lambda t: t.lstrip("v"),
        ),
        lambda: check_image_release("Grafana", data, "GRAFANA_IMAGE", "grafana/grafana", lambda t: t.lstrip("v")),
        lambda: check_image_release("Loki", data, "LOKI_IMAGE", "grafana/loki", lambda t: t.lstrip("v")),
        lambda: check_image_release(
            "Mimir",
            data,
            "MIMIR_IMAGE",
            "grafana/mimir",
            lambda t: t.removeprefix("mimir-"),
            {"prefix": "mimir-"},
        ),
        lambda: check_tempo(data),
        lambda: check_image_release("Caddy", data, "CADDY_IMAGE", "caddyserver/caddy", lambda t: f"{t.lstrip('v')}-alpine"),
        lambda: check_image_release("oauth2-proxy", data, "OAUTH2_PROXY_IMAGE", "oauth2-proxy/oauth2-proxy", lambda t: t),
    ]

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        futures = [pool.submit(fn) for fn in tasks]
        rows = [f.result() for f in futures]

    headers = ("COMPONENT", "LOCKED", "UPSTREAM LATEST", "STATUS", "CANDIDATE DIGEST / NOTES")
    widths = [max(len(headers[i]), *(len(r[i]) for r in rows)) for i in range(4)]
    print(f"Lots platform stack upstream audit (locked {data.get('VERSIONS_LOCKED_DATE', 'unknown')})")
    print()
    print(
        f"{headers[0]:<{widths[0]}}  {headers[1]:<{widths[1]}}  "
        f"{headers[2]:<{widths[2]}}  {headers[3]:<{widths[3]}}  {headers[4]}"
    )
    print(f"{'-' * widths[0]}  {'-' * widths[1]}  {'-' * widths[2]}  {'-' * widths[3]}  {'-' * 32}")
    for row in rows:
        print(
            f"{row[0]:<{widths[0]}}  {row[1]:<{widths[1]}}  "
            f"{row[2]:<{widths[2]}}  {row[3]:<{widths[3]}}  {row[4]}"
        )
    print()
    print("Read-only audit complete (versions.env unchanged). Follow docs/versions.md to upgrade.")


def main(argv):
    global ROOT, DEFAULT_FILE, ENV_LOCKED_DATE
    if len(argv) < 4:
        if len(argv) >= 2 and argv[1] in ("-h", "--help", "help"):
            print(USAGE)
            return
        raise SystemExit("usage: versions.py ROOT VERSIONS_FILE LOCKED_DATE [COMMAND [ARGS...]]")

    ROOT = argv[1]
    DEFAULT_FILE = argv[2]
    ENV_LOCKED_DATE = argv[3]
    cmd = argv[4] if len(argv) > 4 else "help"
    args = argv[5:]

    if cmd in ("-h", "--help", "help"):
        print(USAGE)
        return

    dispatch = {
        "show": cmd_show,
        "verify": cmd_verify,
        "pin": cmd_pin,
        "check": cmd_check,
    }
    if cmd not in dispatch:
        raise SystemExit(f"error: unknown command: {cmd} (run scripts/versions.sh help)")
    dispatch[cmd](args)


if __name__ == "__main__":
    main(sys.argv)
