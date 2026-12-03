#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# mk-eac-usb.sh - install a stock Ubuntu that meets the Easy Anti-Cheat
# (EAC Linux v2) requirements onto a USB disk, with a boot entry that
# mounts a local ZFS-backed Lustre filesystem as the root.
#
# The disk gets an EFI system partition and an ext4 root holding the
# image of containers/Containerfile.eac-usb.  It boots through Canonical's
# signed shim, GRUB and kernel from the removable-media path, so the
# firmware needs Secure Boot on with its default keys and nothing else: no
# MOK, no NVRAM entry.
#
# GRUB offers two entries:
#   Lustre root   boot=lustre: import the pool, mount the Lustre targets
#                 and client (mount.lustreroot), switch to it.  Default.
#   Ubuntu        the USB's own root, for updates and as a fallback.

set -euo pipefail

ktest_dir=$(dirname "$(dirname "$(readlink -f "$0")")")

IMAGE_TAG=localhost/ktest-eac-usb:latest
CONTAINERFILE=$ktest_dir/containers/Containerfile.eac-usb
ESP_SIZE=1GiB

usage() {
    cat <<EOF
Usage: $0 [OPTION]... /dev/DEVICE

DESTROYS everything on /dev/DEVICE and installs Ubuntu 26.04 with the
Canonical-signed kernel, ZFS and Lustre modules onto it.

Options:
  -l POOL[,fsname=NAME]  Lustre root to boot (default rootfs,fsname=dd961847)
  -c "ARGS"              extra kernel options for the Lustre root entry
  -p "PACKAGES"          extra packages, e.g. the signed NVIDIA modules:
                         linux-modules-nvidia-595-generic-hwe-26.04-edge
  -u USER                create a sudo user (asks for the password);
                         otherwise asks for a root password
  -y                     don't ask for confirmation or passwords (leaves
                         every account locked)
  -h                     show this help
EOF
}

lustreroot=rootfs,fsname=dd961847
lustre_cmdline=
extra_packages=
user=
yes=false

while getopts "l:c:p:u:yh" arg; do
    case $arg in
	l) lustreroot=$OPTARG ;;
	c) lustre_cmdline=$OPTARG ;;
	p) extra_packages=$OPTARG ;;
	u) user=$OPTARG ;;
	y) yes=true ;;
	h) usage; exit 0 ;;
	*) usage >&2; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -eq 1 ]] || { usage >&2; exit 1; }
dev=$1

die() { echo "$0: $*" >&2; exit 1; }

[[ $(id -u) -eq 0 ]] || die "must be root - re-run under sudo"
[[ -b $dev ]] || die "not a block device: $dev"

case $(lsblk -no TYPE "$dev" | head -1) in
    disk|loop) ;;
    *) die "$dev is not a whole disk (give the disk, not a partition)" ;;
esac

if lsblk -no MOUNTPOINTS "$dev" | grep -q .; then
    lsblk "$dev" >&2
    die "$dev has mounted filesystems - unmount them first"
fi

for tool in podman sfdisk wipefs mkfs.vfat mkfs.ext4; do
    command -v $tool >/dev/null || die "$tool not found"
done

if ! $yes; then
    echo "About to repartition and install Ubuntu on:"
    echo
    lsblk -o NAME,SIZE,MODEL,FSTYPE,MOUNTPOINTS "$dev"
    echo
    read -rp "This DESTROYS all data on $dev. Type the device path to continue: " confirm
    [[ $confirm == "$dev" ]] || die "aborted"
fi

echo "Building container image ($IMAGE_TAG)..."
# --network=host: the build only needs to reach the Ubuntu archive, and
# root podman's own network setup is not always usable.
podman build --network=host \
    --build-arg "EXTRA_PACKAGES=$extra_packages" \
    -f "$CONTAINERFILE" -t "$IMAGE_TAG" "$ktest_dir"

echo "Partitioning $dev..."
wipefs -a "$dev" >/dev/null
sfdisk --quiet "$dev" <<EOF
label: gpt
size=$ESP_SIZE, type=uefi, name="ESP"
type=linux, name="eac-root"
EOF

# nvme- and loop-style devices get a 'p1' suffix, sd-style a bare '1':
# ask lsblk rather than guessing.
udevadm settle 2>/dev/null || true
blockdev --rereadpt "$dev" 2>/dev/null || true
udevadm settle 2>/dev/null || true
mapfile -t parts < <(lsblk -nrpo NAME,TYPE "$dev" | awk '$2 == "part" { print $1 }')
[[ ${#parts[@]} -eq 2 ]] || die "expected 2 partitions on $dev, found ${#parts[@]}"
esp=${parts[0]} rootpart=${parts[1]}

mkfs.vfat -F 32 -n ESP "$esp" >/dev/null
mkfs.ext4 -q -F -L eac-root "$rootpart"
esp_uuid=$(blkid -s UUID -o value "$esp")
root_uuid=$(blkid -s UUID -o value "$rootpart")

root=$(mktemp -d --tmpdir mk-eac-usb-XXXXXXXXXX)
cleanup() {
    umount --recursive "$root" 2>/dev/null || true
    rmdir "$root" 2>/dev/null || true
}
trap cleanup EXIT

mount "$rootpart" "$root"
mkdir -p "$root/boot/efi"
mount "$esp" "$root/boot/efi"

echo "Extracting the image..."
cid=$(podman create "$IMAGE_TAG" /bin/true)
podman export "$cid" | tar -C "$root" --xattrs --xattrs-include='*' -xf -
podman rm "$cid" >/dev/null

# podman bind-mounts these during the build, so the export ships stubs.
ln -sfn ../run/systemd/resolve/stub-resolv.conf "$root/etc/resolv.conf"
echo eac-usb > "$root/etc/hostname"
printf '127.0.0.1 localhost\n127.0.1.1 eac-usb\n' > "$root/etc/hosts"

cat > "$root/etc/fstab" <<EOF
UUID=$root_uuid /         ext4 errors=remount-ro 0 1
UUID=$esp_uuid  /boot/efi vfat umask=0077        0 1
EOF

cat > "$root/etc/default/lustreroot" <<EOF
# Read by /etc/grub.d/09_lustreroot; run update-grub after a change.
LUSTREROOT="$lustreroot"
LUSTREROOT_CMDLINE="$lustre_cmdline"
EOF

for fs in proc sys dev dev/pts; do
    mount --bind "/$fs" "$root/$fs"
done
in_root() { chroot "$root" /usr/bin/env -i PATH=/usr/sbin:/usr/bin "$@"; }

if [[ -n $user ]]; then
    in_root useradd -m -s /bin/bash -G sudo "$user"
    $yes || in_root passwd "$user"
elif ! $yes; then
    echo "Set the root password:"
    in_root passwd root
fi

echo "Installing the boot loader..."
# --removable: the firmware's fallback path, so no NVRAM entry is needed.
# --uefi-secure-boot: copy Canonical's signed shim and GRUB as they are;
# a GRUB image built here would be unsigned.
in_root grub-install --target=x86_64-efi --efi-directory=/boot/efi \
    --removable --no-nvram --uefi-secure-boot >/dev/null

# The signed GRUB image looks for its configuration under /boot/grub of
# the partition it was loaded from, the ESP.  Put a stub there that points
# at the real one on the root partition.
mkdir -p "$root/boot/efi/boot/grub"
cat > "$root/boot/efi/boot/grub/grub.cfg" <<EOF
search.fs_uuid $root_uuid root
set prefix=(\$root)'/boot/grub'
configfile \$prefix/grub.cfg
EOF

in_root update-initramfs -c -k all
in_root update-grub

umount --recursive "$root"
sync

cat <<EOF

EAC boot disk ready: $dev

Before booting it, in the firmware setup:
  - enable Secure Boot with the factory default keys (no custom db keys
    or MOKs)
  - enable the TPM 2.0 and the IOMMU (AMD-Vi / VT-d)

The default GRUB entry mounts the Lustre root "$lustreroot"; the second
boots the USB's own Ubuntu.  Run \`sudo eac-check\` in either to compare
the system with the EAC requirements.
EOF
