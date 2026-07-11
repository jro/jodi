#!/usr/bin/env bash
# Shared helpers for test cases. Each case sources this, sets case-specific
# env, then calls case_run.
set -euo pipefail

CASES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TESTS_DIR="$(dirname "$CASES_DIR")"
VM_SH="$TESTS_DIR/vm.sh"

case_log() { echo "[case ${VM_NAME:-?}] $*"; }

# Idempotent VM setup: create disks and a blank snapshot if not present.
case_prepare_vm() {
    if [[ ! -d "$TESTS_DIR/fixtures/vm-${VM_NAME}" ]]; then
        case_log "Creating VM"
        "$VM_SH" create
        "$VM_SH" snapshot blank
    fi
}

case_run() {
    case_prepare_vm
    exec "$TESTS_DIR/run-install.sh"
}
