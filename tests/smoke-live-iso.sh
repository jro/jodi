#!/usr/bin/env bash
# Non-destructive smoke test for the live-build JODI ISO.
#
# This extracts the ISO's kernel/initrd for deterministic serial automation,
# then attaches the ISO as the live media so live-boot mounts the real image.
# It validates payload/packaging, not a full destructive install.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"

ISO_PATH="${JODI_LIVE_ISO:-$REPO_ROOT/dist/jodi-live.iso}"
WORK_DIR="${JODI_LIVE_SMOKE_WORK_DIR:-$REPO_ROOT/dist/live-smoke}"
VM_RAM="${JODI_LIVE_SMOKE_RAM:-4096}"
VM_CPUS="${JODI_LIVE_SMOKE_CPUS:-2}"
SERIAL_TIMEOUT="${SERIAL_TIMEOUT:-300}"
export SERIAL_TIMEOUT

KERNEL="$WORK_DIR/vmlinuz"
INITRD="$WORK_DIR/initrd.img"
SERIAL_SOCK="$WORK_DIR/serial.sock"
MONITOR_SOCK="$WORK_DIR/monitor.sock"
PID_FILE="$WORK_DIR/vm.pid"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "[smoke-live-iso] $*"; }
require() { command -v "$1" >/dev/null 2>&1 || die "Required tool not found: $1"; }

cleanup() {
    if [[ -S "$MONITOR_SOCK" ]]; then
        echo "quit" | nc -U "$MONITOR_SOCK" >/dev/null 2>&1 || true
    fi
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid="$(< "$PID_FILE")"
        for _ in 1 2 3 4 5; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 1
        done
        kill -KILL "$pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT

usage() {
    cat <<USAGE
Usage: $0

Environment:
  JODI_LIVE_ISO              ISO to smoke test.
                             Default: $ISO_PATH
  JODI_LIVE_SMOKE_WORK_DIR   Working directory for extracted kernel/initrd.
                             Default: $WORK_DIR
  JODI_LIVE_SMOKE_RAM        VM RAM in MB.
                             Default: $VM_RAM
  JODI_LIVE_SMOKE_CPUS       VM vCPU count.
                             Default: $VM_CPUS
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

require file
require isoinfo
require qemu-system-x86_64
require nc

[[ -f "$ISO_PATH" ]] || die "ISO not found: $ISO_PATH"
file "$ISO_PATH" | grep -q 'ISO 9660' || die "File does not look like an ISO 9660 image: $ISO_PATH"

mkdir -p "$WORK_DIR"
rm -f "$KERNEL" "$INITRD" "$SERIAL_SOCK" "$MONITOR_SOCK" "$PID_FILE"

log "Checking ISO contents: $ISO_PATH"
iso_has() {
    local path="$1"
    isoinfo -i "$ISO_PATH" -R -f 2>/dev/null \
        | awk -v path="$path" '$0 == path { found = 1 } END { exit found ? 0 : 1 }'
}

iso_has "/live/filesystem.squashfs" || die "ISO missing /live/filesystem.squashfs"
iso_has "/jodi-pool/Packages"       || die "ISO missing /jodi-pool/Packages"
iso_has "/jodi-pool/Packages.gz"    || die "ISO missing /jodi-pool/Packages.gz"
iso_has "/EFI/boot/bootx64.efi"     || die "ISO missing UEFI fallback loader"
iso_has "/isolinux/isolinux.bin"    || die "ISO missing BIOS isolinux loader"

kpath=$(isoinfo -i "$ISO_PATH" -R -f 2>/dev/null | grep -E '^/live/vmlinuz-' | sort | head -1)
ipath=$(isoinfo -i "$ISO_PATH" -R -f 2>/dev/null | grep -E '^/live/initrd.img-' | sort | head -1)
[[ -n "$kpath" ]] || die "versioned kernel not found in /live"
[[ -n "$ipath" ]] || die "versioned initrd not found in /live"

log "Extracting $kpath"
isoinfo -i "$ISO_PATH" -R -x "$kpath" > "$KERNEL"
[[ -s "$KERNEL" ]] || die "Kernel extraction produced an empty file"

log "Extracting $ipath"
isoinfo -i "$ISO_PATH" -R -x "$ipath" > "$INITRD"
[[ -s "$INITRD" ]] || die "Initrd extraction produced an empty file"

log "Booting ISO payload over serial"
qemu-system-x86_64 \
    -enable-kvm \
    -m "$VM_RAM" \
    -cpu host \
    -smp "$VM_CPUS" \
    -name "jodi-live-smoke" \
    -netdev "user,id=net0" \
    -device "virtio-net-pci,netdev=net0" \
    -kernel "$KERNEL" \
    -initrd "$INITRD" \
    -append "boot=live components username=user hostname=jodi-live console=ttyS0,115200n8 live-config.user-password=live" \
    -cdrom "$ISO_PATH" \
    -serial "unix:$SERIAL_SOCK,server,nowait" \
    -monitor "unix:$MONITOR_SOCK,server,nowait" \
    -display none \
    -daemonize \
    -pidfile "$PID_FILE"

SMOKE_SCRIPT="$(cat <<'SMOKE'
set -euo pipefail

PASS=0
FAIL=0

check() {
    local name="$1"
    shift
    if "$@"; then
        printf "  PASS: %s\n" "$name"
        PASS=$((PASS + 1))
    else
        printf "  FAIL: %s\n" "$name"
        FAIL=$((FAIL + 1))
    fi
}

echo "=== JODI live ISO smoke ==="

check "jodi command on PATH" command -v jodi
check "/opt/jodi/jodi.sh executable" test -x /opt/jodi/jodi.sh
check "embedded jodi syntax valid" bash -n /opt/jodi/jodi.sh
check "MOTD present" grep -q "JODI installer media" /etc/motd
check "ISO-local package pool mounted" test -d /run/live/medium/jodi-pool
check "package pool Packages readable" test -r /run/live/medium/jodi-pool/Packages
check "package pool Packages.gz readable" test -r /run/live/medium/jodi-pool/Packages.gz
check "zfs-dkms cached in package pool" grep -qx "Package: zfs-dkms" /run/live/medium/jodi-pool/Packages
check "zfsutils-linux cached in package pool" grep -qx "Package: zfsutils-linux" /run/live/medium/jodi-pool/Packages
check "ZFS module not prebuilt into live root" bash -c '! find "/lib/modules/$(uname -r)" -name "zfs.ko*" -print -quit | grep -q .'

echo "=== Results: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
SMOKE
)"

"$SCRIPT_DIR/serial-run.sh" "$SERIAL_SOCK" "bash -lc $(printf '%q' "$SMOKE_SCRIPT")"

log "PASS"
