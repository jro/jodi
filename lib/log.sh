#!/usr/bin/env bash
# Logging helpers — source this, don't execute it

_JODI_LOG_FILE="${JODI_LOG_FILE:-}"

_log() {
    local level="$1"; shift
    local msg
    msg="[$(date '+%H:%M:%S')] [$level] $*"
    echo "$msg"
    [[ -n "$_JODI_LOG_FILE" ]] && echo "$msg" >> "$_JODI_LOG_FILE"
}

log_info()  { _log "INFO " "$@"; }
log_warn()  { _log "WARN " "$@"; }
log_error() { _log "ERROR" "$@" >&2; }

die() {
    log_error "$@"
    exit 1
}

log_stage() {
    local name="$1"
    echo ""
    echo "════════════════════════════════════"
    echo "  STAGE: $name"
    echo "════════════════════════════════════"
}
