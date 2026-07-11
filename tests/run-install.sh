#!/usr/bin/env bash
# JODI end-to-end install test — fully automated via serial console.
#
# Flow: revert blank → boot live ISO via extracted kernel (serial socket) →
#       run jodi.sh → stop → boot installed system → SSH assertions.
#
# Required:
#   JODI_HOSTNAME        — hostname for the installed system
#   JODI_ROOT_PASSWORD   — root password; used for post-install SSH
#
# Optional:
#   JODI_TARGET_DISKS    — default: "vda vdb"
#   JODI_WIPE            — default: yes
#   JODI_ENCRYPTION      — default: none
#   JODI_ZFS_PASSPHRASE  — required when JODI_ENCRYPTION=native
#   JODI_LOCALE          — default: en_US.UTF-8
#   JODI_TIMEZONE        — default: UTC
#   JODI_BOOT_OPTIONS    — default: empty
#   VM_SSH_PORT          — default: 2222
#   SERIAL_TIMEOUT       — seconds to wait for install to complete (default: 600)
#
# Prerequisites:
#   apt-get install -y expect netcat-openbsd genisoimage sshpass
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VM_SH="$SCRIPT_DIR/vm.sh"
VM_NAME="${VM_NAME:-default}"
VM_DIR="$SCRIPT_DIR/fixtures/vm-${VM_NAME}"
SSH_PORT="${VM_SSH_PORT:-2222}"
export VM_NAME

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "[run-install] $*"; }

trap '"$VM_SH" stop 2>/dev/null || true' EXIT

: "${JODI_HOSTNAME:?Set JODI_HOSTNAME}"
: "${JODI_ROOT_PASSWORD:?Set JODI_ROOT_PASSWORD}"

JODI_TARGET_DISKS="${JODI_TARGET_DISKS:-vda vdb}"
JODI_WIPE="${JODI_WIPE:-yes}"
JODI_FIRMWARE="${JODI_FIRMWARE:-bios}"
JODI_SERIAL_CONSOLE="${JODI_SERIAL_CONSOLE:-yes}"
JODI_ENCRYPTION="${JODI_ENCRYPTION:-none}"
JODI_ZFS_PASSPHRASE="${JODI_ZFS_PASSPHRASE:-}"
JODI_LOCALE="${JODI_LOCALE:-en_US.UTF-8}"
JODI_TIMEZONE="${JODI_TIMEZONE:-UTC}"
JODI_BOOT_OPTIONS="${JODI_BOOT_OPTIONS:-}"
JODI_TASKS="${JODI_TASKS:-}"
if [[ "$JODI_ENCRYPTION" == native && -z "$JODI_ZFS_PASSPHRASE" ]]; then
    die "JODI_ZFS_PASSPHRASE is required when JODI_ENCRYPTION=native"
fi
VM_FIRMWARE="${VM_FIRMWARE:-$JODI_FIRMWARE}"
export VM_FIRMWARE

_SSH=(
    -F /dev/null
    -q
    -o UserKnownHostsFile=/dev/null
    -o StrictHostKeyChecking=no
    -o ConnectTimeout=3
    -p "$SSH_PORT"
)

ssh_root() {
    if command -v sshpass &>/dev/null; then
        sshpass -p "$JODI_ROOT_PASSWORD" ssh "${_SSH[@]}" "root@localhost" "$@"
    else
        ssh "${_SSH[@]}" "root@localhost" "$@"
    fi
}

wait_ssh() {
    local timeout=300 elapsed=0
    log "Waiting for SSH as root (up to ${timeout}s)..."
    while ! ssh_root true 2>/dev/null; do
        sleep 5; elapsed=$((elapsed + 5))
        [[ $elapsed -ge $timeout ]] && die "SSH not available after ${timeout}s"
    done
    log "SSH ready"
}

log "=== Stopping VM (if running) ==="
"$VM_SH" stop 2>/dev/null || true

log "=== Reverting to blank snapshot ==="
"$VM_SH" revert blank

log "=== Booting live ISO via serial ==="
"$VM_SH" start --live

log "=== Running JODI install via serial console ==="
"$SCRIPT_DIR/serial-run.sh" "$VM_DIR/serial.sock" \
    "sudo mkdir -p /opt/jodi-src && \
     sudo mount -t 9p -o trans=virtio,version=9p2000.L jodi_src /opt/jodi-src && \
     sudo env \
       JODI_TARGET_DISKS='$JODI_TARGET_DISKS' \
       JODI_WIPE='$JODI_WIPE' \
       JODI_HOSTNAME='$JODI_HOSTNAME' \
       JODI_ROOT_PASSWORD='$JODI_ROOT_PASSWORD' \
       JODI_FIRMWARE='$JODI_FIRMWARE' \
       JODI_SERIAL_CONSOLE='$JODI_SERIAL_CONSOLE' \
       JODI_ENCRYPTION='$JODI_ENCRYPTION' \
       JODI_ZFS_PASSPHRASE='$JODI_ZFS_PASSPHRASE' \
       JODI_LOCALE='$JODI_LOCALE' \
       JODI_TIMEZONE='$JODI_TIMEZONE' \
       JODI_BOOT_OPTIONS='$JODI_BOOT_OPTIONS' \
       JODI_TASKS='$JODI_TASKS' \
       JODI_ASSUME_DEFAULTS='yes' \
       bash /opt/jodi-src/jodi.sh"

log "=== Install complete — stopping live VM ==="
"$VM_SH" stop

log "=== Booting installed system ==="
if [[ "$JODI_ENCRYPTION" == native ]]; then
    "$VM_SH" start --no-iso --serial-socket
    "$SCRIPT_DIR/serial-zfs-unlock.sh" "$VM_DIR/serial.sock" "$JODI_ZFS_PASSPHRASE"
else
    "$VM_SH" start --no-iso
    "$VM_SH" wait-serial 60
fi
wait_ssh

log "=== Running assertions ==="
ssh_root "JODI_FIRMWARE='$JODI_FIRMWARE' JODI_HOSTNAME='$JODI_HOSTNAME' JODI_ENCRYPTION='$JODI_ENCRYPTION' bash -s" < "$SCRIPT_DIR/assertions.sh"

log ""
log "=== PASS ==="
