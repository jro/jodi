#!/usr/bin/env bash
# Send a ZFS native-encryption passphrase to the installed system over serial.
set -euo pipefail

SOCKET="${1:?Usage: serial-zfs-unlock.sh <socket> <passphrase> [timeout]}"
PASSPHRASE="${2:?}"
TIMEOUT="${3:-180}"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "[serial-unlock] $*"; }

command -v expect &>/dev/null || die "expect not installed - apt-get install -y expect"
command -v nc     &>/dev/null || die "nc not installed - apt-get install -y netcat-openbsd"

elapsed=0
while [[ ! -S "$SOCKET" ]]; do
    sleep 1
    elapsed=$((elapsed + 1))
    [[ $elapsed -ge 15 ]] && die "Serial socket not created after 15s"
done

log "Waiting for ZFS passphrase prompt on $SOCKET..."

expect - "$SOCKET" "$PASSPHRASE" "$TIMEOUT" <<'EXPECT'
set socket     [lindex $argv 0]
set passphrase [lindex $argv 1]
set timeout    [lindex $argv 2]

log_user 1

spawn nc -U $socket

expect {
    -nocase -re {enter passphrase[^\r\n]*:\s*$|passphrase for[^\r\n]*:\s*$|zfs[^\r\n]*passphrase[^\r\n]*:\s*$} {
        send -- "$passphrase\r"
    }
    -re {login:\s*$} {
        puts "\nSystem reached login before an unlock prompt appeared"
        exit 0
    }
    timeout {
        puts stderr "\nTimed out waiting for ZFS passphrase prompt"
        exit 1
    }
    eof {
        puts stderr "\nSerial connection closed before unlock"
        exit 1
    }
}

set timeout 240
expect {
    -re {login:\s*$} {
        exit 0
    }
    -nocase -re {enter passphrase[^\r\n]*:\s*$|passphrase for[^\r\n]*:\s*$|zfs[^\r\n]*passphrase[^\r\n]*:\s*$} {
        puts stderr "\nPassphrase prompt repeated after unlock attempt"
        exit 1
    }
    timeout {
        puts stderr "\nTimed out waiting for login after unlock"
        exit 1
    }
    eof {
        puts stderr "\nSerial connection closed after unlock"
        exit 1
    }
}
EXPECT
