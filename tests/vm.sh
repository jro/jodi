#!/usr/bin/env bash
# JODI test harness — QEMU/KVM wrapper
# Usage: tests/vm.sh <command> [options]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
FIXTURES_DIR="$SCRIPT_DIR/fixtures"
# VM_NAME selects which VM directory (and qcow2 set) to operate on so multiple
# test cases (bios-mirror, uefi-mirror, ...) can coexist without stomping each other.
VM_NAME="${VM_NAME:-default}"
VM_DIR="$FIXTURES_DIR/vm-${VM_NAME}"
ISO_PATH="$FIXTURES_DIR/debian-live.iso"
ISO_URL_PATH="$FIXTURES_DIR/debian-live.iso.url"

VM_DISKS="${VM_DISKS:-2}"
VM_DISK_SIZE="${VM_DISK_SIZE:-20G}"
VM_RAM="${VM_RAM:-4096}"
VM_CPUS="${VM_CPUS:-2}"
VM_SSH_PORT="${VM_SSH_PORT:-2222}"
# VM_FIRMWARE=bios|uefi — when uefi, QEMU is launched with OVMF pflash.
VM_FIRMWARE="${VM_FIRMWARE:-bios}"
OVMF_CODE="${OVMF_CODE:-}"
OVMF_VARS_TEMPLATE="${OVMF_VARS_TEMPLATE:-}"

ISO_URL="${ISO_URL:-https://cdimage.debian.org/debian-cd/current-live/amd64/iso-hybrid/debian-live-13.6.0-amd64-xfce.iso}"

# Kernel command line when booting the live ISO via --live (bypasses bootloader)
VM_LIVE_CMDLINE="boot=live console=ttyS0,115200n8 live-config.user-password=live"

die()  { echo "ERROR: $*" >&2; exit 1; }
log()  { echo "[vm] $*"; }
require() { command -v "$1" &>/dev/null || die "Required tool not found: $1 — install it first"; }

_first_existing_file() {
    local path
    for path in "$@"; do
        [[ -f "$path" ]] && { echo "$path"; return 0; }
    done
    return 1
}

# Returns the disk indices that exist in VM_DIR, ascending. Used at start/
# snapshot/revert time so we don't depend on VM_DISKS matching what's on disk
# (which the per-case scripts override at create time).
_vm_disk_indices() {
    local f i
    for f in "$VM_DIR"/disk*.qcow2; do
        [[ -f "$f" ]] || continue
        i="${f##*/disk}"; i="${i%.qcow2}"
        echo "$i"
    done | sort -n
}

cmd_fetch_iso() {
    mkdir -p "$FIXTURES_DIR"
    if [[ -f "$ISO_PATH" ]]; then
        if [[ -f "$ISO_URL_PATH" ]] && [[ "$(< "$ISO_URL_PATH")" == "$ISO_URL" ]]; then
            log "ISO already present at $ISO_PATH"
            return
        fi
        log "Cached ISO URL differs from requested URL; refetching"
        rm -f "$ISO_PATH" "$FIXTURES_DIR/vmlinuz" "$FIXTURES_DIR/initrd.img"
    fi
    log "Fetching Debian Trixie Xfce live ISO..."
    log "URL: $ISO_URL"
    curl -fL --progress-bar -o "${ISO_PATH}.tmp" "$ISO_URL"
    local filetype
    filetype=$(file "${ISO_PATH}.tmp")
    if ! echo "$filetype" | grep -q 'ISO 9660'; then
        rm -f "${ISO_PATH}.tmp"
        die "Download did not produce a valid ISO (got: $filetype). Set ISO_URL or place the ISO manually at $ISO_PATH."
    fi
    mv "${ISO_PATH}.tmp" "$ISO_PATH"
    printf '%s\n' "$ISO_URL" > "$ISO_URL_PATH"
    log "ISO saved to $ISO_PATH"
    cmd_extract_kernel
}

cmd_extract_kernel() {
    require isoinfo    # from: apt-get install -y genisoimage
    [[ -f "$ISO_PATH" ]] || die "ISO not found at $ISO_PATH — run 'fetch-iso' first"
    mkdir -p "$FIXTURES_DIR"

    # Store alongside the ISO, not inside VM_DIR which 'destroy' wipes.
    local kernel="$FIXTURES_DIR/vmlinuz" initrd="$FIXTURES_DIR/initrd.img"

    log "Scanning ISO for kernel and initrd..."
    local kpath ipath
    # Match versioned filenames (e.g. /live/vmlinuz-6.1.0-31-amd64) not the
    # /live/vmlinuz symlink — isoinfo extracts symlinks as tiny text files.
    kpath=$(isoinfo -i "$ISO_PATH" -R -f 2>/dev/null | grep -E '^/live/vmlinuz-' | sort | head -1)
    ipath=$(isoinfo -i "$ISO_PATH" -R -f 2>/dev/null | grep -E '^/live/initrd.img-' | sort | head -1)
    [[ -z "$kpath" ]] && die "versioned kernel not found in /live/ on ISO"
    [[ -z "$ipath" ]] && die "versioned initrd not found in /live/ on ISO"

    log "Extracting $kpath..."
    isoinfo -i "$ISO_PATH" -R -x "$kpath" > "$kernel"
    [[ -s "$kernel" ]] || die "Kernel extraction produced an empty file"

    log "Extracting $ipath..."
    isoinfo -i "$ISO_PATH" -R -x "$ipath" > "$initrd"
    [[ -s "$initrd" ]] || die "Initrd extraction produced an empty file"

    log "vmlinuz:    $(du -h "$kernel"  | cut -f1)"
    log "initrd.img: $(du -h "$initrd" | cut -f1)"
}

cmd_create() {
    require qemu-img
    [[ -d "$VM_DIR" ]] && die "VM already exists at $VM_DIR — run 'destroy' first"
    mkdir -p "$VM_DIR"

    log "Creating $VM_DISKS disk(s) × $VM_DISK_SIZE..."
    for i in $(seq 0 $((VM_DISKS - 1))); do
        qemu-img create -f qcow2 "$VM_DIR/disk${i}.qcow2" "$VM_DISK_SIZE"
        log "  disk${i}.qcow2 created"
    done

    log "VM created — run 'snapshot blank' to save the initial state"
}

cmd_start() {
    require qemu-system-x86_64
    [[ -d "$VM_DIR" ]] || die "No VM — run 'create' first"

    if [[ -f "$VM_DIR/vm.pid" ]] && kill -0 "$(< "$VM_DIR/vm.pid")" 2>/dev/null; then
        die "VM already running (pid $(< "$VM_DIR/vm.pid"))"
    fi

    local no_iso=false foreground=false live_boot=false serial_socket=false
    for arg in "$@"; do
        [[ "$arg" == "--no-iso" ]]        && no_iso=true
        [[ "$arg" == "--foreground" ]]    && foreground=true
        [[ "$arg" == "--live" ]]          && live_boot=true
        [[ "$arg" == "--serial-socket" ]] && serial_socket=true
    done
    # --live always uses the socket; for everything else it's opt-in.
    $live_boot && serial_socket=true

    local -a args=(
        -enable-kvm
        -m "$VM_RAM"
        -cpu host
        -smp "$VM_CPUS"
        # Mount repo into the VM via 9p so edits are visible immediately
        -virtfs "local,path=${REPO_ROOT},mount_tag=jodi_src,security_model=mapped-xattr,readonly=on"
        -netdev "user,id=net0,hostfwd=tcp::${VM_SSH_PORT}-:22"
        -device "virtio-net-pci,netdev=net0"
        -name   "jodi-test-${VM_NAME}"
    )

    # UEFI firmware via OVMF — only attached when booting from disk. --live mode
    # uses -kernel/-initrd which bypasses firmware, so OVMF is irrelevant there
    # (and pflash conflicts with -kernel on some setups).
    if [[ "$VM_FIRMWARE" == uefi ]] && ! $live_boot; then
        OVMF_CODE="${OVMF_CODE:-$(_first_existing_file /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_CODE_4M.fd || true)}"
        OVMF_VARS_TEMPLATE="${OVMF_VARS_TEMPLATE:-$(_first_existing_file /usr/share/OVMF/OVMF_VARS.fd /usr/share/OVMF/OVMF_VARS_4M.fd || true)}"
        [[ -f "$OVMF_CODE" ]] || die "OVMF_CODE not found at $OVMF_CODE — apt-get install ovmf"
        [[ -f "$OVMF_VARS_TEMPLATE" ]] || die "OVMF_VARS_TEMPLATE not found at $OVMF_VARS_TEMPLATE — apt-get install ovmf"
        [[ -f "$VM_DIR/OVMF_VARS.fd" ]] || cp "$OVMF_VARS_TEMPLATE" "$VM_DIR/OVMF_VARS.fd"
        args+=(
            -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
            -drive "if=pflash,format=raw,file=$VM_DIR/OVMF_VARS.fd"
        )
    fi

    local disk_indices
    disk_indices="$(_vm_disk_indices)"
    [[ -n "$disk_indices" ]] || die "No disk*.qcow2 files in $VM_DIR — run 'create' first"
    while read -r i; do
        # Split drive/device so serial= can be set on the virtio device side.
        # This causes udev to create /dev/disk/by-id/virtio-jodi-disk{i}.
        args+=(
            -drive  "file=${VM_DIR}/disk${i}.qcow2,format=qcow2,if=none,id=disk${i},cache=none"
            -device "virtio-blk-pci,drive=disk${i},serial=jodi-disk${i}"
        )
    done <<< "$disk_indices"

    if $live_boot; then
        # Boot extracted kernel directly — bypasses bootloader, enables serial from first byte.
        # QEMU still needs the ISO attached so live-boot can find the squashfs.
        [[ -f "$FIXTURES_DIR/vmlinuz" ]]    || die "vmlinuz not found — run 'fetch-iso' first"
        [[ -f "$FIXTURES_DIR/initrd.img" ]] || die "initrd.img not found — run 'fetch-iso' first"
        [[ -f "$ISO_PATH" ]]                || die "ISO not found — run 'fetch-iso' first"
        args+=(
            -kernel "$FIXTURES_DIR/vmlinuz"
            -initrd "$FIXTURES_DIR/initrd.img"
            -append "$VM_LIVE_CMDLINE"
            -cdrom  "$ISO_PATH"
        )
    elif ! $no_iso; then
        [[ -f "$ISO_PATH" ]] || die "ISO not found at $ISO_PATH — run 'fetch-iso' first"
        args+=(-cdrom "$ISO_PATH" -boot order=dc)
    fi

    if $serial_socket; then
        # nowait so QEMU daemonizes immediately; attach/serial-run.sh poll for the socket.
        args+=(-serial "unix:${VM_DIR}/serial.sock,server,nowait")
    else
        rm -f "$VM_DIR/serial.log"
        args+=(-serial "file:${VM_DIR}/serial.log")
    fi

    args+=(-monitor "unix:${VM_DIR}/monitor.sock,server,nowait")

    if $foreground && ! $live_boot; then
        args+=(-display gtk)
        qemu-system-x86_64 "${args[@]}" &
        echo $! > "$VM_DIR/vm.pid"
        log "VM started (pid $(< "$VM_DIR/vm.pid")) — close the GTK window or run 'stop' to quit"
        wait $!
        rm -f "$VM_DIR/vm.pid"
    else
        args+=(-display none -daemonize -pidfile "$VM_DIR/vm.pid")
        qemu-system-x86_64 "${args[@]}"
        log "VM started (pid $(< "$VM_DIR/vm.pid"))"
        if $live_boot; then
            log "Serial socket ready: $VM_DIR/serial.sock"
            log "VM will boot once a client connects to the socket"
        else
            log "For interactive use: $0 start --foreground"
        fi
    fi
}

cmd_stop() {
    [[ -f "$VM_DIR/vm.pid" ]] || die "No PID file — VM may not be running"
    local pid
    pid="$(< "$VM_DIR/vm.pid")"

    if ! kill -0 "$pid" 2>/dev/null; then
        log "VM not running (stale PID file)"
        rm -f "$VM_DIR/vm.pid"
        return
    fi

    # Try graceful shutdown via QEMU monitor first
    if [[ -S "$VM_DIR/monitor.sock" ]]; then
        echo "quit" | nc -U "$VM_DIR/monitor.sock" 2>/dev/null || true
    fi

    local i
    for i in $(seq 1 10); do
        sleep 1
        kill -0 "$pid" 2>/dev/null || { rm -f "$VM_DIR/vm.pid"; log "VM stopped"; return; }
    done

    kill -KILL "$pid" 2>/dev/null || true
    rm -f "$VM_DIR/vm.pid"
    log "VM force-killed"
}

cmd_snapshot() {
    local name="${1:-}"
    [[ -z "$name" ]] && die "Usage: snapshot <name>"
    [[ -d "$VM_DIR" ]] || die "No VM"
    if [[ -f "$VM_DIR/vm.pid" ]] && kill -0 "$(< "$VM_DIR/vm.pid")" 2>/dev/null; then
        die "Stop VM before snapshotting"
    fi

    while read -r i; do
        qemu-img snapshot -c "$name" "$VM_DIR/disk${i}.qcow2"
    done < <(_vm_disk_indices)
    log "Snapshot '$name' saved"
}

cmd_revert() {
    local name="${1:-}"
    [[ -z "$name" ]] && die "Usage: revert <name>"
    [[ -d "$VM_DIR" ]] || die "No VM"
    if [[ -f "$VM_DIR/vm.pid" ]] && kill -0 "$(< "$VM_DIR/vm.pid")" 2>/dev/null; then
        die "Stop VM before reverting"
    fi

    while read -r i; do
        qemu-img snapshot -a "$name" "$VM_DIR/disk${i}.qcow2"
    done < <(_vm_disk_indices)
    log "Reverted to snapshot '$name'"
}

cmd_snapshots() {
    [[ -d "$VM_DIR" ]] || die "No VM"
    log "Snapshots on disk0:"
    qemu-img snapshot -l "$VM_DIR/disk0.qcow2"
}

cmd_destroy() {
    if [[ -f "$VM_DIR/vm.pid" ]] && kill -0 "$(< "$VM_DIR/vm.pid")" 2>/dev/null; then
        cmd_stop
    fi
    rm -rf "$VM_DIR"
    log "VM destroyed"
}

cmd_wait_ssh() {
    local timeout="${1:-180}"
    local elapsed=0
    local ssh_user="${VM_SSH_USER:-root}"
    local ssh_password="${VM_SSH_PASSWORD:-}"
    log "Waiting for SSH on port $VM_SSH_PORT (timeout: ${timeout}s)..."

    local -a ssh_args=(
        -F /dev/null
        -q
        -o UserKnownHostsFile=/dev/null
        -o StrictHostKeyChecking=no
        -o ConnectTimeout=2
        -p "$VM_SSH_PORT"
        "${ssh_user}@localhost"
        true
    )

    while true; do
        if [[ -n "$ssh_password" ]]; then
            command -v sshpass &>/dev/null || die "VM_SSH_PASSWORD requires sshpass"
            sshpass -p "$ssh_password" ssh "${ssh_args[@]}" 2>/dev/null && break
        else
            nc -z 127.0.0.1 "$VM_SSH_PORT" 2>/dev/null && break
        fi

        sleep 3
        elapsed=$((elapsed + 3))
        [[ $elapsed -ge $timeout ]] && die "SSH not available after ${timeout}s"
    done
    log "SSH ready"
}

cmd_wait_serial() {
    local timeout="${1:-60}"
    local elapsed=0
    log "Waiting for serial output at $VM_DIR/serial.log (timeout: ${timeout}s)..."
    while [[ ! -s "$VM_DIR/serial.log" ]]; do
        sleep 1
        elapsed=$((elapsed + 1))
        [[ $elapsed -ge $timeout ]] && die "No serial output after ${timeout}s"
    done
    log "Serial output ready"
}

cmd_serial() {
    [[ -f "$VM_DIR/serial.log" ]] || die "No serial log yet — has the VM been started?"
    tail -f "$VM_DIR/serial.log"
}

# Interactive serial console session. Requires a VM started with --live
# (which exposes a Unix socket) and socat for proper TTY handling.
# Escape is Ctrl+] (then Enter) to detach.
cmd_attach() {
    require socat
    local socket="$VM_DIR/serial.sock"
    [[ -S "$socket" ]] || die "No serial socket at $socket — start the VM with 'start --live'"
    log "Attaching to $socket — detach with Ctrl+]"
    socat -,raw,echo=0,escape=0x1d "UNIX-CONNECT:$socket"
}

# Mount 9p share inside the VM (run this inside the VM after boot)
cmd_mount_src() {
    mkdir -p /opt/jodi-src
    mount -t 9p -o trans=virtio,version=9p2000.L jodi_src /opt/jodi-src
    echo "Source mounted at /opt/jodi-src"
}

cmd="${1:-}"
shift || true

case "$cmd" in
    fetch-iso)       cmd_fetch_iso       "$@" ;;
    extract-kernel)  cmd_extract_kernel  "$@" ;;
    create)          cmd_create          "$@" ;;
    start)           cmd_start           "$@" ;;
    stop)       cmd_stop      "$@" ;;
    snapshot)   cmd_snapshot  "$@" ;;
    snapshots)  cmd_snapshots "$@" ;;
    revert)     cmd_revert    "$@" ;;
    destroy)    cmd_destroy   "$@" ;;
    wait-ssh)   cmd_wait_ssh  "$@" ;;
    wait-serial) cmd_wait_serial "$@" ;;
    serial)     cmd_serial    "$@" ;;
    attach)     cmd_attach    "$@" ;;
    mount-src)  cmd_mount_src "$@" ;;
    "")
        echo "Usage: vm.sh <command> [options]"
        echo ""
        echo "Commands:"
        echo "  fetch-iso            Download Debian live ISO to tests/fixtures/"
        echo "  extract-kernel       Extract vmlinuz + initrd from ISO into VM dir"
        echo "  create               Create VM disk images (VM_DISKS=2, VM_DISK_SIZE=20G)"
        echo "  start [--no-iso]     Start VM (with or without live ISO attached)"
        echo "  start --live         Boot extracted kernel via serial socket (for automation)"
        echo "  start --foreground   Run VM with GTK display"
        echo "  start --serial-socket  Expose serial as a Unix socket (composable with --no-iso)"
        echo "  stop                 Gracefully stop running VM"
        echo "  snapshot <name>      Save current disk state as a named snapshot"
        echo "  snapshots            List existing snapshots"
        echo "  revert <name>        Revert disks to a named snapshot"
        echo "  destroy              Delete VM disk images"
        echo "  serial               Tail the VM's serial console output"
        echo "  attach               Interactive serial console (requires --live start + socat)"
        echo "  wait-ssh [secs]      Wait until SSH is available (default 180s)"
        echo "  wait-serial [secs]   Wait until serial log has output (default 60s)"
        echo "  mount-src            Mount 9p source share (run inside the VM)"
        echo ""
        echo "Snapshot workflow:"
        echo "  blank      — empty disks, just after 'create'"
        echo "  live-ready — live env with ZFS modules built (revert here for test runs)"
        echo ""
        echo "One-time live-ready setup (run inside VM after booting ISO):"
        echo "  apt-get install -y linux-headers-\$(uname -r) zfs-dkms && modprobe zfs"
        echo "  Then from host: tests/vm.sh snapshot live-ready"
        exit 0
        ;;
    *) die "Unknown command: $cmd" ;;
esac
