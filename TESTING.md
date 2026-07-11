# JODI Test Harness

JODI's test harness is a QEMU/KVM wrapper that manages VM disk images, snapshots, and a 9p virtfs share so you can edit source on the host and test it inside the VM immediately.

---

## Prerequisites

```bash
make deps
```

Installs QEMU/KVM, OVMF, expect, sshpass, netcat-openbsd, genisoimage, shellcheck, and live-build.

KVM acceleration is required (`/dev/kvm` must exist and be accessible).

---

## One-time setup

```bash
tests/vm.sh fetch-iso
```

Downloads `debian-live-13.6.0-amd64-xfce.iso` to `tests/fixtures/debian-live.iso`. VM disk images and blank snapshots are created automatically on first run per case.

---

## Test cases

```bash
tests/run-cases.sh                       # run all cases
tests/run-cases.sh bios-mirror           # run one case
tests/run-cases.sh bios-mirror uefi-mirror  # run several
```

Each case reverts to blank disks, boots the live ISO, runs `jodi.sh` unattended via serial console, reboots into the installed system, and runs SSH assertions. VM disks and a blank snapshot are created automatically if they don't exist.

| Case | What it covers |
|---|---|
| `bios-mirror` | Two-disk virtio mirror, BIOS/SeaBIOS. Baseline. |
| `uefi-single` | One-disk UEFI/OVMF. Common single-drive hardware path. |
| `uefi-mirror` | Two-disk mirror, UEFI/OVMF. |
| `uefi-single-zfs-native-encryption` | One-disk UEFI with ZFS native encryption and local-console unlock. |
| `_live-tui` | Boots a live VM with no env vars set; drops you into a serial console for manual TUI walkthrough. Excluded from the default run — invoke explicitly with `tests/run-cases.sh _live-tui`. |

Static checks (no VM needed):

```bash
make check        # bash -n syntax + shellcheck errors
make shellcheck   # full shellcheck report including warnings
```

---

## ISO Smoke test

After building `dist/jodi-live.iso`, verify the embedded JODI checkout, launcher, MOTD, package pool, and ZFS cache policy without running a destructive install:

```bash
make smoke-live-iso
```

---

## Manual VM operation

For interactive debugging or one-off installs outside the case runner.

### Create and snapshot

```bash
tests/vm.sh create              # create initial VM
tests/vm.sh snapshot blank      # save empty-disk state for revert
```

### Start / stop

```bash
tests/vm.sh start               # headless
tests/vm.sh start --foreground  # GTK window
tests/vm.sh stop                # graceful quit; force-kills after 10s
```

### Serial console and SSH

```bash
tests/vm.sh serial              # tail tests/fixtures/vm/serial.log
tests/vm.sh wait-ssh            # wait for SSH on VM_SSH_PORT
ssh -p 2222 -o StrictHostKeyChecking=no root@localhost
```

### Snapshots

```bash
tests/vm.sh snapshot <name>     # save current disk state (VM must be stopped)
tests/vm.sh snapshots           # list snapshots
tests/vm.sh revert <name>       # restore disk state
```

---

## Running an install manually

Inside the VM (via SSH or GTK console):

```bash
mkdir -p /opt/jodi-src
mount -t 9p -o trans=virtio,version=9p2000.L jodi_src /opt/jodi-src

JODI_TARGET_DISKS="vda vdb" \
JODI_WIPE=yes \
JODI_HOSTNAME=jodi-test \
JODI_ROOT_PASSWORD=changeme \
bash /opt/jodi-src/jodi.sh 2>&1 | tee /tmp/jodi.log
```

The 9p share (`jodi_src`) is read-only. Edits on the host are visible inside the VM immediately. The virtio disks appear as `/dev/vda`, `/dev/vdb`; their `by-id` entries are `virtio-jodi-disk0` / `virtio-jodi-disk1`.

---

## vm.sh reference

```
fetch-iso            Download Debian live ISO to tests/fixtures/
create               Create VM disk images
start [--no-iso]     Start VM (with or without live ISO attached)
start --foreground   Run VM with GTK display
stop                 Gracefully stop running VM
snapshot <name>      Save current disk state as a named snapshot
snapshots            List existing snapshots
revert <name>        Revert disks to a named snapshot
destroy              Delete VM disk images
serial               Tail the VM's serial console output
wait-ssh [secs]      Wait until SSH is available on VM_SSH_PORT (default 180s)
mount-src            Mount 9p source share at /opt/jodi-src (run inside the VM)
```

### Environment variables

| Variable | Default | Description |
|---|---|---|
| `VM_DISKS` | `2` | Number of qcow2 disk images to create |
| `VM_DISK_SIZE` | `20G` | Size of each disk image |
| `VM_RAM` | `4096` | RAM in MB |
| `VM_CPUS` | `2` | vCPU count |
| `VM_SSH_PORT` | `2222` | Host port forwarded to guest port 22 |

---

## Debugging tips

**ZFS module not building:** `bootstrap.sh` handles this automatically — it runs `modprobe zfs`, and if that fails it installs `linux-headers-$(uname -r)` + `zfs-dkms` and rebuilds. Watch for the "ZFS module not found — building via DKMS" log line. The build takes 3–5 minutes.

**Disk by-id not found:** Check with `ls -la /dev/disk/by-id/virtio-*` inside the VM. If the entries aren't there, udev may need a nudge: `udevadm trigger && udevadm settle`.

**Pool busy on export:** `export_pools` tears down `/mnt` mounts before export and retries up to 5 times. If it fails, check for live services holding mounts (`findmnt -R /mnt`). If `systemd-udevd` or `systemd-logind` have propagated into the target mount namespace, reboot the live environment and rerun from the top so `prepare_target_mount_root` runs before `zpool create -R /mnt`.

**Re-running after a partial install:** `JODI_WIPE=yes` destroys existing pools, clears labels, and re-partitions. Safe to re-run from the top after any failure.
