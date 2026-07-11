#!/usr/bin/env bash
# Two-disk virtio mirror, BIOS/SeaBIOS boot. The baseline case.
set -euo pipefail

export VM_NAME="bios-mirror"
export VM_FIRMWARE="bios"
export VM_SSH_PORT="${VM_SSH_PORT:-2222}"

export JODI_FIRMWARE="bios"
export JODI_TARGET_DISKS="vda vdb"
export JODI_WIPE="yes"
export JODI_HOSTNAME="${JODI_HOSTNAME:-jodi-bios}"
export JODI_ROOT_PASSWORD="${JODI_ROOT_PASSWORD:-changeme}"

. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
case_run
