# shellcheck shell=bash
# Shared helpers for Lots operational scripts. Usage:
#
#   source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
#
# Configuration precedence: CLI env vars > config.env > stack.env > versions.env.
# Capture a helper that can fail with `var="$(...)"`, never `local var="$(...)"`,
# because `local` hides non-zero exit status from `set -e`.

# Scripts use ${var,,}, mapfile, and empty arrays under set -u, which require
# bash 4.4. macOS ships bash 3.2 at /bin/bash, so this check runs first using
# bash 3.2-safe syntax only.
readonly MIN_BASH_VERSION=4.4

# bash_supports MAJOR MINOR succeeds when bash MAJOR.MINOR >= MIN_BASH_VERSION.
bash_supports() {
  local major="${MIN_BASH_VERSION%%.*}" minor="${MIN_BASH_VERSION#*.}"
  (($1 > major || ($1 == major && $2 >= minor)))
}

if ! bash_supports "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"; then
  printf 'error: Lots needs bash %s or later. On macOS: brew install bash, then put it first on PATH.\n' \
    "${MIN_BASH_VERSION}" >&2
  exit 1
fi

if [[ -t 2 ]]; then
  _bold=$'\033[1m' _red=$'\033[31m' _yellow=$'\033[33m' _reset=$'\033[0m'
else
  _bold='' _red='' _yellow='' _reset=''
fi

# log prints a step line in bold.
log() { printf '%s==> %s%s\n' "${_bold}" "$*" "${_reset}" >&2; }

# note prints an indented detail line under the current step.
note() { printf '    %s\n' "$*" >&2; }

warn() { printf '%swarning:%s %s\n' "${_yellow}" "${_reset}" "$*" >&2; }

die() {
  printf '%serror:%s %s\n' "${_red}" "${_reset}" "$*" >&2
  exit 1
}

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Upstream checkouts, built CLIs, and caches live outside the source tree.
# LOTS_CACHE overrides the location.
BUILD_DIR="${LOTS_CACHE:-${XDG_CACHE_HOME:-${HOME}/.cache}/lots}"
readonly ROOT BUILD_DIR
export ROOT BUILD_DIR

# Fallback defaults used only when ${ROOT}/versions.env is absent (for example
# in isolated unit-test temp directories). Real checkouts load locked versions
# from ${ROOT}/versions.env via load_versions, and scripts/versions.sh verify
# enforces that these match versions.env.
# shellcheck disable=SC2034 # referenced by operational scripts that source lib.sh
readonly SUBSTRATE_VERSION_DEFAULT=v1.1.0
# shellcheck disable=SC2034 # referenced by operational scripts that source lib.sh
readonly SUBSTRATE_COMMIT_DEFAULT=16a64bfcacc70d0c151d3a4be810fe87632f34a5

# Secret settings that must never appear in committed versions.env or stack.env
# and must never leak into shell variables or child environments automatically.
readonly -a SECRET_SETTINGS=(
  COOKIE_SECRET
  OAUTH_CLIENT_SECRET
  IMAGE_PULL_PASSWORD
  CLOUDFLARE_API_TOKEN
  KUBE_GATEWAY_TOKEN
  LOTS_UPDATER_TOKEN
  UPDATE_BUNDLE_SIGNING_KEY_FILE
  GHCR_TOKEN
)

# Tracks keys populated by load_versions or load_stack so config_value never
# mistakes a file-loaded default for an explicit CLI environment override.
declare -gA _config_file_defaults=()

_is_secret_key() {
  local want="$1" s
  for s in "${SECRET_SETTINGS[@]}"; do
    [[ "${want}" == "${s}" ]] && return 0
  done
  return 1
}

_is_nonpath_secret_key() {
  local want="$1"
  _is_secret_key "${want}" && [[ "${want}" != *_FILE ]]
}

_expand_leading_tilde() {
  local val="$1"
  if [[ -n "${HOME:-}" && ("${val}" == \~ || "${val}" == \~/*) ]]; then
    local home="${HOME%/}"
    if [[ "${val}" == \~ ]]; then
      printf '%s' "${home:-/}"
    else
      printf '%s' "${home}${val#\~}"
    fi
  else
    printf '%s' "${val}"
  fi
}

_clean_env_value() {
  local val="$1" expand_tilde="${2:-1}"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  if [[ ${#val} -ge 2 && "${val:0:1}" == '"' && "${val: -1}" == '"' ]]; then
    val="${val:1:${#val}-2}"
  elif [[ ${#val} -ge 2 && "${val:0:1}" == "'" && "${val: -1}" == "'" ]]; then
    val="${val:1:${#val}-2}"
  else
    val="${val%%[[:space:]]#*}"
    val="${val%"${val##*[![:space:]]}"}"
  fi
  if ((expand_tilde)); then
    _expand_leading_tilde "${val}"
  else
    printf '%s' "${val}"
  fi
}

# _env_file_value FILE NAME prints NAME from FILE without executing shell code
# or expanding variables. Leading ~/ expands to ${HOME}/ for non-password keys.
_env_file_value() {
  local file="$1" want="$2" line key raw_val result="" expand_tilde=1
  if _is_nonpath_secret_key "${want}"; then
    expand_tilde=0
  fi
  [[ -f "${file}" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -n "${line}" && "${line}" != \#* ]] || continue
    if [[ "${line}" == export[[:space:]]* ]]; then
      line="${line#export}"
      line="${line#"${line%%[![:space:]]*}"}"
    fi
    [[ "${line}" == *=* ]] || continue
    key="${line%%=*}"
    key="${key%"${key##*[![:space:]]}"}"
    [[ "${key}" == "${want}" ]] || continue
    raw_val="${line#*=}"
    result="$(_clean_env_value "${raw_val}" "${expand_tilde}")"
  done <"${file}"
  if [[ -n "${result}" ]]; then
    printf '%s\n' "${result}"
  fi
}

# versions_file_value NAME prints NAME from ${ROOT}/versions.env when present,
# never returning any key listed in SECRET_SETTINGS.
versions_file_value() {
  local want="$1"
  if _is_secret_key "${want}"; then
    return 0
  fi
  _env_file_value "${ROOT}/versions.env" "${want}"
}

_load_defaults_file() {
  local file="$1" line key val override=""
  [[ -f "${file}" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -n "${line}" && "${line}" != \#* ]] || continue
    if [[ "${line}" == export[[:space:]]* ]]; then
      line="${line#export}"
      line="${line#"${line%%[![:space:]]*}"}"
    fi
    [[ "${line}" == *=* ]] || continue
    key="${line%%=*}"
    key="${key%"${key##*[![:space:]]}"}"
    [[ "${key}" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "${file}: invalid key ${key}"
    if _is_secret_key "${key}"; then
      die "${file}: secret key ${key} is forbidden in ${file##*/}"
    fi
    if [[ -n "${!key:-}" && -z "${_config_file_defaults[${key}]:-}" ]]; then
      continue
    fi
    val="$(_clean_env_value "${line#*=}")"
    override=""
    if [[ -f "${ROOT}/config.env" ]]; then
      override="$(_env_file_value "${ROOT}/config.env" "${key}")"
    fi
    _config_file_defaults["${key}"]=1
    printf -v "${key}" '%s' "${override:-${val}}"
  done <"${file}"
}

# load_versions loads committed version locks from ${ROOT}/versions.env without
# overwriting CLI env vars or loading secrets.
load_versions() {
  _load_defaults_file "${ROOT}/versions.env"
}

# load_stack loads committed non-secret defaults from ${ROOT}/stack.env without
# overwriting CLI env vars or config.env overrides, and refuses secret keys.
load_stack() {
  _load_defaults_file "${ROOT}/stack.env"
}

# config_value NAME resolves NAME using CLI > config.env > stack.env > versions.env,
# expanding leading ~/ to ${HOME}/ and refusing secrets from committed files.
config_value() {
  local name="$1" val=""
  if [[ -n "${!name:-}" && -z "${_config_file_defaults[${name}]:-}" ]]; then
    if _is_nonpath_secret_key "${name}"; then
      val="${!name}"
    else
      val="$(_expand_leading_tilde "${!name}")"
    fi
    printf '%s\n' "${val}"
    return 0
  fi
  val="$(_env_file_value "${ROOT}/config.env" "${name}")"
  if [[ -n "${val}" ]]; then
    printf '%s\n' "${val}"
    return 0
  fi
  if _is_secret_key "${name}"; then
    return 0
  fi
  val="$(_env_file_value "${ROOT}/stack.env" "${name}")"
  if [[ -n "${val}" ]]; then
    printf '%s\n' "${val}"
    return 0
  fi
  versions_file_value "${name}"
}

load_versions
load_stack

# require_cmd fails with one message listing every missing tool.
require_cmd() {
  local cmd missing=()
  for cmd in "$@"; do
    command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
  done
  ((${#missing[@]} == 0)) || die "missing tools: ${missing[*]}"
}

# sha256_hex FILE prints the lowercase hex SHA-256 of FILE, or stdin for -.
sha256_hex() {
  local file="$1" sum
  [[ "${file}" != - ]] || file=/dev/stdin
  if command -v sha256sum >/dev/null 2>&1; then
    sum="$(sha256sum <"${file}")" || die "cannot hash $1"
  elif command -v shasum >/dev/null 2>&1; then
    sum="$(shasum -a 256 <"${file}")" || die "cannot hash $1"
  else
    die "missing tools: sha256sum or shasum"
  fi
  sum="${sum%% *}"
  [[ "${sum}" =~ ^[0-9a-f]{64}$ ]] || die "cannot hash $1: the hash tool printed ${sum}"
  printf '%s\n' "${sum}"
}

# hmac_sha256_hex KEY prints lowercase hex HMAC-SHA256 under 64-hex ASCII KEY
# over stdin without placing KEY on any command line.
hmac_sha256_hex() {
  local key="$1" ipad="" opad="" inner digest="" c i
  [[ "${key}" =~ ^[0-9a-f]{64}$ ]] || die "hmac_sha256_hex: the key is not 64 lowercase hex characters"
  for ((i = 0; i < 64; i++)); do
    printf -v c '%d' "'${key:i:1}"
    printf -v ipad '%s\\x%02x' "${ipad}" $((c ^ 0x36))
    printf -v opad '%s\\x%02x' "${opad}" $((c ^ 0x5c))
  done
  inner="$({ printf '%b' "${ipad}" && cat; } | sha256_hex -)" || die "hmac_sha256_hex: cannot hash the message"
  for ((i = 0; i < 64; i += 2)); do digest+="\\x${inner:i:2}"; done
  { printf '%b' "${opad}" && printf '%b' "${digest}"; } | sha256_hex -
}

# require_substrate_commit COMMIT dies unless COMMIT equals SUBSTRATE_COMMIT.
require_substrate_commit() {
  [[ "$1" == "${SUBSTRATE_COMMIT}" ]] ||
    die "tag ${SUBSTRATE_VERSION} of Agent Substrate is commit ${1:-none}, not SUBSTRATE_COMMIT ${SUBSTRATE_COMMIT}. Check SUBSTRATE_VERSION and SUBSTRATE_COMMIT in versions.env or config.env"
}

# render DIR VAR... runs envsubst on a temp copy of DIR's top-level tree for
# only the named variables, then prints `kubectl kustomize DIR`.
render() {
  local dir="$1" top="${1%%/*}" var vars="" tmp file out
  shift
  for var in "$@"; do
    [[ -n "${!var:-}" ]] || die "render ${dir}: ${var} is empty"
    export "${var?}"
    vars+="\${${var}} "
  done
  tmp="$(mktemp -d)" || die "render ${dir}: mktemp failed"
  if ! cp -R "${ROOT}/${top}" "${tmp}/${top}"; then
    rm -rf "${tmp}"
    die "render ${dir}: cannot copy ${ROOT}/${top}"
  fi
  while IFS= read -r -d '' file; do
    if ! envsubst "${vars}" <"${file}" >"${file}.subst"; then
      rm -rf "${tmp}"
      die "render ${dir}: envsubst failed"
    fi
    mv "${file}.subst" "${file}"
  done < <(find "${tmp}" -type f -name '*.yaml' -print0)
  if ! out="$(kubectl kustomize "${tmp}/${dir}")"; then
    rm -rf "${tmp}"
    die "render ${dir}: kubectl kustomize failed"
  fi
  rm -rf "${tmp}"
  if grep -qE '\$\{[A-Z][A-Z0-9_]*\}' <<<"${out}"; then
    die "render ${dir}: unsubstituted $(grep -oE '\$\{[A-Z][A-Z0-9_]*\}' <<<"${out}" | sort -u | tr '\n' ' ')"
  fi
  printf '%s\n' "${out}"
}
