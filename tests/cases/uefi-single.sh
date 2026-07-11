#!/usr/bin/env bash
# One-disk virtio install, UEFI/OVMF boot. Matches the common single-drive hardware path.
set -euo pipefail

export VM_NAME="uefi-single"
export VM_FIRMWARE="uefi"
# Use a distinct host port so this can run alongside other cases without colliding.
export VM_SSH_PORT="${VM_SSH_PORT:-2224}"
export VM_DISKS="1"

export JODI_FIRMWARE="uefi"
export JODI_TARGET_DISKS="vda"
export JODI_WIPE="yes"
export JODI_HOSTNAME="${JODI_HOSTNAME:-jodi-uefi-single}"
export JODI_ROOT_PASSWORD="${JODI_ROOT_PASSWORD:-changeme}"

. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
case_run
