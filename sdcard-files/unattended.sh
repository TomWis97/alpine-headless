#!/bin/sh

# SPDX-License-Identifier: MIT
#
# Unattended sys-disk Alpine install + cloud-init handoff.
#
# Runs automatically once, at first boot, from Alpine's headless-bootstrap
# apkovl overlay (https://github.com/macmpi/alpine-linux-headless-bootstrap).
#
# What this does NOT do: create users, set passwords, or configure
# networking beyond a transient DHCP link needed to fetch packages during
# install. All of that is left entirely to cloud-init, seeded from local
# files placed next to this script on the boot media (see README.md) - no
# HTTP datasource server involved.
#
# HOW TO USE
# - format an SD card, extract the official alpine-rpi-*.tar.gz onto it
# - copy this file, headless.apkovl.tar.gz, authorized_keys, user-data,
#   meta-data and (optionally) network-config, kernel-opts, opt-out onto
#   the same (root of) SD card partition
# - boot the Pi, let this script run to completion (watch progress over the
#   ALHB bootstrap ssh session, or just wait - it reboots on its own)
# - after reboot, cloud-init will have applied user-data

## CUSTOMIZE values below to your needs
MY_DISK="mmcblk0"      # target disk device (mmcblk0 on real Pi SD card)
MY_HOSTNAME="alpine"   # placeholder only - cloud-init's "hostname" module overrides this on first real boot
MY_KERNEL_OPTS_DEFAULT="quiet"  # used unless a "kernel-opts" file is supplied (see README)

# shellcheck disable=SC2142  # known special case
alias _logger='logger -st "${0##*/}"'

# Persist everything this script (and setup-alpine, apk, etc underneath it)
# prints, so a failure can be diagnosed after the fact over ssh - this runs
# unattended with no console attached on real hardware.
exec >>/tmp/unattended.log 2>&1
_logger "unattended.sh starting - full output logged to /tmp/unattended.log"

# mmcblk/nvme-style device names need a "p" before the partition number.
case "$MY_DISK" in
	*[0-9]) MY_PART_SEP="p" ;;
	*) MY_PART_SEP="" ;;
esac
MY_BOOT="${MY_DISK}${MY_PART_SEP}1"
MY_ROOT="${MY_DISK}${MY_PART_SEP}2"

# grab used ovl filename from dmesg (same lookup ALHB's headless_bootstrap uses)
ovl="$( dmesg | grep -o 'Loading user settings from .*:' | awk '{print $5}' | sed 's/:.*$//' )"
if [ -f "${ovl}" ]; then
	ovlpath="$( dirname "${ovl}" )"
else
	ovl="$( basename "${ovl}" )"
	ovlpath=$( find /media -maxdepth 2 -type d -path '*/.*' -prune -o -type f -name "${ovl}" -exec dirname {} \; | head -1 )
	ovl="${ovlpath}/${ovl}"
fi

# Preserve cloud-init seed files (and optional kernel-opts) from the boot
# media before setup-alpine potentially touches/unmounts it.
MY_TMP="$( mktemp -d )"
cp -a "${ovlpath}"/user-data "$MY_TMP"/user-data 2>/dev/null
cp -a "${ovlpath}"/meta-data "$MY_TMP"/meta-data 2>/dev/null
cp -a "${ovlpath}"/network-config "$MY_TMP"/network-config 2>/dev/null

MY_KERNEL_OPTS="$MY_KERNEL_OPTS_DEFAULT"
[ -s "${ovlpath}"/kernel-opts ] && MY_KERNEL_OPTS="$( tr '\n' ' ' < "${ovlpath}"/kernel-opts | sed 's/  */ /g; s/^ *//; s/ *$//' )"

_logger "Starting unattended sys-disk installation on /dev/$MY_DISK"
cat <<-EOF > /tmp/ANSWERFILE
	KEYMAPOPTS=none
	HOSTNAMEOPTS="$MY_HOSTNAME"
	DEVDOPTS=mdev
	INTERFACESOPTS="auto lo
	iface lo inet loopback

	auto eth0
	iface eth0 inet dhcp
	"
	DNSOPTS=""
	TIMEZONEOPTS=UTC
	PROXYOPTS=none
	APKREPOSOPTS="-1 -c"
	USEROPTS=none
	SSHDOPTS=openssh
	NTPOPTS=chrony

	export ERASE_DISKS=/dev/$MY_DISK
	export KERNELOPTS="$MY_KERNEL_OPTS"
	# No swap: avoids wearing out SD-card flash, and keeps the partition
	# layout deterministic (boot=1, root=2) on any hardware - on real Pi
	# is_rpi() forces this anyway, but we don't want to depend on that.
	export SWAP_SIZE=0
	DISKOPTS="-m sys /dev/$MY_DISK"
	EOF

# setup-alpine auto-detects Raspberry Pi (via /proc/device-tree/model) and
# forces BOOTFS=vfat, BOOTLOADER=raspberrypi-bootloader, SWAP_SIZE=0 on its
# own - nothing rpi-specific needs to be set here. On non-rpi hardware (e.g.
# our x86 test VM) it picks grub/extlinux instead, using the same script.
SSH_CONNECTION="FAKE" setup-alpine -ef /tmp/ANSWERFILE

_logger "Base install done, mounting new system for cloud-init setup"
mkdir -p /mnt/boot /mnt/tmp /mnt/dev /mnt/proc /mnt/sys
mount /dev/$MY_ROOT /mnt
mount /dev/$MY_BOOT /mnt/boot
mount --bind /tmp /mnt/tmp
mount --bind /dev /mnt/dev
mount --bind /proc /mnt/proc
mount --bind /sys /mnt/sys

cat <<-EOF >/tmp/sys-setup.sh
	#!/bin/sh
	alias _logger='logger -st "${0##*/}"'

	_logger "Installing cloud-init"
	apk add cloud-init

	mkdir -p /etc/cloud/cloud.cfg.d
	cat <<-INNEREOF >/etc/cloud/cloud.cfg.d/99-nocloud.cfg
		datasource_list: [ NoCloud, None ]
		datasource:
		  NoCloud:
		    fs_label: null
		INNEREOF

	mkdir -p /var/lib/cloud/seed/nocloud
	if install -m600 "$MY_TMP"/user-data /var/lib/cloud/seed/nocloud/user-data; then
		_logger "Seeded cloud-init user-data"
	else
		printf '#cloud-config\n{}\n' >/var/lib/cloud/seed/nocloud/user-data
		_logger "No user-data supplied on boot media - seeding empty config"
	fi
	install -m600 "$MY_TMP"/meta-data /var/lib/cloud/seed/nocloud/meta-data 2>/dev/null || \
		printf 'instance-id: %s\nlocal-hostname: $MY_HOSTNAME\n' "\$(cat /proc/sys/kernel/random/uuid)" >/var/lib/cloud/seed/nocloud/meta-data
	install -m600 "$MY_TMP"/network-config /var/lib/cloud/seed/nocloud/network-config 2>/dev/null && \
		_logger "Seeded cloud-init network-config"

	rc-update add cloud-init-local boot
	rc-update add cloud-init default
	rc-update add cloud-config default
	rc-update add cloud-final default

	# Alpine doesn't mount any cgroup hierarchy by default - without this,
	# /sys/fs/cgroup stays empty forever regardless of kernel support or
	# any cgroup_* cmdline options, which matters for anything wanting to
	# use cgroups later (containers, resource limits, etc).
	rc-update add cgroups sysinit

	# cloud-init's user-data owns the real admin account; lock root out entirely.
	passwd -l root

	rm -rf "$MY_TMP"
	EOF
chmod +x /tmp/sys-setup.sh

_logger "Running cloud-init setup on disk-based system"
chroot /mnt /tmp/sys-setup.sh
sync

_logger "Resulting boot cmdline (already written by setup-alpine via KERNELOPTS):"
cat /mnt/boot/cmdline.txt 2>/dev/null

_logger "Cleaning up mounts"
umount /mnt/sys
umount /mnt/proc
umount /mnt/dev
umount /mnt/tmp
umount /mnt/boot
umount /mnt

_logger "Finished unattended script - rebooting into installed system"
reboot
