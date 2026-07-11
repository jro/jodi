#!/usr/bin/env bash
# TUI helpers — whiptail wrappers.
#
# Three-tier input model (per design notes §4): each helper checks if the
# target env var is already set; if so, no prompt fires. This lets the same
# code path serve fully-automated (env-var-driven) and fully-guided runs.

# Bail with a clear message when we need a TTY but don't have one.
_ui_require_tty() {
    [[ -t 0 && -t 1 ]] || die "Non-interactive: set $1 env var (no TTY for whiptail)"
}

# ui_menu VARNAME "Title" "Prompt" item1 desc1 item2 desc2 ...
ui_menu() {
    local varname="$1" title="$2" prompt="$3"; shift 3
    [[ -n "${!varname:-}" ]] && { log_info "$title: $varname=${!varname}"; return 0; }
    _ui_require_tty "$varname"
    local choice
    choice=$(whiptail --title "$title" --menu "$prompt" 20 70 12 "$@" 3>&1 1>&2 2>&3) \
        || die "$title: cancelled"
    printf -v "$varname" '%s' "$choice"
}

# ui_input VARNAME "Title" "Prompt" "default"
ui_input() {
    local varname="$1" title="$2" prompt="$3" default="${4:-}"
    [[ -n "${!varname:-}" ]] && { log_info "$title: $varname=${!varname}"; return 0; }
    _ui_require_tty "$varname"
    local val
    val=$(whiptail --title "$title" --inputbox "$prompt" 10 70 "$default" 3>&1 1>&2 2>&3) \
        || die "$title: cancelled"
    printf -v "$varname" '%s' "$val"
}

# ui_password VARNAME "Title" "Prompt"
# Prompts twice; retries on mismatch.
ui_password() {
    local varname="$1" title="$2" prompt="$3"
    [[ -n "${!varname:-}" ]] && { log_info "$title: $varname=*** (set)"; return 0; }
    _ui_require_tty "$varname"
    local p1 p2
    while true; do
        p1=$(whiptail --title "$title" --passwordbox "$prompt" 10 70 3>&1 1>&2 2>&3) \
            || die "$title: cancelled"
        [[ -n "$p1" ]] || { whiptail --msgbox "Password cannot be empty." 8 40; continue; }
        p2=$(whiptail --title "$title" --passwordbox "Confirm:" 10 70 3>&1 1>&2 2>&3) \
            || die "$title: cancelled"
        [[ "$p1" == "$p2" ]] && break
        whiptail --msgbox "Passwords don't match. Try again." 8 40
    done
    printf -v "$varname" '%s' "$p1"
}

# ui_yesno "Title" "Question" — returns 0 for yes, 1 for no
ui_yesno() {
    local title="$1" question="$2"
    _ui_require_tty "$title"
    whiptail --title "$title" --yesno "$question" 10 70
}

# ui_msgbox "Title" "Message"
ui_msgbox() {
    local title="$1" msg="$2"
    _ui_require_tty "$title"
    whiptail --title "$title" --msgbox "$msg" 20 70
}

# input_or_default VARNAME "Title" "Prompt" "default"
# If VARNAME is already set, log and return. In interactive runs prompt via
# whiptail; otherwise apply the default silently.
input_or_default() {
    local varname="$1" title="$2" prompt="$3" default="${4:-}"
    if [[ -n "${!varname:-}" ]]; then
        log_info "$title: $varname=${!varname}"
        return 0
    fi
    if [[ "$JODI_ASSUME_DEFAULTS" == yes ]]; then
        printf -v "$varname" '%s' "$default"
        log_info "$title: $varname=${!varname} (default)"
    elif [[ -t 0 && -t 1 ]] && command -v whiptail >/dev/null 2>&1; then
        ui_input "$varname" "$title" "$prompt" "$default"
    else
        printf -v "$varname" '%s' "$default"
        log_info "$title: $varname=${!varname} (default)"
    fi
}
