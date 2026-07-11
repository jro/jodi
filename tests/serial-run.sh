#!/usr/bin/env bash
# Run a command on the VM's serial console and return its exit code.
#
# Connects to the QEMU serial socket (which also triggers the VM to boot when
# using 'start --live'), logs in as the live user, runs the command, and exits
# with the command's exit code. Output streams to stdout in real time.
#
# Usage: tests/serial-run.sh <socket> <command> [<password>]
#   socket    — path to the QEMU serial Unix socket ($VM_DIR/serial.sock)
#   command   — shell command to run (sudo NOPASSWD is available in the live env)
#   password  — live user password (default: live, as set by VM_LIVE_CMDLINE)
#
# Prerequisites: apt-get install -y expect netcat-openbsd
set -euo pipefail

SOCKET="${1:?Usage: serial-run.sh <socket> <command> [password]}"
COMMAND="${2:?}"
PASSWORD="${3:-live}"
TIMEOUT="${SERIAL_TIMEOUT:-600}"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "[serial] $*"; }

command -v expect &>/dev/null || die "expect not installed — apt-get install -y expect"
command -v nc     &>/dev/null || die "nc not installed — apt-get install -y netcat-openbsd"

# Poll for the socket — QEMU creates it shortly after daemonizing with nowait
elapsed=0
while [[ ! -S "$SOCKET" ]]; do
    sleep 1; elapsed=$((elapsed + 1))
    [[ $elapsed -ge 15 ]] && die "Serial socket not created after 15s — is the VM running with 'start --live'?"
done

log "Connecting to $SOCKET..."

# expect is called with argv so the heredoc can use single-quotes freely.
expect - "$SOCKET" "$COMMAND" "$PASSWORD" "$TIMEOUT" <<'EXPECT'
set socket   [lindex $argv 0]
set command  [lindex $argv 1]
set password [lindex $argv 2]
set timeout  [lindex $argv 3]

log_user 1

spawn nc -U $socket

# Boot takes 30-60s — wait for login prompt through kernel + systemd messages
expect {
    "login: "  { }
    timeout    { puts stderr "\nTimed out waiting for login prompt"; exit 1 }
}
send "user\r"

# Some live configs require a password; others drop straight to a shell prompt
expect {
    "Password: " {
        send "$password\r"
        exp_continue
    }
    -re {\$\s*$} { }
    timeout { puts stderr "\nTimed out after username"; exit 1 }
}

# Wrap the command so we can capture its exit code via a sentinel line
send "($command); echo __EXIT__:\$?\r"

set rc 1
expect {
    -re {__EXIT__:(\d+)} { set rc $expect_out(1,string) }
    timeout { puts stderr "\nCommand timed out after ${timeout}s"; exit 1 }
}

exit $rc
EXPECT
