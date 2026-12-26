#!/usr/bin/env bash
#
# ugreen-dh2300-zfs-bootstrap.sh
#
# One-time OpenZFS bootstrap for the UGREEN DH2300 running Debian 12 with the
# UGREEN vendor kernel (6.1.115+). Run it on the appliance as root:
#
#   sudo ./scripts/ugreen-dh2300-zfs-bootstrap.sh
#
# It is deliberately NOT an Ansible role: it builds against one specific
# vendor-kernel snapshot, uses the empty ext4 backup disk as scratch space, and
# the final pool creation is destructive. Ansible owns the pool/datasets/sync
# after this succeeds; this script is the reproducible bootstrap record.
#
# What it does:
#   1. loads and persists the UGREEN hardware modules (SATA power, fan, ...)
#   2. installs the kernel build dependencies
#   3. downloads the matching rk3576_kernel 6.1.115 source
#   4. prepares a build tree from the running kernel's /proc/config.gz
#   5. installs zfs-dkms/zfsutils-linux and loads the zfs module
#   6. tests ZFS with a file-backed pool on the ext4 scratch disk
#   7. optionally (--create-pool) reformats the disk as the real zpool,
#      preserving the prepared build tree on the pool for future DKMS rebuilds
#
# The scratch disk must be empty. The script refuses to touch it otherwise.
# It never reformats unless --create-pool is given (and confirmed).
#
# Exit codes: 0 success, 1 error, 2 usage, 3 unsafe scratch disk.
set -Eeuo pipefail

EXPECTED_KERNEL="${EXPECTED_KERNEL:-6.1.115+}"
SCRATCH_DEV="${SCRATCH_DEV:-/dev/sda}"
SCRATCH_MNT="${SCRATCH_MNT:-/mnt/zfs-bootstrap}"
POOL_NAME="${POOL_NAME:-backup}"
POOL_MNT="${POOL_MNT:-/mnt/backup}"
SRC_VERSION="${SRC_VERSION:-6.1.115}"
SRC_URL="${SRC_URL:-https://github.com/ugreen-opensource/rk3576_kernel/archive/refs/heads/main.tar.gz}"
BUILD_TAR="${BUILD_TAR:-/var/cache/dh2300-zfs-build-${SRC_VERSION}.tar.gz}"

CREATE_POOL=0
ASSUME_YES=0
KEEP_SCRATCH=0
SCRATCH_MOUNTED=0
TEST_POOL="zfstest"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --create-pool          After the test, reformat \$SCRATCH_DEV as a zpool.
                         Destructive; asks for confirmation unless --yes.
  --yes, -y              Do not prompt (for --create-pool).
  --keep-scratch         Leave \$SCRATCH_MNT mounted on exit.
  --scratch-dev DEV      Scratch disk (default: /dev/sda).
  --scratch-mnt DIR      Scratch mountpoint (default: /mnt/zfs-bootstrap).
  --pool-name NAME       Pool name (default: backup).
  --pool-mnt DIR         Pool mountpoint (default: /mnt/backup).
  --expected-kernel VER  Running kernel release (default: 6.1.115+).
  --help, -h             This help.

Environment overrides: EXPECTED_KERNEL, SCRATCH_DEV, SCRATCH_MNT, POOL_NAME,
POOL_MNT, SRC_VERSION, SRC_URL, BUILD_TAR.

The scratch disk must be an empty ext4 filesystem. The script refuses to
continue if it contains anything except lost+found.
EOF
}

log() {
    printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

unsafe() {
    log "REFUSING: $*" >&2
    exit 3
}

while (( $# > 0 )); do
    case "$1" in
        --create-pool) CREATE_POOL=1 ;;
        --yes | -y) ASSUME_YES=1 ;;
        --keep-scratch) KEEP_SCRATCH=1 ;;
        --scratch-dev)
            [[ $# -ge 2 ]] || die "--scratch-dev needs an argument"
            SCRATCH_DEV="$2"
            shift
            ;;
        --scratch-mnt)
            [[ $# -ge 2 ]] || die "--scratch-mnt needs an argument"
            SCRATCH_MNT="$2"
            shift
            ;;
        --pool-name)
            [[ $# -ge 2 ]] || die "--pool-name needs an argument"
            POOL_NAME="$2"
            shift
            ;;
        --pool-mnt)
            [[ $# -ge 2 ]] || die "--pool-mnt needs an argument"
            POOL_MNT="$2"
            shift
            ;;
        --expected-kernel)
            [[ $# -ge 2 ]] || die "--expected-kernel needs an argument"
            EXPECTED_KERNEL="$2"
            shift
            ;;
        --help | -h)
            usage
            exit 0
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
    shift
done

[[ "${EUID}" -eq 0 ]] || die "run as root: sudo $0 $*"
command -v apt-get >/dev/null || die "apt-get not found (expected Debian)"

check_host() {
    local release
    release="$(uname -r)"
    [[ "$release" == "$EXPECTED_KERNEL" ]] || \
        die "running kernel is '$release', expected '$EXPECTED_KERNEL'"
    [[ "$(dpkg --print-architecture)" == "arm64" ]] || \
        die "expected arm64, got $(dpkg --print-architecture)"
    [[ -r /proc/config.gz ]] || \
        die "/proc/config.gz is missing (CONFIG_IKCONFIG_PROC is required)"
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        log "host: ${PRETTY_NAME:-Debian} / kernel $release"
    fi
}

# The SATA bays are powered by ug_sataio. Without it the 8 TB disk never
# appears, and ug_fan keeps the fan/main power under control.
load_ugreen_modules() {
    local module
    for module in ug_sataio ug_fan; do
        if grep -q "^${module} " /proc/modules; then
            log "module $module already loaded"
        else
            log "loading $module"
            modprobe "$module" || die "modprobe $module failed"
        fi
    done

    # The disk on ata2 needs ~25 s to spin up and identify after ug_sataio
    # powers the second bay (16 s delayed work + spin-up).
    if [[ ! -b "$SCRATCH_DEV" ]]; then
        log "waiting for $SCRATCH_DEV (up to 180 s)"
        for _ in $(seq 1 36); do
            [[ -b "$SCRATCH_DEV" ]] && break
            sleep 5
        done
    fi
    [[ -b "$SCRATCH_DEV" ]] || die "$SCRATCH_DEV did not appear after 180 s"
}

persist_ugreen_modules() {
    local file=/etc/modules-load.d/ugreen.conf
    if [[ ! -f "$file" ]]; then
        log "persisting UGREEN modules in $file"
        cat > "$file" <<'EOF'
# UGREEN DH2300 hardware modules (vendor kernel).
# ug_sataio powers/detects the SATA bays; without it the backup disk is absent.
# ug_fan controls the fan and its main power regulator.
ug_sataio
ug_fan
ug_gpio_btn
ug-gpio-leds
ug_beep
EOF
        chmod 0644 "$file"
    else
        log "kept existing $file"
    fi
}

check_scratch() {
    local fstype
    fstype="$(lsblk -no FSTYPE "$SCRATCH_DEV" | head -n1)"

    if [[ "$fstype" == "zfs" ]]; then
        log "$SCRATCH_DEV is already ZFS; skipping the scratch build"
        if zpool list -H -o name "$POOL_NAME" >/dev/null 2>&1; then
            log "pool $POOL_NAME is already imported"
        else
            log "importing pool $POOL_NAME"
            zpool import "$POOL_NAME" || die "zpool import $POOL_NAME failed"
        fi
        zpool status -v "$POOL_NAME"
        exit 0
    fi

    [[ "$fstype" == "ext4" ]] || \
        die "$SCRATCH_DEV has fstype '$fstype', expected ext4"

    if findmnt -rn -S "$SCRATCH_DEV" >/dev/null 2>&1; then
        die "$SCRATCH_DEV is already mounted; unmount it first"
    fi

    mkdir -p "$SCRATCH_MNT"
    mount -o ro "$SCRATCH_DEV" "$SCRATCH_MNT"

    # The disk is allowed to contain only lost+found on a first run. On a
    # retry it may also contain an earlier source tree (the 275 MB download
    # must not be repeated), a partial tarball, the test image, or our marker.
    local entry name unsafe_entry=0
    while IFS= read -r entry; do
        name="$(basename "$entry")"
        case "$name" in
            lost+found | "linux-$SRC_VERSION" | kernel.tar.gz | \
                kernel-build.log | zfs-test.img | .ugreen-dh2300-zfs-bootstrap)
                ;;
            *)
                unsafe_entry=1
                log "unexpected entry on scratch disk: $name"
                ;;
        esac
    done < <(find "$SCRATCH_MNT" -mindepth 1 -maxdepth 1 -print)

    if (( unsafe_entry )); then
        umount "$SCRATCH_MNT"
        unsafe "$SCRATCH_DEV contains data this script did not create"
    fi
    umount "$SCRATCH_MNT"

    mount "$SCRATCH_DEV" "$SCRATCH_MNT"
    touch "$SCRATCH_MNT/.ugreen-dh2300-zfs-bootstrap"
    SCRATCH_MOUNTED=1
    log "scratch disk $SCRATCH_DEV mounted at $SCRATCH_MNT"
}

# A failed first attempt leaves zfs-dkms half-configured. Any later apt-get
# invocation (including the build-deps install) would try to configure it
# again, before Module.symvers exists, and fail before the script can build the
# kernel symbols. Remove the incomplete package; install_zfs reinstalls it
# after the symbol table is ready.
clean_broken_zfs_dkms() {
    local status
    status="$(dpkg-query -W -f='${Status}' zfs-dkms 2>/dev/null || true)"
    [[ -n "$status" ]] || return 0
    [[ "$status" == "install ok installed" ]] && return 0

    log "removing incomplete zfs-dkms ($status)"
    if ! dpkg --remove --force-remove-reinstreq zfs-dkms 2>/dev/null; then
        dpkg --purge --force-all zfs-dkms || \
            die "could not remove incomplete zfs-dkms"
    fi
    rm -rf /var/lib/dkms/zfs
}

install_build_deps() {
    local packages=(
        build-essential bc bison flex libssl-dev libelf-dev openssl dkms kmod
        curl ca-certificates xz-utils tar rsync cpio perl python3
    )
    local missing=() pkg

    for pkg in "${packages[@]}"; do
        dpkg -s "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
    done

    if (( ${#missing[@]} == 0 )); then
        log "kernel build dependencies already installed"
        return 0
    fi

    log "installing kernel build dependencies: ${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends "${missing[@]}"
}

prepare_source() {
    local src_dir="$SCRATCH_MNT/linux-$SRC_VERSION"
    local release

    if [[ -f "$src_dir/Makefile" ]]; then
        log "reusing source tree $src_dir"
    else
        log "downloading $SRC_URL"
        curl -fL --retry 3 --connect-timeout 15 \
            -o "$SCRATCH_MNT/kernel.tar.gz" "$SRC_URL"
        log "extracting source"
        tar -xzf "$SCRATCH_MNT/kernel.tar.gz" -C "$SCRATCH_MNT"
        [[ -d "$SCRATCH_MNT/rk3576_kernel-main" ]] || \
            die "unexpected tarball layout (rk3576_kernel-main missing)"
        rm -rf "$src_dir"
        mv "$SCRATCH_MNT/rk3576_kernel-main" "$src_dir"
        rm -f "$SCRATCH_MNT/kernel.tar.gz"
    fi

    grep -q '^VERSION = 6' "$src_dir/Makefile" || \
        die "$src_dir/Makefile does not look like a 6.x kernel"
    grep -q '^SUBLEVEL = 115' "$src_dir/Makefile" || \
        log "WARNING: source is not exactly 6.1.115; check the Makefile"

    log "seeding .config from /proc/config.gz"
    zcat /proc/config.gz > "$src_dir/.config"

    # The running kernel is 6.1.115+ while CONFIG_LOCALVERSION is empty:
    # scripts/setlocalversion appends LOCALVERSION from the environment.
    # Exporting it reproduces the exact release without touching the config
    # (and avoids a double '+' from the SCM path).
    export LOCALVERSION="+"

    # The vendor built with GCC 10.3.1; Debian has GCC 12. New warnings must
    # not turn into build failures. Neither switch affects the module ABI.
    "$src_dir/scripts/config" --file "$src_dir/.config" --disable WERROR

    # The one-time Module.symvers build runs on an HDD; kernel debug info
    # roughly doubles its time and size without changing exported symbols.
    local opt
    for opt in DEBUG_INFO DEBUG_INFO_DWARF5 \
        DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT DEBUG_INFO_DWARF4; do
        "$src_dir/scripts/config" --file "$src_dir/.config" --disable "$opt"
    done
    "$src_dir/scripts/config" --file "$src_dir/.config" --enable DEBUG_INFO_NONE

    make -C "$src_dir" ARCH=arm64 olddefconfig >/dev/null
    release="$(make -s -C "$src_dir" ARCH=arm64 kernelrelease)"
    [[ "$release" == "$EXPECTED_KERNEL" ]] || \
        die "could not produce kernelrelease $EXPECTED_KERNEL (got '$release')"

    log "preparing kernel headers/modules (this takes a few minutes)"
    make -C "$src_dir" ARCH=arm64 modules_prepare -j"$(nproc)"

    # ZFS's configure requires the kernel's exported-symbol table
    # (Module.symvers), which modules_prepare does not create. A plain
    # `make modules` without vmlinux.o writes modules-only.symvers, which
    # lacks the kernel exports. Build vmlinux.o first, then modules: modpost
    # then writes a complete Module.symvers. This is the long step.
    if [[ ! -f "$src_dir/Module.symvers" ]]; then
        local build_log="$SCRATCH_MNT/kernel-build.log"
        log "Module.symvers missing; building vmlinux + modules (one-time, long)"
        log "log: $build_log"

        if ! make -C "$src_dir" ARCH=arm64 vmlinux -j"$(nproc)" \
            2>&1 | tee "$build_log"; then
            cp "$build_log" /var/log/dh2300-zfs-kernel-build.log 2>/dev/null || true
            die "vmlinux build failed; log: /var/log/dh2300-zfs-kernel-build.log"
        fi
        if ! make -C "$src_dir" ARCH=arm64 modules -j"$(nproc)" \
            2>&1 | tee -a "$build_log"; then
            cp "$build_log" /var/log/dh2300-zfs-kernel-build.log 2>/dev/null || true
            die "kernel modules build failed; log: /var/log/dh2300-zfs-kernel-build.log"
        fi

        [[ -f "$src_dir/Module.symvers" ]] || \
            die "modpost finished without Module.symvers (got modules-only.symvers?)"
    else
        log "reusing existing $src_dir/Module.symvers"
    fi

    # modules_prepare regenerates include/config/kernel.release; verify the
    # vermagic-relevant release again after it ran.
    release="$(make -s -C "$src_dir" ARCH=arm64 kernelrelease)"
    [[ "$release" == "$EXPECTED_KERNEL" ]] || \
        die "prepared tree reports kernelrelease '$release', expected '$EXPECTED_KERNEL'"
    log "kernel build tree ready: $src_dir ($release)"
}

install_zfs() {
    local src_dir="$SCRATCH_MNT/linux-$SRC_VERSION"
    local moddir="/lib/modules/$EXPECTED_KERNEL"

    if [[ -d "$moddir" ]]; then
        ln -sfn "$src_dir" "$moddir/build"
        ln -sfn "$src_dir" "$moddir/source"
    else
        die "$moddir does not exist"
    fi

    log "installing zfs-dkms and zfsutils-linux (Debian contrib)"
    export DEBIAN_FRONTEND=noninteractive
    if ! apt-get install -y --no-install-recommends zfs-dkms zfsutils-linux; then
        log "zfs package installation failed; DKMS log follows"
        tail -n 100 /var/lib/dkms/zfs/*/build/make.log 2>/dev/null || true
        die "apt-get install zfs-dkms zfsutils-linux failed"
    fi

    if ! dkms status 2>/dev/null \
        | grep -F "zfs" \
        | grep -F "$EXPECTED_KERNEL" \
        | grep -Fq "installed"; then
        log "DKMS did not report an installed zfs module; log follows"
        tail -n 100 /var/lib/dkms/zfs/*/build/make.log 2>/dev/null || true
        die "zfs DKMS build did not complete"
    fi

    log "loading zfs module"
    modprobe zfs || die "modprobe zfs failed"
    modinfo zfs | grep -E '^(version|vermagic):' || true
    zpool version
}

test_file_pool() {
    local img="$SCRATCH_MNT/zfs-test.img"

    if command -v zpool >/dev/null 2>&1 && \
        zpool list -H -o name "$TEST_POOL" >/dev/null 2>&1; then
        log "destroying leftover test pool $TEST_POOL"
        zpool destroy -f "$TEST_POOL"
    fi
    rm -f "$img"

    log "creating a 2 GiB file-backed test pool on the scratch disk"
    fallocate -l 2G "$img" 2>/dev/null || truncate -s 2G "$img"
    zpool create -f "$TEST_POOL" "$img"
    zfs create "$TEST_POOL/data"

    dd if=/dev/urandom of="/$TEST_POOL/data/blob" bs=1M count=16 status=none
    zfs snapshot "$TEST_POOL/data@test"
    zfs send "$TEST_POOL/data@test" | zfs receive "$TEST_POOL/recv"
    cmp "/$TEST_POOL/data/blob" "/$TEST_POOL/recv/blob"
    zfs list -r -o name,used,refer,compressratio "$TEST_POOL"

    log "destroying the test pool"
    zpool destroy -f "$TEST_POOL"
    rm -f "$img"
}

backup_build_tree() {
    local src_dir="$SCRATCH_MNT/linux-$SRC_VERSION"

    log "archiving the prepared build tree to $BUILD_TAR"
    # Keep the source, generated headers, scripts, .config, Module.symvers and
    # vmlinux.symvers. Drop object files and the final vmlinux: DKMS only needs
    # the prepared tree, and the full build tree is several GB.
    tar -C "$src_dir" -czf "$BUILD_TAR"         --exclude='*.o'         --exclude='*.a'         --exclude='*.ko'         --exclude='*.mod'         --exclude='*.cmd'         --exclude='*.tmp'         --exclude='.tmp_*'         --exclude='vmlinux'         --exclude='vmlinux.o'         --exclude='vmlinux.a'         --exclude='System.map'         --exclude='modules.order'         --exclude='modules-only.symvers'         .
    log "build tree archive: $(du -h "$BUILD_TAR" | awk '{print $1}')"
}

disk_by_id() {
    local target link
    target="$(readlink -f "$SCRATCH_DEV")"
    for link in /dev/disk/by-id/ata-*; do
        [[ -e "$link" ]] || continue
        if [[ "$(readlink -f "$link")" == "$target" ]]; then
            printf '%s\n' "$link"
            return 0
        fi
    done
    return 1
}

create_pool() {
    local by_id

    if (( ! ASSUME_YES )); then
        printf 'This will DESTROY %s (%s) and create zpool %s.\n' \
            "$SCRATCH_DEV" "$SCRATCH_MNT" "$POOL_NAME"
        printf 'Type DESTROY to continue: '
        local answer
        read -r answer
        [[ "$answer" == "DESTROY" ]] || die "aborted by operator"
    fi

    by_id="$(disk_by_id)" || die "no /dev/disk/by-id/ata-* link for $SCRATCH_DEV"
    log "using stable device path $by_id"

    backup_build_tree

    log "unmounting the ext4 scratch"
    umount "$SCRATCH_MNT"
    SCRATCH_MOUNTED=0

    log "wiping $SCRATCH_DEV"
    wipefs -a "$SCRATCH_DEV"

    log "creating zpool $POOL_NAME"
    zpool create -f \
        -o ashift=12 \
        -O compression=lz4 \
        -O atime=off \
        -O xattr=sa \
        -O acltype=posix \
        -m "$POOL_MNT" \
        "$POOL_NAME" "$by_id"
    zpool set autoexpand=on "$POOL_NAME"

    log "creating target datasets"
    zfs create "$POOL_NAME/source"
    zfs create "$POOL_NAME/source/family-photos"
    zfs create "$POOL_NAME/source/raw-photos"
    zfs create "$POOL_NAME/system"
    zfs create "$POOL_NAME/system/kernel-$SRC_VERSION"

    log "restoring the prepared kernel build tree onto the pool"
    tar -C "$POOL_MNT/system/kernel-$SRC_VERSION" -xzf "$BUILD_TAR"
    rm -f "$BUILD_TAR"
    ln -sfn "$POOL_MNT/system/kernel-$SRC_VERSION" \
        "/lib/modules/$EXPECTED_KERNEL/build"
    ln -sfn "$POOL_MNT/system/kernel-$SRC_VERSION" \
        "/lib/modules/$EXPECTED_KERNEL/source"

    zpool status -v "$POOL_NAME"
    zfs list -r -o name,used,avail,mountpoint "$POOL_NAME"

    log "NOTE: the zfs module is installed and the pool is imported now."
    log "The Ansible role must deploy the boot-time import retry and the sync."
}

print_next() {
    local by_id
    by_id="$(disk_by_id || true)"

    cat <<EOF

Bootstrap complete.

  zfs module: installed and loaded for $EXPECTED_KERNEL
  scratch:    $SCRATCH_DEV (ext4)
  build tree: $SCRATCH_MNT/linux-$SRC_VERSION
  build symlink: /lib/modules/$EXPECTED_KERNEL/build
  scratch state: unmounted on exit unless --keep-scratch was given

The build tree still lives on the ext4 scratch disk. Re-run with --create-pool
to archive it, reformat the disk and restore the tree on the pool:

  sudo $0 --create-pool

Manual pool creation (the build tree and the build symlink will be lost):

  sudo umount $SCRATCH_MNT 2>/dev/null || true
  sudo wipefs -a $SCRATCH_DEV
  sudo zpool create -o ashift=12 -O compression=lz4 -O atime=off \\
      -O xattr=sa -O acltype=posix -m $POOL_MNT \\
      $POOL_NAME ${by_id:-<by-id-path>}
  sudo zfs create $POOL_NAME/source
  sudo zfs create $POOL_NAME/source/family-photos
  sudo zfs create $POOL_NAME/source/raw-photos

After that, run the Ansible play for the appliance to deploy the boot-time import
retry and the zfs send/receive sync.
EOF
}

cleanup() {
    local rc=$?
    trap - EXIT

    if zpool list -H -o name "$TEST_POOL" >/dev/null 2>&1; then
        zpool destroy -f "$TEST_POOL" 2>/dev/null || true
    fi
    rm -f "$SCRATCH_MNT/zfs-test.img" 2>/dev/null || true

    if (( SCRATCH_MOUNTED )) && (( ! KEEP_SCRATCH )); then
        umount "$SCRATCH_MNT" 2>/dev/null || true
    fi

    exit "$rc"
}

trap cleanup EXIT

main() {
    check_host
    load_ugreen_modules
    persist_ugreen_modules
    clean_broken_zfs_dkms
    check_scratch
    install_build_deps
    prepare_source
    install_zfs
    test_file_pool

    if (( CREATE_POOL )); then
        create_pool
    else
        print_next
    fi
}

main "$@"
