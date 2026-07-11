#!/usr/bin/env bash
# Live-environment network bring-up.
# Source from jodi.sh — do not execute directly.

# Skip if connectivity already exists (wired DHCP, recipe-configured, etc.).
# Otherwise hand off to nmtui, which handles WiFi/static/hidden/enterprise/
# bonds/bridges/everything NetworkManager supports.
network_ensure_up() {
    if ip route get 1.1.1.1 &>/dev/null; then
        log_info "Network: already up ($(_default_iface))"
        return 0
    fi

    [[ -t 0 ]] || die "No network connectivity and no TTY — bring it up manually then re-run"
    command -v nmtui &>/dev/null \
        || die "nmtui not installed (expected in JODI_TUI_PKGS) — bring network up manually then re-run"

    log_info "Launching nmtui — set up a connection, then quit nmtui to continue"
    nmtui

    ip route get 1.1.1.1 &>/dev/null \
        || die "Network configured but no route to internet — try again"
    log_info "Network up via $(_default_iface)"
}

network_sync_clock() {
    case "${JODI_SYNC_CLOCK:-yes}" in
        yes) ;;
        no)
            log_info "Clock sync disabled (JODI_SYNC_CLOCK=no)"
            return 0
            ;;
        *)
            log_warn "Unknown JODI_SYNC_CLOCK=${JODI_SYNC_CLOCK}; expected yes|no. Continuing with best-effort sync."
            ;;
    esac

    local timeout="${JODI_SYNC_CLOCK_TIMEOUT:-20}"
    [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=20

    log_info "Attempting network time sync (timeout: ${timeout}s; current time: $(date -Is))"

    if command -v systemctl >/dev/null 2>&1 \
       && systemctl list-unit-files systemd-timesyncd.service --no-legend 2>/dev/null \
           | grep -q '^systemd-timesyncd.service'; then
        systemctl enable --now systemd-timesyncd.service >/dev/null 2>&1 \
            || log_warn "Could not enable/start systemd-timesyncd; continuing"
    fi

    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-ntp true >/dev/null 2>&1 \
            || log_warn "timedatectl could not enable NTP; continuing"
    else
        log_warn "timedatectl not available; skipping clock sync"
        return 0
    fi

    local elapsed synced
    for ((elapsed = 0; elapsed < timeout; elapsed++)); do
        synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
        if [[ "$synced" == yes ]]; then
            log_info "Clock synchronized: $(date -Is)"
            return 0
        fi
        sleep 1
    done

    log_warn "Clock did not report synchronized after ${timeout}s; continuing with current time: $(date -Is)"
}

_default_iface() {
    ip route get 1.1.1.1 2>/dev/null \
        | awk '{ for (i=1; i<NF; i++) if ($i=="dev") { print $(i+1); exit } }'
}

# Copy NetworkManager connection profiles from the live env into the target
# chroot so the installed system boots with the same network already configured
# (WiFi password, static IP, etc. — whatever NM has saved). Files must be
# mode 600 or NM rejects them.
copy_network_profiles_to_target() {
    local src=/etc/NetworkManager/system-connections
    local dst=/mnt/etc/NetworkManager/system-connections

    if [[ ! -d "$src" ]]; then
        log_info "No NetworkManager profile dir in live env — skipping copy"
        return 0
    fi

    local -a profiles=()
    shopt -s nullglob
    profiles=("$src"/*.nmconnection)
    shopt -u nullglob

    if [[ ${#profiles[@]} -eq 0 ]]; then
        log_info "No NetworkManager profiles to copy"
        return 0
    fi

    mkdir -p "$dst"
    cp -- "${profiles[@]}" "$dst/"
    chmod 600 "$dst"/*.nmconnection

    local p
    for p in "${profiles[@]}"; do
        log_info "Copied NM profile: $(basename "$p")"
    done
}
