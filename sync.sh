#!/usr/bin/env bash
set -euo pipefail

# defaults
VERSION='v2026.01.04'
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_PATH="${CONFIG_PATH:-$SCRIPT_DIR/sync.config.json}"
RSYNC_DEBUG="${RSYNC_DEBUG:-}"

# helpers for logging
RESET=$'\033[0m'
GRAY=$'\033[90m'
BOLD=$'\033[1m'
BOLD_RED=$'\033[1;31m'
BOLD_YELLOW=$'\033[1;33m'
BOLD_BLUE=$'\033[1;34m'
_timestamp() { gdate -u +"%Y-%m-%dT%H:%M:%S.%3NZ"; }
_timestamp_safe() { tr -c 'A-Za-z0-9_-' '-' <<<"$(_timestamp)"; }
_log() { local level="$1" color="$2" && shift 2 && printf '%s %s%s\n' "${color}$(_timestamp) [${level}]" "$*" "${RESET}"; }
log_info() { _log 'INFO_' "$BOLD" "$@"; }
log_warn() { _log 'WARN_' "$BOLD_YELLOW" "$@"; }
log_error() { _log 'ERROR' "$BOLD_RED" "$@" >&2; }
log_fatal() { _log 'FATAL' "$BOLD_RED" "$@" >&2 && exit 1; }
log_split() { printf '%s\n' '################################################################################'; }
log_banner() { printf '%s' "$BOLD_BLUE" && log_split && echo "# $*" && log_split && printf '%s' "$RESET"; }
log_standout() { tput smso && printf '%s' "$*" && tput rmso; }

# helpers for dependency
_check() { command -v "$1" >/dev/null 2>&1 || log_fatal "'$1' not found, see '--help'."; }
check_gdate() { _check gdate; }
check_jq() { _check jq; }
check_rsync() {
    _check rsync
    local ver
    ver="$(LC_ALL=C rsync --version 2>/dev/null | awk 'BEGIN{IGNORECASE=1} /^[[:space:]]*rsync[[:space:]]+version[[:space:]]/ {print $3; exit}' || true)"
    [[ -n "${ver}" ]] || log_fatal 'rsync version >= 3 required, failed to parse rsync version.'
    [[ "${ver%%.*}" -ge 3 ]] || log_fatal "rsync version >= 3 required, found $ver"
}

# helpers for config file
validate_config() {
    [[ -f "${CONFIG_PATH}" ]] || log_fatal "Config file not found: ${CONFIG_PATH}"
    jq -e . "${CONFIG_PATH}" >/dev/null 2>&1 || log_fatal "Invalid JSON in config file: ${CONFIG_PATH}"
}

print_json_template() {
    cat <<EOF
{
    "<preset_to_exclude>": [
        {
            "SRC_ROOT": "</src/root>",
            "DST_ROOT": "</dst/root>",
            "RSYNC_FILTERS": [
                "- ._*",
                "- .DS_Store",
                "- node_modules/",
                "- node_modules/***"
            ]
        }
    ],
    "<preset_to_include>": [
        {
            "SRC_ROOT": "</src/root>",
            "DST_ROOT": "</dst/root>",
            "RSYNC_FILTERS": [
                "- ._*",
                "- .DS_Store",
                "+ /foo/",
                "+ /foo/bar-*/***",
                "- *"
            ]
        }
    ]
}
EOF
}

print_usage() {
    log_banner "Usage (${VERSION})"
    cat <<EOF
${BOLD}Description:${RESET}
  Synchronize files and directories between locations.

${BOLD}Prerequisites:${RESET}
  ${BOLD}\$${RESET} brew install coreutils jq rsync

${BOLD}Config file at ${CONFIG_PATH} like:${RESET}
${GRAY}$(print_json_template)${RESET}

${BOLD}Usage:${RESET}
  ${BOLD}\$${RESET} ${0} --help     ${GRAY}# Print usage${RESET}
  ${BOLD}\$${RESET} ${0} --version  ${GRAY}# Print version${RESET}
  ${BOLD}\$${RESET} ${0} --list     ${GRAY}# List all presets${RESET}
  ${BOLD}\$${RESET} ${0} --preset <preset_name>                ${GRAY}# Run a specific preset${RESET}
  ${BOLD}\$${RESET} ${0} --preset <preset_name> 1>/dev/null    ${GRAY}# Suppress output${RESET}
  ${BOLD}\$${RESET} yes | ${0} --preset <preset_name>          ${GRAY}# Skip confirmation${RESET}

EOF
}

print_version() {
    printf '%s\n' "${VERSION}"
}

list_presets() {
    log_banner "Config file at ${CONFIG_PATH}"
    jq -r . "${CONFIG_PATH}"
    log_banner 'List of presets'
    jq -r 'keys_unsorted[] | "- " + .' "${CONFIG_PATH}"
}

_jq_ruleset() { jq -r --arg p "${PRESET_NAME}" --arg i "$1" ".[\$p][\$i|tonumber].$2 // empty" "${CONFIG_PATH}"; }

_make_filter_file() {
    local ruleset_idx="$1"
    local tmp
    tmp="$(mktemp)"

    # RSYNC_FILTERS-only mode:
    # - Each ruleset must provide RSYNC_FILTERS as an array of rsync filter rules (strings).
    # - We write it verbatim (order matters: first match wins).
    # - Caller is responsible for cleanup (rm -f).
    jq -e --arg p "${PRESET_NAME}" --arg i "${ruleset_idx}" '.[$p][$i|tonumber].RSYNC_FILTERS | type == "array"' "${CONFIG_PATH}" >/dev/null 2>&1 ||
        log_fatal "Missing RSYNC_FILTERS (array) for preset '${PRESET_NAME}' ruleset #${ruleset_idx}"

    jq -r --arg p "${PRESET_NAME}" --arg i "${ruleset_idx}" '.[$p][$i|tonumber].RSYNC_FILTERS[]' "${CONFIG_PATH}" >"${tmp}"

    # Best-effort guardrails (warn only): these are common foot-guns.
    # grep -qE '^[[:space:]]*-[[:space:]]+\*$' "${tmp}" || log_warn "RSYNC_FILTERS missing '- *' (preset '${PRESET_NAME}' ruleset #${ruleset_idx}): may sync more than expected."
    # grep -qE '^[[:space:]]*-[[:space:]]+\._\*([[:space:]]*)$' "${tmp}" || log_warn "RSYNC_FILTERS missing '- ._*' (preset '${PRESET_NAME}' ruleset #${ruleset_idx}): AppleDouble may be synced."
    # grep -qE '^[[:space:]]*-[[:space:]]+\.DS_Store([[:space:]]*)$' "${tmp}" || log_warn "RSYNC_FILTERS missing '- .DS_Store' (preset '${PRESET_NAME}' ruleset #${ruleset_idx})."

    printf '%s' "${tmp}"
}

run_rsync_one_way() {
    local src_root="$1" dst_root="$2" filter_file="$3" dry_run="${4:-1}"

    [[ -d "${src_root}" ]] || log_fatal "SRC_ROOT does not exist or is not a directory: ${src_root}"
    [[ -d "${dst_root}" ]] || log_fatal "DST_ROOT does not exist or is not a directory: ${dst_root}"

    local rsync_args=(-a --update --human-readable --itemize-changes --progress --filter="merge ${filter_file}")
    [[ -z "${RSYNC_DEBUG}" ]] || rsync_args+=(--debug=FILTER)
    [[ "${dry_run}" -eq 1 ]] && rsync_args+=(--dry-run)

    log_info "rsync: ${src_root} -> ${dst_root} (dry-run=${dry_run})"
    rsync "${rsync_args[@]}" "${src_root%/}/" "${dst_root%/}/"
}

run_rsync_two_way() {
    local ruleset_idx="$1" dry_run="${2:-1}"

    local src_root dst_root filter_file
    src_root="$(_jq_ruleset "${ruleset_idx}" 'SRC_ROOT')"
    dst_root="$(_jq_ruleset "${ruleset_idx}" 'DST_ROOT')"
    filter_file="$(_make_filter_file "${ruleset_idx}")"

    run_rsync_one_way "${src_root}" "${dst_root}" "${filter_file}" "${dry_run}"
    run_rsync_one_way "${dst_root}" "${src_root}" "${filter_file}" "${dry_run}"

    rm -f "${filter_file}" || true
}

run_preset() {
    jq -e --arg p "${PRESET_NAME}" 'has($p) and (.[$p] | type == "array")' "${CONFIG_PATH}" >/dev/null 2>&1 || log_fatal "Preset not found: ${PRESET_NAME}"

    local ruleset_count i
    ruleset_count="$(jq -r --arg p "${PRESET_NAME}" '.[$p] | length' "${CONFIG_PATH}")"

    # verify SRC_ROOT and DST_ROOT for each ruleset
    for ((i = 0; i < ruleset_count; i++)); do
        local src_root dst_root
        src_root="$(_jq_ruleset "${i}" 'SRC_ROOT')"
        dst_root="$(_jq_ruleset "${i}" 'DST_ROOT')"
        [[ -n "${src_root}" ]] || log_fatal "Missing SRC_ROOT for preset '${PRESET_NAME}' ruleset #${i}"
        [[ -n "${dst_root}" ]] || log_fatal "Missing DST_ROOT for preset '${PRESET_NAME}' ruleset #${i}"
        [[ -d "${src_root}" ]] || log_fatal "SRC_ROOT does not exist or is not a directory: ${src_root} (ruleset #${i})"
        [[ -d "${dst_root}" ]] || log_fatal "DST_ROOT does not exist or is not a directory: ${dst_root} (ruleset #${i})"
    done

    # rsync (dry-run)
    log_banner "Preset: ${PRESET_NAME} (dry-run)"
    for ((i = 0; i < ruleset_count; i++)); do run_rsync_two_way "${i}" 1; done
    log_warn "Proceed? (y/N)"

    # get user confirmation
    local ans=''
    IFS= read -r ans || true
    if [[ -t 0 ]]; then
        [[ "${ans}" =~ ^[Yy]$ ]] || { log_warn 'Aborted by user.' && return 0; }
    else
        [[ "${ans}" =~ ^[Yy] ]] || { log_warn "Non-interactive: pass 'yes | ${0} --preset ${PRESET_NAME}' to proceed." && return 0; }
    fi
    log_info "Confirmed by user."

    # rsync (not dry-run)
    log_banner "Preset: ${PRESET_NAME}"
    time for ((i = 0; i < ruleset_count; i++)); do run_rsync_two_way "${i}" 0; done
}

prerequisites() {
    check_gdate
    check_jq
    check_rsync
    validate_config
}

main() {
    prerequisites
    case "${ACTION}" in
    list) list_presets ;;
    preset) run_preset ;;
    esac
}

# argument parsing
ACTION=''
PRESET_NAME=''
while [[ $# -gt 0 ]]; do
    case "$1" in
    --help | -h) print_usage && exit 0 ;;
    --version | -v) print_version && exit 0 ;;
    --list) ACTION='list' && shift ;;
    --preset) ACTION='preset' && PRESET_NAME="${2:-}" && [[ -n "${PRESET_NAME}" ]] || log_fatal "Missing value for --preset" && shift 2 ;;
    *) print_usage && log_fatal "Unknown argument: $1" ;;
    esac
done
[[ -n "${ACTION}" ]] || { print_usage && exit 0; }

main
