#!/usr/bin/env bash
# JODI — jro's Own Debian Installer
# Usage: [env vars] bash jodi.sh
#
# Key env vars:
#   JODI_TARGET_DISKS  — space-separated disk names, e.g. "vda vdb"
#   JODI_WIPE          — must be "yes" to allow destructive wipe
#   JODI_FORCE_REUSE_POOL_NAMES — "yes" skips vdev-membership check before destroying rpool/bpool
#   JODI_FIRMWARE      — auto (default; detects /sys/firmware/efi) | bios | uefi
#   JODI_SERIAL_CONSOLE — yes/no add console=ttyS0,115200n8 to installed kernel
#   JODI_ENCRYPTION    — none (default) | native
#   JODI_ZFS_PASSPHRASE — passphrase for JODI_ENCRYPTION=native
#   JODI_HOSTNAME      — target hostname (default: debian)
#   JODI_LOCALE        — locale for the installed system
#   JODI_TIMEZONE      — timezone for the installed system
#   JODI_BOOT_OPTIONS  — extra Linux kernel boot options for installed GRUB
#   JODI_SYNC_CLOCK    — yes/no best-effort live clock sync before apt work
#   JODI_ASSUME_DEFAULTS — yes/no use defaults for optional prompts
#   JODI_LOG_FILE      — path to write install log (default: /tmp/jodi-install.log)
set -euo pipefail

JODI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export JODI_LOG_FILE="${JODI_LOG_FILE:-/tmp/jodi-install.log}"
export DEBIAN_FRONTEND=noninteractive

source "$JODI_DIR/lib/log.sh"
source "$JODI_DIR/lib/bootstrap.sh"
source "$JODI_DIR/lib/ui.sh"
source "$JODI_DIR/lib/network.sh"
source "$JODI_DIR/lib/disks.sh"

JODI_HOSTNAME_DEFAULT="${JODI_HOSTNAME_DEFAULT:-debian}"
JODI_HOSTNAME="${JODI_HOSTNAME:-}"
JODI_LOCALE_DEFAULT="${JODI_LOCALE_DEFAULT:-en_US.UTF-8}"
JODI_LOCALE="${JODI_LOCALE:-}"
JODI_TIMEZONE_DEFAULT="${JODI_TIMEZONE_DEFAULT:-}"
if [[ -z "$JODI_TIMEZONE_DEFAULT" ]]; then
    if [[ -r /etc/timezone ]]; then
        JODI_TIMEZONE_DEFAULT="$(< /etc/timezone)"
    else
        JODI_TIMEZONE_DEFAULT="UTC"
    fi
fi
JODI_TIMEZONE="${JODI_TIMEZONE:-}"
JODI_BOOT_OPTIONS="${JODI_BOOT_OPTIONS:-}"
JODI_SYNC_CLOCK="${JODI_SYNC_CLOCK:-yes}"
JODI_SYNC_CLOCK_TIMEOUT="${JODI_SYNC_CLOCK_TIMEOUT:-20}"
JODI_ASSUME_DEFAULTS="${JODI_ASSUME_DEFAULTS:-no}"
JODI_MIRROR="${JODI_MIRROR:-http://deb.debian.org/debian}"
JODI_ROOT_PASSWORD="${JODI_ROOT_PASSWORD:-}"
JODI_USER="${JODI_USER:-}"
JODI_USER_PASSWORD="${JODI_USER_PASSWORD:-}"
JODI_ZFS_PASSPHRASE="${JODI_ZFS_PASSPHRASE:-}"
JODI_FIRMWARE="${JODI_FIRMWARE:-auto}"
JODI_TOPOLOGY="${JODI_TOPOLOGY:-auto}"
# JODI_TASKS — unset means "ask in TUI / skip if no TUI". Empty means "skip
# explicitly". "tui" means interactive tasksel inside chroot. Anything else is
# treated as a space-separated task list (e.g. "ssh-server xfce-desktop").
# Deliberately NOT defaulted so we can distinguish unset from set-to-empty.
JODI_SERIAL_CONSOLE="${JODI_SERIAL_CONSOLE:-no}"

# Resolve auto → bios|uefi based on the live environment.
case "$JODI_FIRMWARE" in
    auto)
        if [[ -d /sys/firmware/efi ]]; then JODI_FIRMWARE=uefi
        else                                JODI_FIRMWARE=bios
        fi
        ;;
    bios|uefi) ;;
    *) echo "JODI_FIRMWARE must be auto|bios|uefi (got '$JODI_FIRMWARE')" >&2; exit 1 ;;
esac

case "$JODI_SERIAL_CONSOLE" in
    yes|no) ;;
    *) echo "JODI_SERIAL_CONSOLE must be yes|no (got '$JODI_SERIAL_CONSOLE')" >&2; exit 1 ;;
esac
export JODI_FIRMWARE JODI_SERIAL_CONSOLE

validate_install_settings() {
    [[ "$JODI_LOCALE" =~ ^[A-Za-z0-9_.@-]+$ ]] \
        || die "Invalid locale: $JODI_LOCALE"
    [[ "$JODI_TIMEZONE" =~ ^[A-Za-z0-9_+./-]+$ ]] \
        || die "Invalid timezone: $JODI_TIMEZONE"
    [[ "$JODI_TIMEZONE" != /* && "$JODI_TIMEZONE" != *..* ]] \
        || die "Invalid timezone path: $JODI_TIMEZONE"
    [[ "$JODI_BOOT_OPTIONS" != *$'\n'* && "$JODI_BOOT_OPTIONS" != *\"* \
        && "$JODI_BOOT_OPTIONS" != *\\* && "$JODI_BOOT_OPTIONS" != *\|* \
        && "$JODI_BOOT_OPTIONS" != *\&* ]] \
        || die "Boot options must not contain newlines, quotes, backslashes, pipes, or ampersands"
    case "$JODI_ASSUME_DEFAULTS" in
        yes|no) ;;
        *) die "JODI_ASSUME_DEFAULTS must be yes|no (got '$JODI_ASSUME_DEFAULTS')" ;;
    esac
}

storage_options_tui() {
    if [[ -z "$JODI_ENCRYPTION" ]]; then
        if [[ "$JODI_ASSUME_DEFAULTS" != yes && -t 0 && -t 1 ]] && command -v whiptail >/dev/null 2>&1; then
            JODI_ENCRYPTION=$(whiptail --title "Storage options" --menu \
                "Choose root-pool encryption. Native ZFS encryption is intended for local workstation unlock at boot; /boot remains unencrypted." \
                16 78 2 \
                none   "No encryption (default)" \
                native "ZFS native encryption; prompt at local console on boot" \
                3>&1 1>&2 2>&3) || die "Storage options cancelled"
        else
            JODI_ENCRYPTION=none
            log_info "Storage encryption: JODI_ENCRYPTION=none (default)"
        fi
    else
        log_info "Storage encryption: JODI_ENCRYPTION=$JODI_ENCRYPTION"
    fi

    case "$JODI_ENCRYPTION" in
        none) ;;
        native)
            if [[ "$JODI_ASSUME_DEFAULTS" != yes && -t 0 && -t 1 ]] && command -v whiptail >/dev/null 2>&1; then
                ui_msgbox "ZFS native encryption" \
                    "JODI will encrypt rpool data with ZFS native encryption.\n\n/boot remains unencrypted so the firmware and bootloader can load the kernel and initramfs.\n\nYou must enter the ZFS passphrase at this machine's console on every boot. Dataset names, snapshot names, and ZFS properties are still visible."
            fi
            prompt_zfs_native_passphrase
            ;;
        *) die "Unknown encryption type: $JODI_ENCRYPTION" ;;
    esac
}

prompt_zfs_native_passphrase() {
    if [[ -n "$JODI_ZFS_PASSPHRASE" ]]; then
        log_info "ZFS native encryption passphrase: set"
    else
        ui_password JODI_ZFS_PASSPHRASE "ZFS passphrase" "Passphrase for encrypted rpool:"
    fi
    [[ ${#JODI_ZFS_PASSPHRASE} -ge 8 ]] \
        || die "ZFS native encryption passphrase must be at least 8 characters"
}

stage_bootstrap() {
    log_stage "bootstrap"
    ensure_tui_deps
}

stage_install_deps() {
    log_stage "install-deps"
    ensure_install_deps
}

stage_debootstrap() {
    log_stage "debootstrap"

    # tmpfs on /mnt/run needed before debootstrap (systemd expects it)
    mkdir -p /mnt/run
    mount -t tmpfs tmpfs /mnt/run
    mkdir -p /mnt/run/lock

    log_info "Running debootstrap trixie → /mnt"
    debootstrap \
        --components=main,contrib,non-free,non-free-firmware \
        trixie /mnt "$JODI_MIRROR"

    # Copy live environment's pool cache into the target
    mkdir -p /mnt/etc/zfs
    cp /etc/zfs/zpool.cache /mnt/etc/zfs/

    log_info "debootstrap complete"
}

persist_install_log() {
    if [[ -f "$JODI_LOG_FILE" ]]; then
        log_info "Persisting install log to /var/log/jodi-install.log"
        mkdir -p /mnt/var/log
        cp "$JODI_LOG_FILE" /mnt/var/log/jodi-install.log
        chmod 0600 /mnt/var/log/jodi-install.log
    else
        log_warn "Install log not found, skipping persistence: $JODI_LOG_FILE"
    fi
}

stage_chroot_config() {
    log_stage "chroot-config"

    setup_chroot_mounts

    # Prevent package postinst scripts from starting daemons inside the chroot.
    # Without this, NetworkManager/sshd start during apt install, hold ZFS mounts
    # open, and block pool export. policy-rc.d returning 101 is the standard
    # Debian mechanism used by debootstrap itself.
    cat > /mnt/usr/sbin/policy-rc.d <<'EOF'
#!/bin/sh
exit 101
EOF
    chmod +x /mnt/usr/sbin/policy-rc.d

    # Hostname
    echo "$JODI_HOSTNAME" > /mnt/etc/hostname
    cat > /mnt/etc/hosts <<EOF
127.0.0.1   localhost
127.0.1.1   $JODI_HOSTNAME
::1         localhost ip6-localhost ip6-loopback
ff02::1     ip6-allnodes
ff02::2     ip6-allrouters
EOF

    # apt sources
    cat > /mnt/etc/apt/sources.list <<EOF
deb $JODI_MIRROR trixie main contrib non-free non-free-firmware
deb $JODI_MIRROR trixie-updates main contrib non-free non-free-firmware
deb http://deb.debian.org/debian-security trixie-security main contrib non-free non-free-firmware
EOF

    configure_target_local_package_pool
    chroot /mnt apt-get update -qq

    # Locale / timezone
    chroot /mnt apt-get install -y locales tzdata
    echo "$JODI_LOCALE UTF-8" >> /mnt/etc/locale.gen
    chroot /mnt locale-gen
    echo "LANG=$JODI_LOCALE" > /mnt/etc/default/locale
    [[ -f "/mnt/usr/share/zoneinfo/$JODI_TIMEZONE" ]] \
        || die "Timezone not found in target: $JODI_TIMEZONE"
    echo "$JODI_TIMEZONE" > /mnt/etc/timezone
    ln -snf "/usr/share/zoneinfo/$JODI_TIMEZONE" /mnt/etc/localtime
    DEBIAN_FRONTEND=noninteractive chroot /mnt dpkg-reconfigure -f noninteractive tzdata

    # Kernel + console-setup (noninteractive to suppress keyboard layout prompt)
    DEBIAN_FRONTEND=noninteractive chroot /mnt apt-get install -y \
        dpkg-dev linux-headers-amd64 linux-image-amd64 console-setup

    # ZFS
    chroot /mnt bash -c 'echo "zfs-dkms zfs-dkms/unknown-arch-32bit-confirm boolean false" | debconf-set-selections'
    DEBIAN_FRONTEND=noninteractive chroot /mnt apt-get install -y zfs-initramfs
    echo 'REMAKE_INITRD=yes' > /mnt/etc/dkms/zfs.conf

    # GRUB — package and ESP setup depend on firmware mode
    if [[ "$JODI_FIRMWARE" == uefi ]]; then
        chroot /mnt apt-get install -y grub-efi-amd64 dosfstools
        # Format partition 2 of the first target disk as the EFI System Partition.
        # Mirror-ESP replication across disks is deferred; first disk only for now.
        local esp_part
        esp_part="$(_esp_partition_path)"
        log_info "Formatting ESP at $esp_part"
        mkdosfs -F 32 -s 1 -n EFI "$esp_part"
        local esp_uuid
        esp_uuid="$(blkid -s UUID -o value "$esp_part")"
        mkdir -p /mnt/boot/efi
        echo "UUID=$esp_uuid /boot/efi vfat umask=0077,shortname=winnt 0 1" >> /mnt/etc/fstab
        mount "$esp_part" /mnt/boot/efi
    else
        chroot /mnt apt-get install -y grub-pc
    fi

    # Network + sudo + firmware. firmware-linux-nonfree pulls in firmware-misc-nonfree
    # and friends (WiFi, common Ethernet, GPU); without it many real-hardware NICs
    # that worked in the live env stop working after first boot.
    chroot /mnt apt-get install -y network-manager openssh-server sudo \
        systemd-timesyncd firmware-linux-nonfree firmware-linux-free
    chroot /mnt systemctl enable NetworkManager
    chroot /mnt systemctl enable systemd-timesyncd

    copy_network_profiles_to_target

    # bpool import service — needed so bpool is available at boot
    cat > /mnt/etc/systemd/system/zfs-import-bpool.service <<EOF
[Unit]
DefaultDependencies=no
Before=zfs-import-scan.service
Before=zfs-import-cache.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/zpool import -N -o cachefile=none $JODI_BPOOL_NAME
ExecStartPre=-/bin/mv /etc/zfs/zpool.cache /etc/zfs/preboot_zpool.cache
ExecStartPost=-/bin/mv /etc/zfs/preboot_zpool.cache /etc/zfs/zpool.cache

[Install]
WantedBy=zfs-import.target
EOF
    chroot /mnt systemctl enable zfs-import-bpool.service

    # User / login setup
    if [[ -n "$JODI_ROOT_PASSWORD" ]]; then
        log_info "Setting root password and enabling root SSH login"
        echo "root:$JODI_ROOT_PASSWORD" | chroot /mnt chpasswd
        sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/' /mnt/etc/ssh/sshd_config
    fi
    if [[ -n "$JODI_USER" ]]; then
        log_info "Creating user $JODI_USER with sudo"
        chroot /mnt useradd -m -s /bin/bash -G sudo "$JODI_USER"
        echo "$JODI_USER:$JODI_USER_PASSWORD" | chroot /mnt chpasswd
    fi

    # NOTE: policy-rc.d is *not* removed here — stage_tasksel will install
    # more packages whose postinsts must also be blocked from starting daemons
    # in the chroot. Removal happens at the start of stage_finalize, just
    # before the @install snapshot, so the snapshot is clean.
    log_info "Chroot config complete"
}

stage_grub() {
    log_stage "grub"

    # Cache priming runs inside the chroot (bind mounts already up from chroot-config)
    prime_zfs_list_cache

    # Verify ZFS is visible to GRUB
    chroot /mnt grub-probe /boot

    # Rebuild initramfs
    chroot /mnt update-initramfs -c -k all

    install_grub
}

stage_finalize() {
    log_stage "finalize"
    # All chroot apt activity is done — remove the daemon-blocker so the
    # installed system boots with normal service-start behavior. Removing
    # before the snapshot keeps the snapshot clean.
    rm -f /mnt/usr/sbin/policy-rc.d
    cleanup_target_local_package_pool
    persist_install_log
    snapshot_install
    export_pools
    log_info ""
    log_info "Installation complete. Reboot, then remove install media when the machine restarts."
}

# Collect anything not already supplied via env/recipe, then show a summary
# and require explicit confirmation before the destructive stages run.
stage_input() {
    log_stage "input"

    network_ensure_up
    network_sync_clock

    ui_input JODI_HOSTNAME "Hostname" "Hostname for the installed system:" "$JODI_HOSTNAME_DEFAULT"
    JODI_HOSTNAME="${JODI_HOSTNAME:-$JODI_HOSTNAME_DEFAULT}"
    input_or_default JODI_LOCALE "Locale" "Locale for the installed system:" "$JODI_LOCALE_DEFAULT"
    input_or_default JODI_TIMEZONE "Timezone" "Timezone for the installed system, e.g. America/New_York or UTC:" "$JODI_TIMEZONE_DEFAULT"
    input_or_default JODI_BOOT_OPTIONS "Boot options" "Extra Linux kernel boot options for installed GRUB. Examples: nomodeset pci=noaer. Leave blank for none:" ""

    local prompted_disks=false
    if [[ -z "$JODI_TARGET_DISKS" ]]; then
        prompted_disks=true
    fi
    disk_picker_tui
    $prompted_disks && topology_picker_tui
    storage_options_tui
    validate_install_settings

    if [[ -z "$JODI_ROOT_PASSWORD" && -z "$JODI_USER" ]]; then
        if ui_yesno "Login setup" "Set a root password?"; then
            ui_password JODI_ROOT_PASSWORD "Root password" "Set the root password:"
        fi
        if ui_yesno "Login setup" "Create a non-root user with sudo?"; then
            ui_input JODI_USER "Username" "Username:" ""
            ui_password JODI_USER_PASSWORD "User password" "Password for $JODI_USER:"
        fi
    fi
    if [[ -z "$JODI_ROOT_PASSWORD" && -z "$JODI_USER" ]]; then
        die "Need at least one login: root password or non-root user"
    fi
    if [[ -n "$JODI_USER" && -z "$JODI_USER_PASSWORD" ]]; then
        die "JODI_USER is set but JODI_USER_PASSWORD is not"
    fi

    # Tasksel: ask in interactive runs when the env var was not passed.
    # Env-driven/non-TTY runs that did not set JODI_TASKS skip silently.
    if [[ -z "${JODI_TASKS+x}" ]]; then
        if [[ -t 0 && -t 1 ]] && command -v whiptail &>/dev/null \
           && whiptail --title "Tasksel" --yesno \
               "After the base install completes, run tasksel to pick additional software (desktop environments, web/print server, etc.)?" \
               10 70 3>&1 1>&2 2>&3; then
            JODI_TASKS=tui
        else
            JODI_TASKS=""
        fi
    fi

    local summary tasks_line topology_line
    if   [[ -z "$JODI_TASKS"     ]]; then tasks_line="(none)"
    elif [[ "$JODI_TASKS" == tui ]]; then tasks_line="interactive (tasksel)"
    else                                  tasks_line="$JODI_TASKS"
    fi
    topology_line=$(resolved_pool_topology)
    printf -v summary "Install plan:\n\n  hostname:     %s\n  locale:       %s\n  timezone:     %s\n  boot options: %s\n  firmware:     %s\n  disks:        %s\n  topology:     %s\n  encryption:   %s\n  root login:   %s\n  user:         %s\n  tasksel:      %s\n" \
        "$JODI_HOSTNAME" "$JODI_LOCALE" "$JODI_TIMEZONE" "${JODI_BOOT_OPTIONS:-(none)}" \
        "$JODI_FIRMWARE" "$JODI_TARGET_DISKS" "$topology_line" "$JODI_ENCRYPTION" \
        "$([[ -n "$JODI_ROOT_PASSWORD" ]] && echo yes || echo no)" \
        "${JODI_USER:-(none)}" \
        "$tasks_line"
    log_info "$summary"

    # Show the same summary in whiptail when interactive — env-driven runs
    # already get it in the log and don't need a modal.
    if [[ -t 0 && -t 1 ]] && [[ "$JODI_WIPE" != "yes" ]]; then
        ui_msgbox "Review install plan" "$summary"
    fi

    wipe_confirm_tui
}

# Run tasksel inside the chroot. Cheap dispatcher: empty=skip, "tui"=interactive,
# anything else is passed to `tasksel install`.
stage_tasksel() {
    log_stage "tasksel"

    if [[ -z "$JODI_TASKS" ]]; then
        log_info "JODI_TASKS empty — skipping tasksel"
        return 0
    fi

    chroot /mnt apt-get install -y tasksel whiptail
    if [[ "$JODI_TASKS" == tui ]]; then
        log_info "Launching tasksel inside chroot — pick tasks, then OK"
        chroot /mnt env DEBIAN_FRONTEND=dialog TERM="${TERM:-linux}" tasksel
    else
        log_info "tasksel install: $JODI_TASKS"
        # shellcheck disable=SC2086  # intentional word split
        chroot /mnt tasksel install $JODI_TASKS
    fi
}

main() {
    log_info "JODI — jro's Own Debian Installer"
    log_info "Install log: $JODI_LOG_FILE"

    stage_bootstrap     # minimal: whiptail + curl so the TUI can appear fast
    stage_input         # network + prompts + confirmation
    stage_install_deps  # heavy: ZFS DKMS, debootstrap, partitioning tools
    stage_disks
    stage_debootstrap
    stage_chroot_config
    stage_tasksel       # optional — installs additional task groups via tasksel
    stage_grub
    stage_finalize
}

main "$@"
