#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# libinitramfs.sh - Build the ktest initramfs from a container image
#
# The initramfs userspace derives from a container image (a stripped-down
# Ubuntu, see containers/Containerfile.initramfs), the same way root_image
# derives the VM root filesystems.  /init is a bash script baked into the
# image that mounts the kernel filesystems and drops into an interactive
# bash shell (or boots straight through when ktest.bootnow is on the kernel
# cmdline, as the ktest VMs pass by default); `boot` makes /init mount the
# root named on the kernel cmdline (root= or lustreroot=) and switch_root
# into it.  The host-side additions are kernel build artifacts (modules,
# optionally firmware, the NVIDIA userland payload).

INITRAMFS_IMAGE_TAG=localhost/ktest-initramfs:latest
INITRAMFS_IMAGE_BASE=docker.io/library/ubuntu:26.04

# initramfs_podman_env <dir>
#
# The podman remote client requires $XDG_CONFIG_HOME (~/.config) and
# $XDG_DATA_HOME (~/.local/share) to be owned by the invoking uid.  Under
# --userns=keep-id the job may run as a host uid other than ktest (1000),
# which owns those dirs in the image, so use throwaway dirs under <dir>.

function initramfs_podman_env()
{
    export XDG_CONFIG_HOME="$1/xdg/config" XDG_DATA_HOME="$1/xdg/data"
    mkdir -p "$XDG_CONFIG_HOME" "$XDG_DATA_HOME"
}

# initramfs_image_build
#
# Builds the initramfs container image and prints its id; the build log goes
# to stderr.  Idempotent - re-runs use podman's layer cache, so a no-op
# rebuild is fast.  Builds from a staged context holding only the files the
# Containerfile COPYs: the whole context is tarred up per build, and when
# podman runs remote (CONTAINER_HOST inside the pk job containers, see
# podman_ktest/models.py) it would otherwise stream all of $ktest_dir (.git,
# target/, ...) over the socket.

function initramfs_image_build() (
    set -euo pipefail

    command -v podman &>/dev/null || { echo "podman not found - install podman" >&2; exit 1; }

    local TMPDIR
    TMPDIR="$(mktemp -d)"
    trap 'rm -rf "$TMPDIR"' EXIT

    initramfs_podman_env "$TMPDIR"

    local CTX="$TMPDIR/context"
    mkdir -p "$CTX/conf" "$CTX/containers" "$CTX/init"
    cp "$ktest_dir/conf/modparams.conf" \
       "$ktest_dir/conf/setparams.conf" "$CTX/conf/"
    cp "$ktest_dir/containers/Containerfile.initramfs" "$CTX/containers/"
    cp "$ktest_dir/init/init" "$ktest_dir/init/boot" \
       "$ktest_dir/init/mount.lustreroot" "$CTX/init/"

    # No relying on set -e from here: a caller testing this function's status
    # switches it off
    podman build \
	--build-arg "BASE=$INITRAMFS_IMAGE_BASE" \
	-f "$CTX/containers/Containerfile.initramfs" \
	-t "$INITRAMFS_IMAGE_TAG" \
	--iidfile "$TMPDIR/iid" \
	"$CTX" >&2 || exit 1

    [[ -s "$TMPDIR/iid" ]] || exit 1
    cat "$TMPDIR/iid"
)

# initramfs_fill_base <dir>
#
# Puts into <dir> what the initramfs holds no matter which kernel was built:
# the userspace from the container image $ktest_initramfs_image names (an id
# from an earlier initramfs_image_build), or a fresh build of it, and, when
# ktest_uki_firmware is set, the firmware copied wholesale.  Wants
# initramfs_podman_env set up and set -e on.

function initramfs_fill_base()
{
    local INITRAMFS="$1"

    # The upstream linux-firmware checkout alongside ktest (cloned into the
    # ktest-runner container, see containers/Containerfile.ktest.u26).
    local FIRMWARE_DIR="$ktest_dir/../linux-firmware"
    if [[ $ktest_uki_firmware == 1 && ! -d $FIRMWARE_DIR ]]; then
	echo "linux-firmware checkout not found at $FIRMWARE_DIR"
	exit 1
    fi

    mkdir -p "$INITRAMFS"

    local image="${ktest_initramfs_image:-}"
    if [[ -z $image ]]; then
	echo "Building initramfs container image ($INITRAMFS_IMAGE_TAG)..."
	image=$(initramfs_image_build)
    fi

    # Extract the image into the staging tree.  No xattrs: rootless tar can't
    # set system.* xattrs, and nothing in the initramfs needs file caps - the
    # shell runs as root anyway.
    echo "Extracting initramfs container image..."
    local cid
    cid=$(podman create "$image" /bin/true)
    podman export "$cid" | tar -C "$INITRAMFS" -xf -
    podman rm "$cid" >/dev/null

    # Populate firmware. Copy /lib/firmware first as a base so distro-packaged
    # firmware fills any gaps (e.g. GPU firmware not yet in linux-firmware upstream),
    # then overlay the linux-firmware checkout on top so it takes precedence for
    # chips it does have.
    if [[ $ktest_uki_firmware == 1 ]]; then
	mkdir -p "$INITRAMFS/lib/firmware"
	local src
	for src in /lib/firmware "$FIRMWARE_DIR"; do
	    [[ -d "$src" ]] || continue
	    echo "Copying firmware from $src..."
	    cp -a "$src/i915" "$INITRAMFS/lib/firmware/" 2>/dev/null || true
	    cp -a "$src/nvidia" "$INITRAMFS/lib/firmware/" 2>/dev/null || true
	    find "$src" \( -name 'iwlwifi-*.ucode' -o -name 'iwlwifi-*.pnvm' \) | xargs -r cp -t "$INITRAMFS/lib/firmware/" 2>/dev/null || true
	done
    fi
}

# initramfs_stage_base <dir>
#
# initramfs_fill_base on its own, for a caller that runs it next to the kernel
# build and hands <dir> to mk_initramfs as $ktest_initramfs_base.

function initramfs_stage_base() (
    set -euo pipefail

    command -v podman &>/dev/null || { echo "podman not found - install podman"; exit 1; }

    local TMPDIR
    TMPDIR="$(mktemp -d)"
    trap 'rm -rf "$TMPDIR"' EXIT

    initramfs_podman_env "$TMPDIR"
    initramfs_fill_base "$1"
)

# mk_initramfs
#
# Bundles the modules from $ktest_kernel_binary/lib/modules, includes firmware
# when ktest_uki_firmware is set and the NVIDIA userland payload when
# build_nvidia staged one, and writes $ktest_kernel_binary/initramfs.  The
# rest of the tree is initramfs_fill_base's; if $ktest_initramfs_base names a
# directory, that is one initramfs_stage_base filled already, and it is used
# up here.
#
# Runs in a subshell so set -euo pipefail and the cleanup trap stay scoped to
# this build and don't leak into the caller.

function mk_initramfs() (
    set -euo pipefail

    local FIRMWARE=false
    [[ $ktest_uki_firmware == 1 ]] && FIRMWARE=true

    local MODULES_DIR OUTPUT
    MODULES_DIR="$(readlink -f "$ktest_kernel_binary/lib/modules")"
    OUTPUT="$(readlink -f "$ktest_kernel_binary")/initramfs"

    command -v podman &>/dev/null || { echo "podman not found - install podman"; exit 1; }

    local FIRMWARE_DIR="$ktest_dir/../linux-firmware"

    local TMPDIR
    TMPDIR="$(mktemp -d)"
    local INITRAMFS="$TMPDIR/initramfs"
    local base="${ktest_initramfs_base:-}"
    trap 'rm -rf "$TMPDIR" ${base:+"$base"}' EXIT

    initramfs_podman_env "$TMPDIR"

    if [[ -n $base && -d $base ]]; then
	mv "$base" "$INITRAMFS"
    else
	initramfs_fill_base "$INITRAMFS"
    fi

    echo "Copying modules from $MODULES_DIR..."
    mkdir -p "$INITRAMFS/lib/modules"
    cp -a "$MODULES_DIR/." "$INITRAMFS/lib/modules/"

    # The NVIDIA userland matching the bundled NVIDIA modules, staged by
    # build_nvidia (qlkbuild) from tools/nvidia-userland-payload.sh's squashfs.
    # /init loop-mounts it out of the preserved initramfs and overlays it
    # onto the booted root (overlay_nvidia_userland in init/init).
    if [[ -f "$ktest_kernel_binary/nvidia-userland.squashfs" ]]; then
	echo "Copying NVIDIA userland payload..."
	mkdir -p "$INITRAMFS/lib/nvidia"
	cp "$ktest_kernel_binary/nvidia-userland.squashfs" \
	   "$INITRAMFS/lib/nvidia/userland.squashfs"
    fi

    if $FIRMWARE; then
	local fw_srcs=(/lib/firmware "$FIRMWARE_DIR")
	local src

	# Copy every firmware blob the packaged modules declare (modinfo -F
	# firmware), preserving the path the driver requests it by.  This covers
	# whatever hardware the kernel supports without per-vendor globs.  The
	# wholesale copies above still matter: i915/nvidia/iwlwifi pick some blob
	# names at runtime (GuC/GSP images, ucode API fallback) that
	# MODULE_FIRMWARE doesn't declare.
	echo "Copying firmware declared by packaged modules..."
	{ find "$INITRAMFS/lib/modules" -name '*.ko*' -print0 \
	      | xargs -0 -r modinfo -F firmware 2>/dev/null || true; \
	  cat "$INITRAMFS"/lib/modules/*/modules.builtin.modinfo 2>/dev/null \
	      | tr '\0' '\n' | sed -n 's/^[^=]*\.firmware=//p' || true; } \
	    | sort -u \
	    | while read -r fw; do
		for src in "${fw_srcs[@]}"; do
		    for f in "$src/$fw" "$src/$fw.zst" "$src/$fw.xz"; do
			[[ -e "$f" ]] || continue
			mkdir -p "$INITRAMFS/lib/firmware/$(dirname "$fw")"
			cp "$f" "$INITRAMFS/lib/firmware/$(dirname "$fw")/"
		    done
		done
	    done || true
	cp "$FIRMWARE_DIR/regulatory.db" "$FIRMWARE_DIR/regulatory.db.p7s" "$INITRAMFS/lib/firmware/" 2>/dev/null || \
	    cp /lib/firmware/regulatory.db /lib/firmware/regulatory.db.p7s "$INITRAMFS/lib/firmware/" 2>/dev/null || \
	    echo "Warning: regulatory.db not found, WiFi regulatory domain will be unavailable"

	# Drop the uncompressed firmware blob whenever a .zst/.xz counterpart is
	# also present.  Distro firmware trees ship some blobs (notably the multi-
	# tens-of-MB NVIDIA GSP images) as both raw and compressed; the loader needs
	# only one, and the compressed form is smaller.  ktest kernels build with
	# CONFIG_FW_LOADER_COMPRESS_{XZ,ZSTD}=y, so the compressed blob loads fine.
	find "$INITRAMFS/lib/firmware" -type f \( -name '*.zst' -o -name '*.xz' \) \
	    -print0 | while IFS= read -r -d '' comp; do
		rm -f "${comp%.*}"
	done
    fi

    # Pack into a compressed cpio archive.  zstd -T0 -10 ratios near gzip -9 but
    # at an order of magnitude higher throughput; kernel decompresses with
    # CONFIG_RD_ZSTD (already on in all ktest configs).
    echo "Packing initramfs..."
    (cd "$INITRAMFS" && find . | cpio -H newc -o --quiet) | zstd -T0 -10 -q -f -o "$OUTPUT"

    echo "Initramfs written to: $OUTPUT"
)
