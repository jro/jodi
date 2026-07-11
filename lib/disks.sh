#!/usr/bin/env bash
# ZFS-root disk setup
# Source from jodi.sh — do not execute directly

JODI_TARGET_DISKS="${JODI_TARGET_DISKS:-}"
JODI_WIPE="${JODI_WIPE:-no}"
JODI_ENCRYPTION="${JODI_ENCRYPTION:-}"
JODI_ZFS_PASSPHRASE="${JODI_ZFS_PASSPHRASE:-}"
JODI_BPOOL_SIZE="${JODI_BPOOL_SIZE:-2G}"
JODI_BOOT_OPTIONS="${JODI_BOOT_OPTIONS:-}"
JODI_RPOOL_NAME="rpool"
JODI_BPOOL_NAME="bpool"
JODI_BOOT_ENV="debian"
# Safety opt-out: destroy an imported rpool/bpool without confirming its vdevs
# live on the selected target disks. Off by default — the common case where the
# user is doing a fresh install on a machine that already has a production rpool
# on other disks would otherwise silently wipe out the wrong pool.
JODI_FORCE_REUSE_POOL_NAMES="${JODI_FORCE_REUSE_POOL_NAMES:-no}"

# --- TUI: pick target disks from lsblk if JODI_TARGET_DISKS unset ---
disk_picker_tui() {
    [[ -n "$JODI_TARGET_DISKS" ]] && return 0
    [[ -t 0 && -t 1 ]] || die "Non-interactive: set JODI_TARGET_DISKS"
    command -v whiptail &>/dev/null || die "whiptail not installed"

    local -a items=()
    local name size model tran
    while read -r name size model tran; do
        # Filter out CD/loop/zram/zd; only real attached disks.
        case "$name" in sr*|loop*|zram*|zd*) continue ;; esac
        items+=("$name" "${size} ${tran:-?} ${model:-(no model)}" "OFF")
    done < <(lsblk -d -n -o NAME,SIZE,MODEL,TRAN)

    [[ ${#items[@]} -gt 0 ]] || die "No installable disks found via lsblk"

    local selected
    selected=$(whiptail --title "Target disks" --checklist \
        "Select disks to install onto (SPACE toggles, ENTER confirms).\nALL DATA on selected disks will be destroyed." \
        20 76 10 "${items[@]}" 3>&1 1>&2 2>&3) || die "Disk selection cancelled"

    # whiptail outputs "vda" "vdb" — strip quotes to get a clean space-separated list.
    JODI_TARGET_DISKS="${selected//\"/}"
    [[ -n "$JODI_TARGET_DISKS" ]] || die "No disks selected"
    log_info "Selected disks: $JODI_TARGET_DISKS"
}

# Typed-YES confirmation. Harder to fat-finger than a yes/no.
# Skip if JODI_WIPE=yes is already set in the env.
wipe_confirm_tui() {
    [[ "$JODI_WIPE" == "yes" ]] && return 0
    [[ -t 0 && -t 1 ]] || die "Non-interactive: set JODI_WIPE=yes"
    command -v whiptail &>/dev/null || die "whiptail not installed"

    local answer
    answer=$(whiptail --title "DESTRUCTIVE WIPE" --inputbox \
        "About to permanently wipe and partition:\n\n  $JODI_TARGET_DISKS\n\nType YES (uppercase) to proceed:" \
        14 70 3>&1 1>&2 2>&3) || die "Wipe not confirmed"
    [[ "$answer" == "YES" ]] || die "Wipe not confirmed (typed '$answer', expected 'YES')"
    JODI_WIPE=yes
}

# --- Step 1: resolve disks to /dev/disk/by-id paths ---
resolve_disks() {
    [[ -z "$JODI_TARGET_DISKS" ]] && die "JODI_TARGET_DISKS not set (e.g. 'vda vdb')"
    JODI_DISK_IDS=()
    for disk in $JODI_TARGET_DISKS; do
        disk="${disk#/dev/}"
        local by_id
        by_id=$(find /dev/disk/by-id -type l 2>/dev/null \
            | while read -r link; do
                target=$(readlink -f "$link")
                [[ "$target" == "/dev/$disk" ]] && echo "$link" && break
              done | head -1)
        [[ -z "$by_id" ]] && die "No /dev/disk/by-id entry found for $disk"
        log_info "Resolved $disk → $by_id"
        JODI_DISK_IDS+=("$by_id")
    done
}

# Kill any daemons running inside the chroot (started by postinst scripts).
# Must be called before umount/export, both on teardown and on re-runs.
_kill_chroot_procs() {
    for root_link in /proc/[0-9]*/root; do
        local target pid
        target=$(readlink "$root_link" 2>/dev/null) || continue
        [[ "$target" == /mnt* ]] || continue
        pid=$(echo "$root_link" | cut -d/ -f3)
        log_info "  killing chroot proc $pid ($target)"
        kill -9 "$pid" 2>/dev/null || true
    done
    sleep 1
}

_kill_mnt_holders() {
    local pids=() pid kind target
    declare -A seen=()
    while IFS=$'\t' read -r pid kind target; do
        [[ -n "${seen[$pid]:-}" ]] && continue
        seen[$pid]=1
        pids+=("$pid")
        log_info "  killing /mnt holder $pid ($(ps -p "$pid" -o comm= 2>/dev/null || true): $kind -> $target)"
        kill "$pid" 2>/dev/null || true
    done < <(_mnt_holder_entries)

    if [[ ${#pids[@]} -eq 0 ]]; then
        return 0
    fi

    sleep 1
    for pid in "${pids[@]}"; do
        kill -9 "$pid" 2>/dev/null || true
    done
    sleep 1
}

_mnt_holder_entries() {
    local proc pid link target fd
    for proc in /proc/[0-9]*; do
        pid="${proc##*/}"
        [[ "$pid" == 1 || "$pid" == "$$" || "$pid" == "$BASHPID" || "$pid" == "$PPID" ]] && continue

        for link in root cwd exe; do
            target=$(readlink "$proc/$link" 2>/dev/null) || continue
            if [[ "$target" == /mnt || "$target" == /mnt/* ]]; then
                printf '%s\t%s\t%s\n' "$pid" "$link" "$target"
                continue 2
            fi
        done

        for fd in "$proc"/fd/*; do
            target=$(readlink "$fd" 2>/dev/null) || continue
            if [[ "$target" == /mnt || "$target" == /mnt/* ]]; then
                printf '%s\t%s\t%s\n' "$pid" "fd" "$target"
                continue 2
            fi
        done
    done
}

_log_mnt_holders() {
    local pid kind target found=false
    while IFS=$'\t' read -r pid kind target; do
        found=true
        log_warn "  pid $pid ($(ps -p "$pid" -o comm= 2>/dev/null || true)): $kind -> $target"
    done < <(_mnt_holder_entries)
    $found || log_warn "  none found by /proc symlink scan"
}

_mnt_mounts_by_type() {
    local kind="$1"
    findmnt -Rrn -o TARGET,FSTYPE /mnt 2>/dev/null \
        | awk -v k="$kind" '($2=="zfs") == (k=="zfs") { print $1 }' \
        | sort -r
}

_zfs_mounted_under_mnt() {
    findmnt -Rrn -t zfs -o TARGET,SOURCE /mnt 2>/dev/null \
        | sort -r \
        | awk '{ print $2 "\t" $1 }'
}

_unmount_target_zfs() {
    local dataset target failed=false
    while IFS=$'\t' read -r dataset target; do
        [[ -n "$dataset" ]] || continue
        log_info "  unmounting $dataset ($target)"
        zfs unmount "$dataset" 2>/dev/null || zfs unmount -f "$dataset" 2>/dev/null || failed=true
    done < <(_zfs_mounted_under_mnt)

    ! $failed
}

_log_pool_mount_state() {
    local pool="$1"
    zfs list -r -t all -o name,type,mounted,mountpoint "$pool" 2>/dev/null || true
}

_log_pool_mount_namespaces() {
    local pool="$1" proc pid ns comm count=0
    declare -A seen=()
    for proc in /proc/[0-9]*; do
        pid="${proc##*/}"
        [[ "$pid" == 1 || "$pid" == "$$" || "$pid" == "$BASHPID" ]] && continue
        grep -Eq " - zfs ${pool}(/| )" "$proc/mountinfo" 2>/dev/null || continue
        ns=$(readlink "$proc/ns/mnt" 2>/dev/null || true)
        [[ -n "$ns" && -n "${seen[$ns]:-}" ]] && continue
        seen[$ns]=1
        comm=$(ps -p "$pid" -o comm= 2>/dev/null || true)
        log_warn "  namespace ${ns:-unknown}: sample pid $pid ($comm)"
        grep -E " - zfs ${pool}(/| )" "$proc/mountinfo" 2>/dev/null \
            | head -5 \
            | while IFS= read -r line; do
                log_warn "    $line"
              done || true
        count=$((count + 1))
    done
    [[ $count -gt 0 ]] || log_warn "  no process mount namespaces show $pool zfs mounts"
}

_try_export_pool() {
    local pool="$1" mode="${2:-normal}" output
    if [[ "$mode" == force ]]; then
        if output=$(zpool export -f "$pool" 2>&1); then
            return 0
        fi
    else
        if output=$(zpool export "$pool" 2>&1); then
            return 0
        fi
    fi

    while IFS= read -r line; do
        [[ -n "$line" ]] && log_warn "  zpool export ${mode}: $line"
    done <<< "$output"
    return 1
}

prepare_target_mount_root() {
    mkdir -p /mnt
    if ! mountpoint -q /mnt; then
        mount --bind /mnt /mnt
    fi
    # Keep target mounts out of live-system service mount namespaces.
    mount --make-rprivate /mnt
}

# /dev/sda3 → /dev/sda, /dev/nvme0n1p3 → /dev/nvme0n1, /dev/mmcblk0p2 → /dev/mmcblk0.
_partition_to_disk() {
    local path="$1"
    case "$path" in
        /dev/nvme*n*p[0-9]*|/dev/mmcblk*p[0-9]*|/dev/loop*p[0-9]*)
            echo "${path%p[0-9]*}" ;;
        /dev/*[0-9])
            echo "${path%%[0-9]*}" ;;
        *)
            echo "$path" ;;
    esac
}

# Return 0 iff every leaf vdev of imported pool $1 lives on a JODI_TARGET_DISKS
# disk. Logs each mismatched vdev. Returns 1 if any vdev is on an unrelated disk
# or cannot be resolved (missing/UNAVAIL).
_pool_vdevs_on_target_disks() {
    local pool="$1"
    local -A target_disks=()
    local disk_id resolved
    for disk_id in "${JODI_DISK_IDS[@]}"; do
        resolved=$(readlink -f "$disk_id" 2>/dev/null) || continue
        target_disks["$resolved"]=1
    done

    local vdev_count=0 mismatch=0
    local vdev_path resolved_vdev parent_disk
    while read -r vdev_path; do
        vdev_count=$((vdev_count + 1))
        if ! resolved_vdev=$(readlink -f "$vdev_path" 2>/dev/null); then
            log_warn "  pool '$pool' vdev '$vdev_path' cannot be resolved"
            mismatch=1
            continue
        fi
        parent_disk=$(_partition_to_disk "$resolved_vdev")
        if [[ -z "${target_disks[$parent_disk]:-}" ]]; then
            log_warn "  pool '$pool' vdev '$vdev_path' is on '$parent_disk' — not in JODI_TARGET_DISKS"
            mismatch=1
        fi
    done < <(zpool status -P "$pool" 2>/dev/null | awk '
        $1 ~ /^\// { print $1; next }
        $2 ~ /^(UNAVAIL|REMOVED|FAULTED)$/ { print "UNRESOLVABLE:" $1 }
    ')

    if [[ $vdev_count -eq 0 ]]; then
        log_warn "  pool '$pool' has no resolvable vdev paths"
        return 1
    fi
    return $mismatch
}

# --- Step 2: wipe ---
wipe_disks() {
    [[ "$JODI_WIPE" == "yes" ]] || die "Set JODI_WIPE=yes to confirm destructive wipe"

    _kill_chroot_procs
    umount -R /mnt 2>/dev/null || true

    for pool in "$JODI_RPOOL_NAME" "$JODI_BPOOL_NAME"; do
        if zpool list "$pool" &>/dev/null; then
            if [[ "$JODI_FORCE_REUSE_POOL_NAMES" == "yes" ]]; then
                log_warn "JODI_FORCE_REUSE_POOL_NAMES=yes — destroying existing '$pool' without vdev-membership check"
            elif ! _pool_vdevs_on_target_disks "$pool"; then
                die "Existing pool '$pool' has vdevs outside JODI_TARGET_DISKS. Refusing to touch it. Rename the existing pool, or set JODI_FORCE_REUSE_POOL_NAMES=yes to override."
            else
                log_info "Existing pool '$pool' vdevs are all on target disks — safe to reset"
            fi
            log_info "Destroying existing pool: $pool"
            zpool export -f "$pool" 2>/dev/null || zpool destroy -f "$pool" \
                || log_warn "Could not destroy $pool — will clear labels during wipe"
        fi
    done

    for disk_id in "${JODI_DISK_IDS[@]}"; do
        local dev
        dev=$(readlink -f "$disk_id")
        log_info "Wiping $dev"
        swapoff "$dev" 2>/dev/null || true
        mdadm --zero-superblock --force "$dev" 2>/dev/null || true
        # Clear ZFS labels on partition devices while the kernel still knows them.
        # wipefs on the whole disk does not reach labels stored inside partition extents.
        zpool labelclear -f "${disk_id}-part3" 2>/dev/null || true
        zpool labelclear -f "${disk_id}-part4" 2>/dev/null || true
        wipefs --all --force "$dev"
        sgdisk --zap-all "$dev"
        zpool labelclear -f "$dev" 2>/dev/null || true
        log_info "  wiped"
    done
}

# --- Step 3: partition ---
partition_disks() {
    for disk_id in "${JODI_DISK_IDS[@]}"; do
        local dev
        dev=$(readlink -f "$disk_id")
        log_info "Partitioning $dev"
        sgdisk -a1 -n"1:24K:+1000K" -t"1:EF02" "$dev"              # BIOS boot
        sgdisk      -n"2:1M:+512M"   -t"2:EF00" "$dev"              # EFI
        sgdisk      -n"3:0:+${JODI_BPOOL_SIZE}" -t"3:BF01" "$dev"   # bpool
        sgdisk      -n"4:0:0"        -t"4:BF00" "$dev"              # rpool
        partprobe "$dev" 2>/dev/null || true
        udevadm settle
    done
}

_part_id() { echo "${1}-part${2}"; }

# Resolves the first target disk's partition-2 (the ESP) to a /dev path.
# Used by the UEFI chroot-config stage to format and mount /boot/efi.
_esp_partition_path() {
    [[ ${#JODI_DISK_IDS[@]} -gt 0 ]] || { echo "JODI_DISK_IDS empty" >&2; return 1; }
    readlink -f "$(_part_id "${JODI_DISK_IDS[0]}" 2)"
}

_pool_topology() {
    local n="$1"
    local choice="${JODI_TOPOLOGY:-auto}"
    case "$choice" in
        auto)
            # Keep auto conservative. Parity topologies are valid, but they
            # should be explicit because they are harder to recover and tune.
            if   [[ $n -eq 1 ]]; then echo ""
            elif [[ $n -eq 2 ]]; then echo "mirror"
            else die "JODI_TOPOLOGY=auto is ambiguous for $n disks; set JODI_TOPOLOGY=mirror|raidz1|raidz2|raidz3"
            fi ;;
        single) [[ $n -eq 1 ]] || die "JODI_TOPOLOGY=single requires 1 disk, got $n"
                echo "" ;;
        mirror) [[ $n -ge 2 ]] || die "JODI_TOPOLOGY=mirror requires 2+ disks, got $n"
                echo "mirror" ;;
        raidz|raidz1)
                [[ $n -ge 3 ]] || die "JODI_TOPOLOGY=raidz1 requires 3+ disks, got $n"
                echo "raidz" ;;
        raidz2) [[ $n -ge 4 ]] || die "JODI_TOPOLOGY=raidz2 requires 4+ disks, got $n"
                echo "raidz2" ;;
        raidz3) [[ $n -ge 5 ]] || die "JODI_TOPOLOGY=raidz3 requires 5+ disks, got $n"
                echo "raidz3" ;;
        *)      die "Unknown JODI_TOPOLOGY: $choice (use auto|single|mirror|raidz1|raidz2|raidz3)" ;;
    esac
}

resolved_pool_topology() {
    local n=0 topology
    for _d in $JODI_TARGET_DISKS; do n=$((n + 1)); done
    topology=$(_pool_topology "$n")
    [[ -n "$topology" ]] || topology="single"
    echo "$topology"
}

# --- TUI: pick pool topology once the disk count is known ---
topology_picker_tui() {
    [[ "${JODI_TOPOLOGY:-auto}" != "auto" ]] && return 0
    [[ -n "$JODI_TARGET_DISKS" ]] || return 0

    local n=0
    for _d in $JODI_TARGET_DISKS; do n=$((n + 1)); done
    [[ $n -le 1 ]] && return 0   # nothing to choose for single-disk

    [[ -t 0 && -t 1 ]] || return 0
    command -v whiptail &>/dev/null || return 0

    local -a items=()
    items+=("mirror" "$n-way mirror (recommended for root)")
    [[ $n -ge 3 ]] && items+=("raidz1" "raidz1 across $n disks")
    [[ $n -ge 4 ]] && items+=("raidz2" "raidz2 across $n disks (double parity)")
    [[ $n -ge 5 ]] && items+=("raidz3" "raidz3 across $n disks (triple parity)")

    JODI_TOPOLOGY=$(whiptail --title "Pool topology" --menu \
        "Choose vdev topology for ${n}-disk rpool/bpool.\nMirror is generally recommended for root pools; larger arrays belong in a separate data pool added after first boot." \
        17 72 "${#items[@]}" "${items[@]}" 3>&1 1>&2 2>&3) \
        || die "Topology selection cancelled"
    log_info "Selected topology: $JODI_TOPOLOGY"
}

# --- Step 4: create bpool ---
create_bpool() {
    local -a parts=()
    for disk_id in "${JODI_DISK_IDS[@]}"; do parts+=("$(_part_id "$disk_id" 3)"); done
    local topology
    topology=$(_pool_topology "${#parts[@]}")
    local -a topology_args=()
    [[ -n "$topology" ]] && topology_args=("$topology")
    log_info "Creating bpool ($topology ${parts[*]})"
    zpool create -f \
        -o ashift=12 \
        -o autotrim=on \
        -o compatibility=grub2 \
        -o cachefile=/etc/zfs/zpool.cache \
        -O devices=off \
        -O acltype=posixacl -O xattr=sa \
        -O compression=lz4 \
        -O normalization=formD \
        -O relatime=on \
        -O canmount=off -O mountpoint=/boot \
        -R /mnt \
        "$JODI_BPOOL_NAME" "${topology_args[@]}" "${parts[@]}"
}

# --- Step 5: create rpool ---
create_rpool() {
    local -a parts=()
    for disk_id in "${JODI_DISK_IDS[@]}"; do parts+=("$(_part_id "$disk_id" 4)"); done
    local topology
    topology=$(_pool_topology "${#parts[@]}")
    local -a topology_args=()
    [[ -n "$topology" ]] && topology_args=("$topology")
    log_info "Creating rpool ($topology ${parts[*]}) — encryption: $JODI_ENCRYPTION"

    local -a enc_args=()
    local key_file=""
    case "$JODI_ENCRYPTION" in
        none)   ;;
        native)
            [[ -n "$JODI_ZFS_PASSPHRASE" ]] || die "JODI_ZFS_PASSPHRASE is required for native encryption"
            key_file="$(mktemp /tmp/jodi-zfs-key.XXXXXX)"
            chmod 600 "$key_file"
            printf '%s\n' "$JODI_ZFS_PASSPHRASE" > "$key_file"
            enc_args=(-O encryption=on -O keyformat=passphrase -O keylocation="file://$key_file")
            ;;
        *)      die "Unknown encryption type: $JODI_ENCRYPTION" ;;
    esac

    {
        local zpool_output
        if ! zpool_output=$(zpool create -f \
            -o ashift=12 \
            -o autotrim=on \
            -o cachefile=/etc/zfs/zpool.cache \
            -O acltype=posixacl -O xattr=sa \
            -O dnodesize=auto \
            -O compression=lz4 \
            -O normalization=formD \
            -O relatime=on \
            -O canmount=off -O mountpoint=/ \
            "${enc_args[@]}" \
            -R /mnt \
            "$JODI_RPOOL_NAME" "${topology_args[@]}" "${parts[@]}" 2>&1); then
            log_error "Failed to create $JODI_RPOOL_NAME"
            [[ -n "$zpool_output" ]] && log_error "$zpool_output"
            return 1
        fi

        if [[ "$JODI_ENCRYPTION" == native ]]; then
            zfs set keylocation=prompt "$JODI_RPOOL_NAME"
        fi
    } || {
        [[ -n "$key_file" ]] && rm -f "$key_file"
        return 1
    }

    if [[ -n "$key_file" ]]; then
        rm -f "$key_file"
    fi
}

# --- Step 6: create dataset tree ---
create_datasets() {
    local be="$JODI_RPOOL_NAME/ROOT/$JODI_BOOT_ENV"
    log_info "Creating dataset tree under $be"

    # Container datasets — not mounted themselves
    zfs create -o canmount=off -o mountpoint=none "$JODI_RPOOL_NAME/ROOT"
    zfs create -o canmount=off -o mountpoint=none "$JODI_BPOOL_NAME/BOOT"

    # Actual boot environment root
    zfs create -o canmount=noauto -o mountpoint=/ "$be"
    zfs mount "$be"

    # Boot dataset
    zfs create -o mountpoint=/boot "$JODI_BPOOL_NAME/BOOT/$JODI_BOOT_ENV"

    # home/root needs 700
    zfs create "$JODI_RPOOL_NAME/home"
    zfs create -o mountpoint=/root "$JODI_RPOOL_NAME/home/root"
    chmod 700 /mnt/root

    # var subtree — containers then leaves
    zfs create -o canmount=off "$JODI_RPOOL_NAME/var"
    zfs create -o canmount=off "$JODI_RPOOL_NAME/var/lib"
    zfs create "$JODI_RPOOL_NAME/var/log"
    zfs create "$JODI_RPOOL_NAME/var/spool"
    zfs create -o com.sun:auto-snapshot=false "$JODI_RPOOL_NAME/var/cache"

    # Service datasets
    zfs create "$JODI_RPOOL_NAME/srv"
    zfs create -o canmount=off "$JODI_RPOOL_NAME/usr"
    zfs create "$JODI_RPOOL_NAME/usr/local"
    zfs create "$JODI_RPOOL_NAME/var/www"

    # /tmp — no snapshots
    zfs create -o com.sun:auto-snapshot=false -o mountpoint=/tmp "$JODI_RPOOL_NAME/tmp"
    chmod 1777 /mnt/tmp
}

# --- Bind-mount host fs into chroot so ZFS tools work inside ---
setup_chroot_mounts() {
    mount --rbind /dev  /mnt/dev
    mount --make-rprivate /mnt/dev
    mount --rbind /proc /mnt/proc
    mount --make-rprivate /mnt/proc
    mount --rbind /sys  /mnt/sys
    mount --make-rprivate /mnt/sys
}

teardown_chroot_mounts() {
    _kill_chroot_procs
    _kill_mnt_holders

    # Bind mounts and tmpfs mounts sit above the ZFS tree and must go first.
    _mnt_mounts_by_type non-zfs | xargs -r umount -lf 2>/dev/null || true

    # Do not lazy-unmount ZFS: it detaches /mnt while leaving the pool busy.
    _unmount_target_zfs || true
}

# --- Step 9: prime zfs-list.cache inside the chroot ---
# Must be called after setup_chroot_mounts.
prime_zfs_list_cache() {
    log_info "Writing zfs-list.cache..."

    local cache_dir="/mnt/etc/zfs/zfs-list.cache"
    local props="name,mountpoint,canmount,atime,relatime,devices,exec\
,readonly,setuid,nbmand,encroot,keylocation\
,org.openzfs.systemd:requires,org.openzfs.systemd:requires-mounts-for\
,org.openzfs.systemd:before,org.openzfs.systemd:after\
,org.openzfs.systemd:wanted-by,org.openzfs.systemd:required-by\
,org.openzfs.systemd:nofail,org.openzfs.systemd:ignore"

    mkdir -p "$cache_dir"

    for pool in "$JODI_RPOOL_NAME" "$JODI_BPOOL_NAME"; do
        local cache_file="$cache_dir/$pool"
        local tmp_file="/tmp/jodi-zfs-list-cache.$pool"

        zfs list -H -t filesystem -o "$props" -r "$pool" \
            | sort \
            | awk 'BEGIN { FS=OFS="\t" }
                   $2 == "/mnt" { $2 = "/" }
                   $2 ~ "^/mnt/" { sub("^/mnt", "", $2) }
                   { print }' > "$tmp_file"

        [[ -s "$tmp_file" ]] || die "Cacher produced empty $cache_file"
        if awk -F '\t' '$2 == "/mnt" || $2 ~ "^/mnt/" { found=1 } END { exit found ? 0 : 1 }' "$tmp_file"; then
            log_warn "zfs-list.cache for $pool still contains /mnt mountpoints:"
            awk -F '\t' '$2 == "/mnt" || $2 ~ "^/mnt/" { print }' "$tmp_file" >&2 || true
            rm -f "$tmp_file"
            die "altroot stripping failed"
        fi

        mv "$tmp_file" "$cache_file"
    done

    log_info "zfs-list.cache primed"
}

# --- Step 10: install GRUB ---
install_grub() {
    log_info "Installing GRUB ($JODI_FIRMWARE)..."
    local grub_default=/mnt/etc/default/grub
    local linux_cmdline="root=ZFS=${JODI_RPOOL_NAME}/ROOT/${JODI_BOOT_ENV} console=tty0"

    if [[ "$JODI_FIRMWARE" == uefi ]]; then
        chroot /mnt grub-install --target=x86_64-efi \
            --efi-directory=/boot/efi \
            --bootloader-id=debian \
            --removable \
            --no-nvram \
            --recheck --no-floppy
    else
        for disk_id in "${JODI_DISK_IDS[@]}"; do
            local dev
            dev=$(readlink -f "$disk_id")
            log_info "  grub-install on $dev"
            chroot /mnt grub-install "$dev"
        done
    fi

    if [[ "$JODI_SERIAL_CONSOLE" == yes ]]; then
        linux_cmdline+=" console=ttyS0,115200n8"
    fi
    if [[ -n "$JODI_BOOT_OPTIONS" ]]; then
        linux_cmdline+=" $JODI_BOOT_OPTIONS"
    fi

    if grep -q '^GRUB_CMDLINE_LINUX=' "$grub_default"; then
        sed -i "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"$linux_cmdline\"|" "$grub_default"
    else
        echo "GRUB_CMDLINE_LINUX=\"$linux_cmdline\"" >> "$grub_default"
    fi
    # Remove quiet for visible boot output.
    if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$grub_default"; then
        sed -i 's|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=""|' "$grub_default"
    else
        echo 'GRUB_CMDLINE_LINUX_DEFAULT=""' >> "$grub_default"
    fi

    if [[ "$JODI_SERIAL_CONSOLE" == yes ]]; then
        if grep -q '^#\?GRUB_TERMINAL=' "$grub_default"; then
            sed -i 's|^#\?GRUB_TERMINAL=.*|GRUB_TERMINAL="serial console"|' "$grub_default"
        else
            echo 'GRUB_TERMINAL="serial console"' >> "$grub_default"
        fi
        if grep -q '^#\?GRUB_SERIAL_COMMAND=' "$grub_default"; then
            sed -i 's|^#\?GRUB_SERIAL_COMMAND=.*|GRUB_SERIAL_COMMAND="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"|' "$grub_default"
        else
            echo 'GRUB_SERIAL_COMMAND="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"' >> "$grub_default"
        fi
    else
        if grep -q '^#\?GRUB_TERMINAL=' "$grub_default"; then
            sed -i 's|^#\?GRUB_TERMINAL=.*|GRUB_TERMINAL=console|' "$grub_default"
        else
            echo 'GRUB_TERMINAL=console' >> "$grub_default"
        fi
    fi

    chroot /mnt update-grub
}

# --- Step 11: snapshot ---
snapshot_install() {
    log_info "Taking @install snapshot..."
    zfs snapshot -r "${JODI_RPOOL_NAME}@install"
    zfs snapshot -r "${JODI_BPOOL_NAME}@install"
}

# --- Step 12: export pools ---
export_pools() {
    log_info "Exporting pools..."
    teardown_chroot_mounts

    local pool attempts
    for pool in "$JODI_BPOOL_NAME" "$JODI_RPOOL_NAME"; do
        attempts=0
        while zpool list "$pool" &>/dev/null && ! _try_export_pool "$pool"; do
            attempts=$((attempts + 1))
            [[ $attempts -ge 5 ]] && {
                log_warn "Remaining /mnt holders:"
                _log_mnt_holders
                log_warn "Remaining /mnt mounts:"
                findmnt -R /mnt 2>/dev/null || true
                log_warn "ZFS mount state for $pool:"
                _log_pool_mount_state "$pool"
                log_warn "Process mount namespaces containing $pool:"
                _log_pool_mount_namespaces "$pool"
                die "Failed to export $pool"
            }

            log_warn "Pool $pool busy, tearing down holders..."
            teardown_chroot_mounts
            _try_export_pool "$pool" force && break
            sleep 2
        done
    done
    log_info "Pools exported"
}

stage_disks() {
    log_stage "disks"
    resolve_disks
    wipe_disks
    partition_disks
    prepare_target_mount_root
    create_bpool
    create_rpool
    create_datasets
}
