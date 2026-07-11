#!/usr/bin/env bash
# One-disk UEFI install with ZFS native encryption and local-console unlock.
set -euo pipefail

export VM_NAME="uefi-single-zfs-native-encryption"
export VM_FIRMWARE="uefi"
export VM_SSH_PORT="${VM_SSH_PORT:-2227}"
export VM_DISKS="1"

export JODI_FIRMWARE="uefi"
export JODI_TARGET_DISKS="vda"
export JODI_WIPE="yes"
export JODI_HOSTNAME="${JODI_HOSTNAME:-jodi-zfs-native-encryption}"
export JODI_ROOT_PASSWORD="${JODI_ROOT_PASSWORD:-changeme}"
export JODI_ENCRYPTION="native"
export JODI_ZFS_PASSPHRASE="${JODI_ZFS_PASSPHRASE:-zfs-native-encryption-test-passphrase}"

. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
case_run
