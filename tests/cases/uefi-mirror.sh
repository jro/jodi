#!/usr/bin/env bash
# Two-disk virtio mirror, UEFI/OVMF boot. Requires the `ovmf` package on the host.
set -euo pipefail

export VM_NAME="uefi-mirror"
export VM_FIRMWARE="uefi"
# Use a different host port so this can run alongside bios-mirror without colliding.
export VM_SSH_PORT="${VM_SSH_PORT:-2223}"

export JODI_FIRMWARE="uefi"
export JODI_TARGET_DISKS="vda vdb"
export JODI_WIPE="yes"
export JODI_HOSTNAME="${JODI_HOSTNAME:-jodi-uefi}"
export JODI_ROOT_PASSWORD="${JODI_ROOT_PASSWORD:-changeme}"

. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
case_run
