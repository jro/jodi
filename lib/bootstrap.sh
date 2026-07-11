#!/usr/bin/env bash
# Stage 0: idempotent dependency check/install
# Source from jodi.sh — do not execute directly

# Split into two tiers so the TUI fires within seconds, not after a 5-10 min
# ZFS DKMS build. Anything required by stage_input (whiptail, curl for recipes,
# nmcli/lsblk which the live ISO already has) goes in TUI_PKGS. Everything else
# the install actually needs goes in INSTALL_PKGS and is deferred until after
# the user confirms.
JODI_TUI_PKGS=(
    whiptail
    network-manager
    systemd-timesyncd
    curl
)

JODI_INSTALL_PKGS=(
    debootstrap
    zfsutils-linux
    gdisk
    dosfstools
    openssh-server
)

_is_jodi_package_pool() {
    [[ -r "$1/Packages.gz" && -d "$1/pool" ]]
}

find_jodi_package_pool() {
    local -a candidates=(
        /run/live/medium/jodi-pool
        /lib/live/mount/medium/jodi-pool
        /cdrom/jodi-pool
    )
    local candidate
    for candidate in "${candidates[@]}"; do
        if _is_jodi_package_pool "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    log_info "No ISO-local package pool found"
    return 1
}

configure_live_local_package_pool() {
    local package_pool
    if ! package_pool="$(find_jodi_package_pool)"; then
        return 0
    fi

    local sources=/etc/apt/sources.list
    local source_line="deb [trusted=yes] file:$package_pool ./"
    if grep -Fxq "$source_line" "$sources" 2>/dev/null; then
        return 0
    fi

    log_info "Using ISO-local package pool for live dependencies: $package_pool"
    local tmp_sources
    tmp_sources="$(mktemp /etc/apt/sources.list.jodi.XXXXXX)"
    {
        printf '%s\n' "$source_line"
        cat "$sources"
    } > "$tmp_sources"
    mv "$tmp_sources" "$sources"
}

configure_target_local_package_pool() {
    local package_pool
    if ! package_pool="$(find_jodi_package_pool)"; then
        log_info "No ISO-local package pool found; using network apt sources"
        return 0
    fi

    log_info "Using ISO-local package pool: $package_pool"
    mkdir -p /mnt/media/jodi-pool
    if ! mountpoint -q /mnt/media/jodi-pool; then
        mount --bind "$package_pool" /mnt/media/jodi-pool
    fi
    if [[ ! -r /mnt/media/jodi-pool/Packages && ! -r /mnt/media/jodi-pool/Packages.gz ]]; then
        die "ISO-local package pool bind mount is invalid: /mnt/media/jodi-pool has no Packages index"
    fi

    local source_line="deb [trusted=yes] file:/media/jodi-pool ./"
    if ! grep -Fxq "$source_line" /mnt/etc/apt/sources.list; then
        local tmp_sources
        tmp_sources="$(mktemp /mnt/etc/apt/sources.list.jodi.XXXXXX)"
        {
            printf '%s\n' "$source_line"
            cat /mnt/etc/apt/sources.list
        } > "$tmp_sources"
        mv "$tmp_sources" /mnt/etc/apt/sources.list
    fi
}

cleanup_target_local_package_pool() {
    if [[ -f /mnt/etc/apt/sources.list ]]; then
        sed -i '\|^deb \[trusted=yes\] file:/media/jodi-pool \./$|d' /mnt/etc/apt/sources.list
    fi
    if [[ -d /mnt/var/lib/apt/lists ]]; then
        rm -f /mnt/var/lib/apt/lists/*_media_jodi-pool_* 2>/dev/null || true
    fi
    if mountpoint -q /mnt/media/jodi-pool; then
        umount /mnt/media/jodi-pool || true
    fi
    rmdir /mnt/media/jodi-pool 2>/dev/null || true
}

ensure_apt_sources() {
    local sources=/etc/apt/sources.list
    if grep -q 'contrib' "$sources" 2>/dev/null; then
        return 0
    fi
    log_info "Adding contrib/non-free to apt sources (required for zfsutils-linux)"
    # Append contrib and non-free to any existing main lines
    sed -i '/file:/!s/\bmain\b/main contrib non-free non-free-firmware/g' "$sources"
    apt-get update -qq
}

_install_missing() {
    local -a missing=()
    local pkg
    for pkg in "$@"; do
        dpkg -s "$pkg" &>/dev/null || missing+=("$pkg")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_info "Installing: ${missing[*]}"
        apt-get install -y "${missing[@]}"
    fi
}

show_zfs_dkms_notice() {
    local msg
    msg="JODI uses OpenZFS for the target disks.

Because Linux and OpenZFS use different licenses, Debian ships ZFS as source code that is built on this machine instead of as a ready-made kernel module.

The next step will compile the ZFS module for this live installer session. This is normal and may take several minutes. The installed system will compile its own ZFS module later for its own kernel."

    if [[ "${JODI_ASSUME_DEFAULTS:-no}" != yes && -t 0 && -t 1 ]] && command -v whiptail >/dev/null 2>&1; then
        whiptail --title "ZFS module build" --msgbox "$msg" 15 76
    else
        log_info "$msg"
    fi
}

# Fast path: just what stage_input needs (whiptail, curl). Runs before any
# user prompt so the TUI appears within seconds.
ensure_tui_deps() {
    configure_live_local_package_pool
    ensure_apt_sources
    _install_missing "${JODI_TUI_PKGS[@]}"
}

# Heavy path: ZFS, debootstrap, partitioning tools, ZFS DKMS module build.
# Runs after stage_input confirmation so the user doesn't sit through a 5-10
# min DKMS compile only to cancel at the disk picker.
ensure_install_deps() {
    configure_live_local_package_pool
    # Network setup happens in stage_input. Refresh package metadata here so
    # zfsutils-linux/DKMS installs do not depend on whatever the live ISO booted with.
    apt-get update -qq

    # Pre-answer ZFS DKMS dialogs up front so no interactive prompts appear.
    # unknown-arch-32bit-confirm: triggered by the +deb13 suffix in the kernel version
    echo "zfs-dkms zfs-dkms/unknown-arch-32bit-confirm boolean false" | debconf-set-selections

    _install_missing "${JODI_INSTALL_PKGS[@]}"

    # Load ZFS kernel module — build via DKMS if not already present (live ISO kernels)
    if ! lsmod | grep -q '^zfs '; then
        if ! modprobe zfs 2>/dev/null; then
            show_zfs_dkms_notice
            log_info "ZFS kernel module not found — building via DKMS."
            log_info "Heads up: this typically takes 5-10 minutes on first run."
            if ! apt-get install -y "linux-headers-$(uname -r)" zfs-dkms; then
                log_error "=== DKMS build failed — make.log ==="
                cat /var/lib/dkms/zfs/*/build/make.log 2>/dev/null || true
                die "ZFS DKMS build failed (see make.log above)"
            fi
            modprobe zfs || die "Failed to load ZFS module after DKMS build"
        fi
        log_info "ZFS module loaded"
    fi
}

