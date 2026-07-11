#!/usr/bin/env bash
# Boot the built JODI live ISO in a disposable QEMU VM with a graphical display.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"

ISO_PATH="${JODI_LIVE_ISO:-$REPO_ROOT/dist/jodi-live.iso}"
VM_DIR="${JODI_LIVE_VM_DIR:-$REPO_ROOT/dist/live-vm}"
DISK_PATH="${JODI_LIVE_VM_DISK:-$VM_DIR/disk0.qcow2}"
DISK_SIZE="${JODI_LIVE_VM_DISK_SIZE:-64G}"
VM_RAM="${JODI_LIVE_VM_RAM:-4096}"
VM_CPUS="${JODI_LIVE_VM_CPUS:-2}"
VM_FIRMWARE="${JODI_LIVE_VM_FIRMWARE:-uefi}"
SSH_PORT="${JODI_LIVE_VM_SSH_PORT:-2226}"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "[boot-live-vm] $*"; }
require() { command -v "$1" >/dev/null 2>&1 || die "Required tool not found: $1"; }

first_existing_file() {
    local path
    for path in "$@"; do
        [[ -f "$path" ]] && { printf '%s\n' "$path"; return 0; }
    done
    return 1
}

usage() {
    cat <<USAGE
Usage: $0

Environment:
  JODI_LIVE_ISO          ISO to boot.
                         Default: $ISO_PATH
  JODI_LIVE_VM_DIR       VM working directory.
                         Default: $VM_DIR
  JODI_LIVE_VM_DISK_SIZE Disk size when creating a new qcow2.
                         Default: $DISK_SIZE
  JODI_LIVE_VM_RAM       RAM in MB.
                         Default: $VM_RAM
  JODI_LIVE_VM_CPUS      vCPU count.
                         Default: $VM_CPUS
  JODI_LIVE_VM_FIRMWARE  uefi|bios.
                         Default: $VM_FIRMWARE
  JODI_LIVE_VM_SSH_PORT  Host port forwarded to guest :22.
                         Default: $SSH_PORT

The VM runs in the foreground. Close the QEMU window to stop it.
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

require qemu-system-x86_64
require qemu-img

[[ -f "$ISO_PATH" ]] || die "ISO not found: $ISO_PATH"

case "$VM_FIRMWARE" in
    uefi|bios) ;;
    *) die "JODI_LIVE_VM_FIRMWARE must be uefi|bios (got '$VM_FIRMWARE')" ;;
esac

mkdir -p "$VM_DIR"
if [[ ! -f "$DISK_PATH" ]]; then
    log "Creating disk: $DISK_PATH ($DISK_SIZE)"
    qemu-img create -f qcow2 "$DISK_PATH" "$DISK_SIZE"
fi

args=(
    -enable-kvm
    -m "$VM_RAM"
    -cpu host
    -smp "$VM_CPUS"
    -name "jodi-live-smoke"
    -netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22"
    -device "virtio-net-pci,netdev=net0"
    -drive "file=$DISK_PATH,format=qcow2,if=none,id=disk0,cache=none"
    -device "virtio-blk-pci,drive=disk0,serial=jodi-live-disk0"
    -cdrom "$ISO_PATH"
    -boot order=d
    -serial "file:$VM_DIR/serial.log"
    -monitor "stdio"
    -display gtk
)

if [[ "$VM_FIRMWARE" == uefi ]]; then
    OVMF_CODE="${OVMF_CODE:-$(first_existing_file /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_CODE_4M.fd || true)}"
    OVMF_VARS_TEMPLATE="${OVMF_VARS_TEMPLATE:-$(first_existing_file /usr/share/OVMF/OVMF_VARS.fd /usr/share/OVMF/OVMF_VARS_4M.fd || true)}"
    [[ -f "$OVMF_CODE" ]] || die "OVMF_CODE not found; install ovmf or run with JODI_LIVE_VM_FIRMWARE=bios"
    [[ -f "$OVMF_VARS_TEMPLATE" ]] || die "OVMF_VARS template not found; install ovmf or run with JODI_LIVE_VM_FIRMWARE=bios"
    if [[ ! -f "$VM_DIR/OVMF_VARS.fd" ]]; then
        cp "$OVMF_VARS_TEMPLATE" "$VM_DIR/OVMF_VARS.fd"
    fi
    args+=(
        -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
        -drive "if=pflash,format=raw,file=$VM_DIR/OVMF_VARS.fd"
    )
fi

log "ISO: $ISO_PATH"
log "Disk: $DISK_PATH"
log "Firmware: $VM_FIRMWARE"
log "SSH forward: localhost:$SSH_PORT -> guest:22"
log "QEMU monitor is attached to this terminal. Use 'quit' to stop the VM."

exec qemu-system-x86_64 "${args[@]}"
