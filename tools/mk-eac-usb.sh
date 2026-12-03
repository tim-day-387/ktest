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
#   Ubuntu        the USB's own root, for updates and as a fallback.  A
#                 console only; -b usb makes it the default.  lustre-help
#                 there shows how to mount or boot the Lustre root.

set -euo pipefail

ktest_dir=$(dirname "$(dirname "$(readlink -f "$0")")")

IMAGE_TAG=localhost/ktest-eac-usb:latest
CONTAINERFILE=$ktest_dir/containers/Containerfile.eac-usb
ESP_SIZE=1GiB
# The uid of the desktop user in the Lustre root (DESKTOP_UID of
# containers/Containerfile.desktop), so the files there are the user's own
# when the Lustre root is mounted from the USB's console.
USER_UID=1000

usage() {
    cat <<EOF
Usage: $0 -l POOL,fsname=NAME [OPTION]... /dev/DEVICE

DESTROYS everything on /dev/DEVICE and installs Ubuntu 26.04 with the
Canonical-signed kernel, ZFS and Lustre modules onto it.

Options:
  -l POOL,fsname=NAME    Lustre root to boot, e.g. rootfs,fsname=876837e9
                         (required: fsnames are random, see root_image)
  -c "ARGS"              extra kernel options for the Lustre root entry
  -b lustre|usb          default GRUB entry: the Lustre root (default) or
                         the USB's own Ubuntu, a console
  -n SERIES              install Canonical's signed NVIDIA modules of a
                         driver series, e.g. 595, with their firmware
  -p "PACKAGES"          extra packages
  -u USER                create a sudo user with uid $USER_UID, the uid of
                         the user of the Lustre root (asks for the
                         password); otherwise asks for a root password
  -a                     log USER in on the first console without a
                         password, and let sudo run without one (needs -u)
  -y                     don't ask for confirmation or passwords (leaves
                         every account locked)
  -h                     show this help
EOF
}

lustreroot=
lustre_cmdline=
extra_packages=
nvidia_series=
default_entry=lustre
user=
autologin=false
yes=false

while getopts "l:c:b:n:p:u:ayh" arg; do
    case $arg in
	l) lustreroot=$OPTARG ;;
	c) lustre_cmdline=$OPTARG ;;
	b) default_entry=$OPTARG ;;
	n) nvidia_series=$OPTARG ;;
	p) extra_packages=$OPTARG ;;
	u) user=$OPTARG ;;
	a) autologin=true ;;
	y) yes=true ;;
	h) usage; exit 0 ;;
	*) usage >&2; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -eq 1 ]] || { usage >&2; exit 1; }
dev=$1

die() { echo "$0: $*" >&2; exit 1; }

case $default_entry in
    lustre) grub_default=0 ;;
    usb) grub_default=1 ;;
    *) die "-b takes lustre or usb, not '$default_entry'" ;;
esac
! $autologin || [[ -n $user ]] || die "-a needs a user (-u)"
[[ $lustreroot == ?*,fsname=?* ]] ||
    die "-l POOL,fsname=NAME is required (zfs list shows POOL/NAME-mgs_mdt)"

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
    --build-arg "NVIDIA_SERIES=$nvidia_series" \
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

# 09_lustreroot sorts first, so the Lustre root is entry 0 and the USB's
# own Ubuntu entry 1.
cat > "$root/etc/default/grub.d/60-default.cfg" <<EOF
# Default GRUB entry: 0 is the Lustre root, 1 this USB's own Ubuntu.
# Run update-grub after a change.
GRUB_DEFAULT=$grub_default
EOF

for fs in proc sys dev dev/pts; do
    mount --bind "/$fs" "$root/$fs"
done
in_root() { chroot "$root" /usr/bin/env -i PATH=/usr/sbin:/usr/bin "$@"; }

if [[ -n $user ]]; then
    # Ubuntu's base image ships a default 'ubuntu' user at this uid; drop
    # whoever holds it.
    if existing=$(in_root getent passwd $USER_UID | cut -d: -f1) &&
       [[ -n $existing ]]; then
	in_root userdel -r "$existing" 2>/dev/null || in_root userdel "$existing"
    fi
    in_root useradd -m -u $USER_UID -s /bin/bash -G sudo "$user"
    if $autologin; then
	# The password can stay locked: nothing asks for it.  That also
	# keeps the account closed to ssh.
	mkdir -p "$root/etc/systemd/system/getty@tty1.service.d"
	cat > "$root/etc/systemd/system/getty@tty1.service.d/autologin.conf" <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -f -- \\\\u' --noclear --autologin $user - \$TERM
EOF
	echo "$user ALL=(ALL) NOPASSWD: ALL" > "$root/etc/sudoers.d/$user"
	chmod 0440 "$root/etc/sudoers.d/$user"
    else
	$yes || in_root passwd "$user"
    fi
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

nvidia_version=$(cat "$root/etc/nvidia-modules-version" 2>/dev/null || true)

umount --recursive "$root"
sync

cat <<EOF

EAC boot disk ready: $dev

Before booting it, in the firmware setup:
  - enable Secure Boot with the factory default keys (no custom db keys
    or MOKs)
  - enable the TPM 2.0 and the IOMMU (AMD-Vi / VT-d)

The first GRUB entry mounts the Lustre root "$lustreroot"; the second
boots the USB's own Ubuntu, where \`lustre-help\` shows how to mount or
boot the Lustre root.  The default is the $default_entry entry.  Run
\`sudo eac-check\` in either to compare the system with the EAC
requirements.
EOF

if [[ -n $nvidia_version ]]; then
    cat <<EOF

The NVIDIA modules are driver $nvidia_version.  The Lustre root needs the
userland of exactly that release (containers/Containerfile.desktop).
EOF
fi
