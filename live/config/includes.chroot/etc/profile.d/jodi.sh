# Hint shown for interactive shells on JODI live media.
if [ -t 1 ]; then
    cat <<'JODI_HINT'

JODI installer media

  Guided install:        jodi
  Inspect target disks:  lsblk -o NAME,SIZE,MODEL,TRAN,TYPE,MOUNTPOINTS
  Firmware mode:         test -d /sys/firmware/efi && echo UEFI || echo BIOS

JODI_HINT
fi
