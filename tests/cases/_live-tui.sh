#!/usr/bin/env bash
# Boot a live VM, mount the source, drop you into an interactive serial console
# for hands-on QA of the whiptail TUI. Sets NO JODI_* env vars so every prompt
# in stage_input fires.
#
# Requires: socat (for the interactive attach).
set -euo pipefail

# Interactive only — skip if invoked from a non-TTY context (e.g. run-cases
# in CI) rather than hanging on the serial attach.
if [[ ! -t 0 || ! -t 1 ]]; then
    echo "[live-tui] skipping: not running on a TTY"
    exit 0
fi

export VM_NAME="live-tui"
# Distinct port so this can coexist with the automated cases.
export VM_SSH_PORT="${VM_SSH_PORT:-2225}"
# 1 disk is plenty for poking at the TUI — install path is the same.
export VM_DISKS="${VM_DISKS:-1}"

# Deliberately do NOT export JODI_TARGET_DISKS / JODI_HOSTNAME / JODI_WIPE /
# JODI_ROOT_PASSWORD — leaving them unset is the whole point.

. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

case_prepare_vm

case_log "Stopping any previous VM"
"$VM_SH" stop 2>/dev/null || true

case_log "Reverting to blank snapshot"
"$VM_SH" revert blank

case_log "Booting live ISO"
"$VM_SH" start --live

SOCKET="$TESTS_DIR/fixtures/vm-${VM_NAME}/serial.sock"

case_log "Pre-mounting source at /opt/jodi-src..."
"$TESTS_DIR/serial-run.sh" "$SOCKET" \
    "sudo mkdir -p /opt/jodi-src && \
     sudo mount -t 9p -o trans=virtio,version=9p2000.L jodi_src /opt/jodi-src && \
     echo 'jodi-src mounted'"

cat <<EOF

============================================================
  Live VM ready for manual QA.

  To run JODI with the full TUI (no env vars set):
      sudo bash /opt/jodi-src/jodi.sh

  Optional env tweaks for partial automation:
      sudo JODI_HOSTNAME=foo bash /opt/jodi-src/jodi.sh
      sudo JODI_FIRMWARE=uefi bash /opt/jodi-src/jodi.sh

  Detach (leave VM running):  Ctrl+]
  Stop VM from another shell: tests/vm.sh stop  (with VM_NAME=$VM_NAME)
============================================================

EOF

# Hand the terminal over. On detach (Ctrl+]) we drop back here.
"$VM_SH" attach || true

case_log "Detached from live VM — stopping"
"$VM_SH" stop 2>/dev/null || true

# Offer to boot the installed system so you can poke around / run assertions.
read -r -p "[live-tui] Boot the installed system now? [y/N] " ans
if [[ "${ans,,}" == y || "${ans,,}" == yes ]]; then
    case_log "Booting installed system (no ISO, attachable serial)..."
    "$VM_SH" start --no-iso --serial-socket
    "$TESTS_DIR/vm.sh" attach || true
    case_log "Detached — stopping VM"
    "$VM_SH" stop 2>/dev/null || true
fi
