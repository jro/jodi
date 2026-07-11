#!/usr/bin/env bash
# JODI post-install assertions — run inside the installed system (via SSH or console).
# Exits 0 if all checks pass, 1 on any failure.
set -euo pipefail

JODI_FIRMWARE="${JODI_FIRMWARE:-unknown}"
JODI_HOSTNAME="${JODI_HOSTNAME:-}"
JODI_ENCRYPTION="${JODI_ENCRYPTION:-none}"

PASS=0
FAIL=0

_pass() { echo "  PASS: $*";      PASS=$((PASS + 1)); }
_fail() { echo "  FAIL: $*" >&2;  FAIL=$((FAIL + 1)); }

_check() {
    local desc="$1"; shift
    if "$@" &>/dev/null 2>&1; then _pass "$desc"
    else                            _fail "$desc"; fi
}

echo "=== JODI post-install assertions ==="

echo ""
echo "-- Hostname --"
if [[ -n "$JODI_HOSTNAME" ]]; then
    _check "/etc/hostname is $JODI_HOSTNAME" bash -c '[[ "$(< /etc/hostname)" == "$JODI_HOSTNAME" ]]'
    _check "static hostname is $JODI_HOSTNAME" bash -c '[[ "$(hostnamectl --static)" == "$JODI_HOSTNAME" ]]'
else
    _pass "hostname check skipped (JODI_HOSTNAME not provided)"
fi

echo ""
echo "-- ZFS pools --"
_check "bpool present"          zpool list bpool
_check "rpool present"          zpool list rpool
_check "bpool health ONLINE"    bash -c 'zpool list -H -o health bpool | grep -qx ONLINE'
_check "rpool health ONLINE"    bash -c 'zpool list -H -o health rpool | grep -qx ONLINE'

echo ""
echo "-- Encryption --"
case "$JODI_ENCRYPTION" in
    none)
        _check "rpool encryption off" bash -c '[[ "$(zfs get -H -o value encryption rpool)" == off ]]'
        ;;
    native)
        _check "rpool encryption enabled" bash -c '[[ "$(zfs get -H -o value encryption rpool)" != off ]]'
        _check "rpool keyformat passphrase" bash -c '[[ "$(zfs get -H -o value keyformat rpool)" == passphrase ]]'
        _check "rpool keylocation prompt" bash -c '[[ "$(zfs get -H -o value keylocation rpool)" == prompt ]]'
        _check "rpool key available" bash -c '[[ "$(zfs get -H -o value keystatus rpool)" == available ]]'
        ;;
    *)
        _fail "encryption mode unknown: $JODI_ENCRYPTION"
        ;;
esac

echo ""
echo "-- Datasets --"
for ds in rpool/ROOT/debian rpool/home rpool/var/log rpool/var/spool bpool/BOOT/debian; do
    _check "dataset $ds exists"   zfs list "$ds"
done

echo ""
echo "-- Snapshots --"
for snap in \
    bpool@install \
    bpool/BOOT/debian@install \
    rpool@install \
    rpool/ROOT/debian@install \
    rpool/home@install \
    rpool/home/root@install \
    rpool/srv@install \
    rpool/tmp@install \
    rpool/usr/local@install \
    rpool/var/cache@install \
    rpool/var/lib@install \
    rpool/var/log@install \
    rpool/var/spool@install \
    rpool/var/www@install
do
    _check "$snap" zfs list -t snapshot "$snap"
done

echo ""
echo "-- zfs-list.cache --"
_check "rpool cache non-empty"  bash -c '[[ -s /etc/zfs/zfs-list.cache/rpool ]]'
_check "bpool cache non-empty"  bash -c '[[ -s /etc/zfs/zfs-list.cache/bpool ]]'
_check "cache mountpoints do not reference /mnt" \
    bash -c 'awk -F "\t" '\''$2 == "/mnt" || $2 ~ "^/mnt/" { bad=1 } END { exit bad ? 1 : 0 }'\'' /etc/zfs/zfs-list.cache/rpool /etc/zfs/zfs-list.cache/bpool'

echo ""
echo "-- Mounts --"
_check "/boot mounted"  mountpoint /boot
_check "/ on ZFS"       bash -c 'findmnt -n -o FSTYPE / | grep -q zfs'
_check "/home on ZFS"   bash -c 'findmnt -n -o FSTYPE /home | grep -q zfs'

echo ""
echo "-- Firmware --"
case "$JODI_FIRMWARE" in
    uefi)
        _check "/boot/efi mounted" mountpoint /boot/efi
        _check "/boot/efi is vfat" bash -c 'findmnt -n -o FSTYPE /boot/efi | grep -qx vfat'
        _check "UEFI fallback loader exists" test -s /boot/efi/EFI/BOOT/BOOTX64.EFI
        _check "booted via UEFI firmware" test -d /sys/firmware/efi
        ;;
    bios)
        _check "/boot/efi not mounted for BIOS" bash -c '! mountpoint -q /boot/efi'
        _check "booted via BIOS firmware"   bash -c '[[ ! -d /sys/firmware/efi ]]'
        ;;
    *)
        _fail "firmware mode unknown: $JODI_FIRMWARE"
        ;;
esac

echo ""
echo "-- Systemd --"
state=$(systemctl is-system-running 2>/dev/null || true)
if [[ "$state" == running || "$state" == degraded ]]; then
    _pass "systemd state: $state"
else
    _fail "systemd state: $state (expected running or degraded)"
fi

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[[ $FAIL -eq 0 ]]
