# JODI Live-Build

This tree builds a JODI-focused Debian Live ISO using `live-build` and official
Debian packages.

Goals for this path:

- Keep using official Debian packages.
- Include predictable text-mode live-environment tools instead of relying on a live flavor.
- Put JODI on `PATH` as `jodi`.
- Show login/terminal hints for how to start the installer.
- Cache a curated target-install package pool on the ISO for faster installs.
- Keep ZFS as DKMS-built packages; do not ship custom prebuilt modules.

Build from the repository root:

```bash
sudo apt-get install -y live-build dpkg-dev
scripts/build-live-iso.sh
```

Output defaults to:

```text
dist/jodi-live.iso
```

The wrapper treats `live/` as source input only. It copies the live-build source
config into `dist/live-build-work`, stages the current checkout into that work
tree at `config/includes.chroot/opt/jodi`, and invokes `lb build` there. This
keeps root-owned live-build artifacts and generated manifest files out of the
source tree.

## Package Pool

`live/package-pool.list` controls packages that are downloaded into an ISO-local
apt repository at `/jodi-pool`. These packages are not necessarily installed into
the live root.

JODI detects that pool at install time, bind-mounts it into the target chroot as
`/media/jodi-pool`, and adds a temporary apt source before target package
installs. The source is removed before the `@install` snapshot so the installed
system does not keep a dead removable-media apt source.

The default target install remains server/minimal, and the live environment is
text-first. The pool is there so optional paths, especially
`JODI_TASKS=xfce-desktop` or interactive tasksel Xfce selection, can install
from local media instead of downloading the full desktop payload.

To skip building the package pool while iterating on the live image:

```bash
JODI_LIVE_BUILD_PACKAGE_POOL=no scripts/build-live-iso.sh
```
