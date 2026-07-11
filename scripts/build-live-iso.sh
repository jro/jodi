#!/usr/bin/env bash
# Build the JODI Debian Live ISO with live-build.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
LIVE_SOURCE_DIR="$REPO_ROOT/live"
WORK_DIR="${JODI_LIVE_WORK_DIR:-$REPO_ROOT/dist/live-build-work}"
OUTPUT_ISO="${JODI_LIVE_OUTPUT_ISO:-$REPO_ROOT/dist/jodi-live.iso}"
IMAGE_NAME="jodi-live"
LIVE_DISTRIBUTION="${JODI_LIVE_DISTRIBUTION:-trixie}"
LIVE_ARCHIVE_AREAS="${JODI_LIVE_ARCHIVE_AREAS:-main contrib non-free non-free-firmware}"
LIVE_MIRROR="${JODI_LIVE_MIRROR:-http://deb.debian.org/debian/}"
LIVE_SECURITY_MIRROR="${JODI_LIVE_SECURITY_MIRROR:-http://security.debian.org/}"
PACKAGE_POOL_LIST="${JODI_LIVE_PACKAGE_POOL_LIST:-$LIVE_SOURCE_DIR/package-pool.list}"
PACKAGE_POOL_DIR="$WORK_DIR/config/includes.binary/jodi-pool"
BUILD_PACKAGE_POOL="${JODI_LIVE_BUILD_PACKAGE_POOL:-yes}"
APT_TMP_DIR=""

log() { echo "[build-live] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
require() { command -v "$1" >/dev/null 2>&1 || die "Required tool not found: $1"; }
cleanup() {
    if [[ -n "$APT_TMP_DIR" ]]; then
        rm -rf "$APT_TMP_DIR"
    fi
}
trap cleanup EXIT

usage() {
    cat <<USAGE
Usage: $0

Environment:
  JODI_LIVE_OUTPUT_ISO          Output ISO path.
                                Default: $OUTPUT_ISO
  JODI_LIVE_WORK_DIR            live-build working directory.
                                Default: $WORK_DIR
  JODI_LIVE_BUILD_PACKAGE_POOL  Build ISO-local package pool: yes|no.
                                Default: $BUILD_PACKAGE_POOL
  JODI_LIVE_PACKAGE_POOL_LIST   Package manifest for the ISO-local pool.
                                Default: $PACKAGE_POOL_LIST

Requires live-build, dpkg-dev, rsync, and a git checkout (staging uses git ls-files).
This script uses sudo for lb clean/config/build because live-build creates root-owned
chroot artifacts.
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

require rsync
require sudo
require apt-get
require dpkg-scanpackages
require gzip
require git
command -v lb >/dev/null 2>&1 || die "live-build not found; install with: sudo apt-get install -y live-build"

case "$WORK_DIR" in
    "$REPO_ROOT"/dist/*) ;;
    *) die "JODI_LIVE_WORK_DIR must be under $REPO_ROOT/dist (got: $WORK_DIR)" ;;
esac

prepare_work_dir() {
    mkdir -p "$(dirname "$WORK_DIR")"
    if [[ -d "$WORK_DIR" ]]; then
        pushd "$WORK_DIR" >/dev/null
        log "Cleaning previous live-build artifacts"
        sudo lb clean --purge || true
        popd >/dev/null
        sudo rm -rf "$WORK_DIR"
    fi
    mkdir -p "$WORK_DIR/config"
}

copy_live_source_config() {
    log "Copying live-build source config into work directory"
    if [[ -d "$LIVE_SOURCE_DIR/config/package-lists" ]]; then
        mkdir -p "$WORK_DIR/config/package-lists"
        rsync -a --delete \
            "$LIVE_SOURCE_DIR/config/package-lists/" \
            "$WORK_DIR/config/package-lists/"
    fi
    if [[ -d "$LIVE_SOURCE_DIR/config/includes.chroot" ]]; then
        mkdir -p "$WORK_DIR/config/includes.chroot"
        rsync -a --delete \
            --exclude '/opt/jodi/' \
            "$LIVE_SOURCE_DIR/config/includes.chroot/" \
            "$WORK_DIR/config/includes.chroot/"
    fi
}

build_package_pool() {
    case "$BUILD_PACKAGE_POOL" in
        yes) ;;
        no)
            log "Skipping ISO-local package pool (JODI_LIVE_BUILD_PACKAGE_POOL=no)"
            return 0
            ;;
        *) die "JODI_LIVE_BUILD_PACKAGE_POOL must be yes|no (got '$BUILD_PACKAGE_POOL')" ;;
    esac

    [[ -f "$PACKAGE_POOL_LIST" ]] || die "Package pool list not found: $PACKAGE_POOL_LIST"

    local -a packages=()
    mapfile -t packages < <(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$PACKAGE_POOL_LIST")
    ((${#packages[@]} > 0)) || die "Package pool list is empty: $PACKAGE_POOL_LIST"

    log "Building ISO-local package pool from $PACKAGE_POOL_LIST"
    rm -rf "$PACKAGE_POOL_DIR"
    mkdir -p "$PACKAGE_POOL_DIR/pool/partial"

    APT_TMP_DIR="$(mktemp -d "$WORK_DIR/.pkg-pool.XXXXXX")"
    mkdir -p \
        "$APT_TMP_DIR/etc/apt/sources.list.d" \
        "$APT_TMP_DIR/state/lists/partial" \
        "$APT_TMP_DIR/dpkg"
    : > "$APT_TMP_DIR/dpkg/status"
    cat > "$APT_TMP_DIR/sources.list" <<EOF
deb $LIVE_MIRROR $LIVE_DISTRIBUTION $LIVE_ARCHIVE_AREAS
deb $LIVE_MIRROR ${LIVE_DISTRIBUTION}-updates $LIVE_ARCHIVE_AREAS
deb $LIVE_SECURITY_MIRROR ${LIVE_DISTRIBUTION}-security $LIVE_ARCHIVE_AREAS
EOF

    local -a apt_opts=(
        -o "APT::Architecture=amd64"
        -o "APT::Install-Recommends=true"
        -o "Acquire::Retries=5"
        -o "Dir::State::status=$APT_TMP_DIR/dpkg/status"
        -o "Dir::State::lists=$APT_TMP_DIR/state/lists"
        -o "Dir::Cache::archives=$PACKAGE_POOL_DIR/pool"
        -o "Dir::Etc::sourcelist=$APT_TMP_DIR/sources.list"
        -o "Dir::Etc::sourceparts=$APT_TMP_DIR/etc/apt/sources.list.d"
    )

    apt-get "${apt_opts[@]}" update

    local package
    for package in "${packages[@]}"; do
        log "Caching package closure: $package"
        apt-get "${apt_opts[@]}" --download-only --yes install "$package"
    done

    rm -rf "$PACKAGE_POOL_DIR/pool/partial"
    (
        cd "$PACKAGE_POOL_DIR"
        dpkg-scanpackages --multiversion pool /dev/null > Packages
        gzip -kf Packages
    )

    local deb_count
    deb_count=$(find "$PACKAGE_POOL_DIR/pool" -type f -name '*.deb' | wc -l)
    log "Package pool ready: $deb_count packages in $PACKAGE_POOL_DIR"
}

mkdir -p "$REPO_ROOT/dist"
prepare_work_dir
copy_live_source_config

log "Staging tracked repository files into live image payload"
mkdir -p "$WORK_DIR/config/includes.chroot/opt/jodi"
git -C "$REPO_ROOT" ls-files -z \
    | rsync -a --from0 --files-from=- \
        "$REPO_ROOT/" "$WORK_DIR/config/includes.chroot/opt/jodi/"

build_package_pool

pushd "$WORK_DIR" >/dev/null

log "Configuring live-build"
sudo lb config \
    --distribution "$LIVE_DISTRIBUTION" \
    --archive-areas "$LIVE_ARCHIVE_AREAS" \
    --binary-images iso-hybrid \
    --debian-installer none \
    --bootappend-live "boot=live components username=user hostname=jodi-live" \
    --image-name "$IMAGE_NAME" \
    --iso-volume "JODI Live"

log "Building live ISO"
sudo lb build

popd >/dev/null

built_iso="$WORK_DIR/${IMAGE_NAME}-amd64.hybrid.iso"
[[ -f "$built_iso" ]] || built_iso="$WORK_DIR/live-image-amd64.hybrid.iso"
[[ -f "$built_iso" ]] || die "live-build completed but no ISO was found"

mkdir -p "$(dirname "$OUTPUT_ISO")"
cp "$built_iso" "$OUTPUT_ISO"
log "Wrote: $OUTPUT_ISO"
