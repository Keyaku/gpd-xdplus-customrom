#!/bin/bash
# install.sh — install a GPD XD+ LineageOS 18.1 release onto a device that already
# has TWRP on its recovery partition.
#
# Standalone: does NOT need a LineageOS source tree, and does not source env.sh.
# All it needs is `adb`, `fastboot`, and the release zip you downloaded.
#
#   ./install.sh lineage-18.1-<date>-UNOFFICIAL-xdplus.zip
#   ./install.sh --boot boot.img lineage-18.1-<date>-UNOFFICIAL-xdplus.zip
#   ./install.sh --wipe lineage-18.1-<date>-UNOFFICIAL-xdplus.zip
#
# Options:
#   --boot <img>   also dd this boot.img to the boot partition after the zip.
#                  REQUIRED if you use Magisk: the zip writes boot too, so a plain
#                  install silently replaces your Magisk-patched kernel.
#   --wipe         factory reset (wipe /data + /cache) before installing. Needed
#                  when coming from another ROM or a different Android version.
#   --keep-adb     leave the device in recovery at the end instead of rebooting.
#   --backup-dir <dir>  where the boot-chain copy goes (layout packages only).
#   -y             don't ask for confirmation.
#   --restore-tee  no zip: only put the stock TEE back (see below).
#   --tee-backup <dir>  the boot-chain copy to restore from (default: the oldest
#                  usable one under --backup-dir for this device).
#   --strict-boot  release-4 installer only, off by default: install the boot
#                  firmware that REFUSES any boot image not signed with the
#                  project key (see "Strict boot" below).
#   --recovery <img>  no zip: only replace TWRP with this image (see "Recovery").
#
# A partition-layout package (the release-4 installer, or the way back to the
# release-3 layout) is sent by ADB sideload instead: it erases internal storage,
# so it must not live there. Such a package erases the device whatever --wipe
# says, and --boot does not apply to it. Before sending one, the script copies
# the boot chain (partition table, preloader, tee1, tee2, lk) to this PC, under
# --backup-dir (default ./xdplus-backup/<serial>/<time>); without that copy
# there is no way back to the stock TEE, so a failed copy stops the install.
#
# After the way-back package, the script puts the stock TEE back when the device
# was switched to OP-TEE: tee1 from the device's own stock mirror tee2, and the
# preloader from that copy (a TEE switch zip's own backup folder also works).
# It runs on the device, read back and rolled back on a mismatch. A device that
# was never switched is left alone. Release 3 needs the stock TEE.
#
# Strict boot: by default the device checks each boot image and reports the
# result to apps, but starts it either way. With --strict-boot it starts only
# boot images signed with the project key: official updates keep working and
# KernelSU stays (it is built into the kernel), while a Magisk-patched boot
# image or a custom kernel is refused and the device then needs a USB rescue.
# It does not stop someone with a USB cable from replacing the firmware itself.
# Installing again without the option turns it off.
#
# Recovery: --recovery writes a TWRP image to the recovery partition, on its own,
# never in the same run as a ROM zip: release 4 needs the Android 16 TWRP, which
# can read its encrypted storage. It first copies the TWRP on the device to this
# PC, reads the new one back and puts the old one back on a mismatch, then starts
# the new TWRP once to prove it boots. To go back, run --recovery with that copy.
#
# This script cannot install onto a stock device that has no TWRP. See
# docs/INSTALL.md for how to get TWRP on via SP Flash Tool first.
set -uo pipefail

BACKUP_ROOT=./xdplus-backup
TEE_BACKUP=""; RESTORE_TEE=0
BOOTIMG=""; WIPE=0; ASSUME_YES=0; KEEP_ADB=0; ZIP=""; STRICT=0; RECOVERY=
while [ $# -gt 0 ]; do
	case "$1" in
		--boot)     BOOTIMG="$2"; shift 2;;
		--wipe)     WIPE=1; shift;;
		--keep-adb) KEEP_ADB=1; shift;;
		--backup-dir) BACKUP_ROOT="$2"; shift 2;;
		--tee-backup) TEE_BACKUP="$2"; shift 2;;
		--restore-tee) RESTORE_TEE=1; shift;;
		--strict-boot) STRICT=1; shift;;
		--recovery) RECOVERY="$2"; shift 2;;
		-y|--yes)   ASSUME_YES=1; shift;;
		-h|--help)  sed -n '2,58p' "$0"; exit 0;;
		-*)         echo "unknown option: $1" >&2; exit 2;;
		*)          ZIP="$1"; shift;;
	esac
done

die()  { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

# TWRP's kernel exposes the eMMC by-name links under a different node than the
# running system does. Try both, in TWRP order.
BYNAME_CANDIDATES="/dev/block/platform/soc/11230000.mmc/by-name /dev/block/platform/mtk-msdc.0/11230000.MSDC0/by-name"

# --- preflight ---------------------------------------------------------------
step "Checking prerequisites"
command -v adb      >/dev/null || die "adb not found. Install android-tools / platform-tools."
command -v fastboot >/dev/null || die "fastboot not found. Install android-tools / platform-tools."
command -v timeout  >/dev/null || die "timeout not found. Install coreutils."

# Every adb call is bounded: a hung device must end in an error, not a wait.
adb() {
	local t=120
	case "${1-} ${2-}" in sideload*|push*|pull*|"shell twrp"*|wait-for*) t=1800 ;; esac
	timeout "$t" adb "$@"
}
[ -z "$TEE_BACKUP" ] || [ -d "$TEE_BACKUP" ] || die "--tee-backup: no such folder: $TEE_BACKUP"
if [ -n "$RECOVERY" ]; then
	[ -z "$ZIP" ] && [ "$RESTORE_TEE" -eq 0 ] && [ -z "$BOOTIMG" ] && [ "$WIPE" -eq 0 ] \
		|| die "--recovery runs on its own: no zip, --boot, --wipe or --restore-tee."
	[ -f "$RECOVERY" ] || die "recovery image not found: $RECOVERY"
	head -c 8 "$RECOVERY" | grep -q 'ANDROID!' || die "$RECOVERY is not an Android boot image (missing ANDROID! magic)."
	echo "recovery   : $RECOVERY"
	echo
	echo "Replaces the TWRP on this device. The current one is copied to this PC first."
	echo "If the new TWRP did not start, the device would still boot Android, but a"
	echo "broken recovery can only be rewritten from a PC (SP Flash Tool)."
	if [ "$ASSUME_YES" -ne 1 ]; then
		printf 'Continue? [y/N] '
		read -r ans
		case "$ans" in y|Y|yes|YES) ;; *) echo "Aborted."; exit 1;; esac
	fi
elif [ "$RESTORE_TEE" -eq 1 ]; then
	[ -z "$ZIP" ] || die "--restore-tee takes no zip."
	echo "Puts the stock TEE back (tee1 and the preloader) if this device was switched to OP-TEE."
	if [ "$ASSUME_YES" -ne 1 ]; then
		printf 'Continue? [y/N] '
		read -r ans
		case "$ans" in y|Y|yes|YES) ;; *) echo "Aborted."; exit 1;; esac
	fi
else
[ -n "$ZIP" ]  || die "no release zip given. Usage: $0 [options] <release.zip>"
[ -f "$ZIP" ]  || die "release zip not found: $ZIP"
# Listed once into a variable: under pipefail, `unzip | grep -q` can fail on SIGPIPE.
LISTING=$(unzip -l "$ZIP" 2>/dev/null)
grep -q 'META-INF/com/google/android/updater-script' <<< "$LISTING" \
	|| die "$ZIP does not look like a flashable ROM zip (no updater-script)."
LAYOUT=0
grep -q ' gpt_layout\.sh$' <<< "$LISTING" && LAYOUT=1
[ "$LAYOUT" -eq 1 ] && [ -n "$BOOTIMG" ] \
	&& die "--boot does not apply to a partition-layout package."
if [ "$STRICT" -eq 1 ]; then
	[ "$LAYOUT" -eq 1 ] || die "--strict-boot applies to the release-4 installer package only."
	unzip -p "$ZIP" tee/tee.conf 2>/dev/null | grep -q '^TEE1_RESULT_STRICT_SHA=[0-9a-f]\{64\}$' \
		|| die "this package does not carry the strict boot firmware."
fi
if [ -n "$BOOTIMG" ]; then
	[ -f "$BOOTIMG" ] || die "boot image not found: $BOOTIMG"
	head -c 8 "$BOOTIMG" | grep -q 'ANDROID!' || die "$BOOTIMG is not an Android boot image (missing ANDROID! magic)."
fi
echo "zip        : $ZIP"
echo "boot.img   : ${BOOTIMG:-none, the kernel inside the zip will be used}"
echo "wipe /data : $([ $WIPE -eq 1 ] && echo YES || echo no)"

if [ -z "$BOOTIMG" ]; then
	echo
	echo "NOTE: installing the zip overwrites the boot partition. If this device is"
	echo "      rooted with Magisk, root will be LOST unless you pass --boot with a"
	echo "      Magisk-patched boot.img."
fi

if [ "$LAYOUT" -eq 1 ]; then
	echo
	echo "This package CHANGES THE PARTITION LAYOUT and ERASES EVERYTHING on the device,"
	echo "internal storage included. Back up first. It is sent by ADB sideload."
fi
if [ "$STRICT" -eq 1 ]; then
	echo
	echo "STRICT BOOT: the device will start ONLY boot images signed with the project key."
	echo "  - Official updates keep working; KernelSU root stays."
	echo "  - A Magisk-patched boot image or a custom kernel will NOT start, and the"
	echo "    device then needs a USB rescue from a PC."
	echo "  - It does not stop someone with a USB cable from replacing the firmware."
	echo "  - Installing again without --strict-boot turns it off."
fi

if [ "$ASSUME_YES" -ne 1 ]; then
	echo
	if [ "$LAYOUT" -eq 1 ]; then
		echo "This will erase the whole device."
	else
		echo "This will overwrite /system, /boot$([ $WIPE -eq 1 ] && echo ', and ERASE ALL USER DATA')."
	fi
	printf 'Continue? [y/N] '
	read -r ans
	case "$ans" in y|Y|yes|YES) ;; *) echo "Aborted."; exit 1;; esac
fi
fi

# --- route to recovery -------------------------------------------------------
step "Routing device to TWRP recovery"
if ! adb devices | grep -q 'recovery$' && adb devices | grep -q 'device$'; then
	echo "device is booted; rebooting to recovery..."
	adb reboot recovery 2>/dev/null
	for _ in $(seq 1 24); do adb devices | grep -q 'recovery$' && break; sleep 5; done
fi
if ! adb devices | grep -q 'recovery$'; then
	# Fallback, release 3 only: on Android 16 the bootloader route reaches no
	# fastboot and leaves a command in para that LK does not understand.
	if adb devices | grep -q 'device$'; then
		rel=$(adb shell getprop ro.build.version.release 2>/dev/null | tr -dc '0-9')
		[ "${rel:-0}" -lt 16 ] || die "device did not reboot to TWRP. Boot it into recovery manually (power + volume) and re-run."
		echo "rebooting to bootloader..."
		adb reboot bootloader 2>/dev/null
	fi
	# The bootloader is locked, so `fastboot flash` is refused — but the OEM
	# reboot-recovery command still works and is how we reach TWRP.
	for _ in $(seq 1 40); do fastboot devices 2>/dev/null | grep -q fastboot && break; sleep 3; done
	fastboot devices 2>/dev/null | grep -q fastboot \
		&& { echo "in fastboot; requesting recovery..."; fastboot oem reboot-recovery >/dev/null 2>&1; }
fi
for _ in $(seq 1 40); do adb devices | grep -q 'recovery$' && break; sleep 5; done
adb devices | grep -q 'recovery$' \
	|| die "device never reached TWRP. Boot it into recovery manually (power + volume) and re-run."
echo "TWRP reached."

# Resolve the by-name dir on this TWRP build once, and reuse it.
BYNAME=""
for c in $BYNAME_CANDIDATES; do
	adb shell "[ -d $c ]" >/dev/null 2>&1 && { BYNAME="$c"; break; }
done
[ -n "$BYNAME" ] || die "could not locate the by-name block device dir in TWRP."
echo "by-name    : $BYNAME"

# --- partition-layout package: ADB sideload ----------------------------------
wait_recovery() {
	for _ in $(seq 1 60); do adb devices | grep -q 'recovery$' && return 0; sleep 5; done
	return 1
}
# One sideload pass; prints the package's verdict: done, restore-done, again, failed.
sideload_once() {
	local n0
	n0=$(adb shell 'wc -l < /tmp/recovery.log' 2>/dev/null | tr -dc 0-9)
	# The package reads this file; set on every pass, a reboot of TWRP clears it.
	if [ "$STRICT" -eq 1 ]; then
		adb shell 'touch /tmp/xdplus-strict-boot' >/dev/null 2>&1
		[ "$(adb shell '[ -e /tmp/xdplus-strict-boot ] && echo set' 2>/dev/null | tr -d '\r')" = set ] \
			|| { echo failed; return; }
	else
		adb shell 'rm -f /tmp/xdplus-strict-boot' >/dev/null 2>&1
	fi
	adb shell twrp sideload >/dev/null 2>&1
	for _ in $(seq 1 30); do adb devices | grep -q 'sideload$' && break; sleep 2; done
	adb devices | grep -q 'sideload$' || { echo failed; return; }
	adb sideload "$ZIP" >&2
	wait_recovery || { echo failed; return; }
	local log
	log=$(adb shell "tail -n +$(( ${n0:-0} + 1 )) /tmp/recovery.log" 2>/dev/null)
	case "$log" in
		*"TWRP still sees the old one"*) echo again ;;
		*"Done. Reboot to System"*) echo done ;;
		*"Done. Now flash the release-3 zip"*) echo restore-done ;;
		*) echo failed ;;
	esac
}
# Copy the boot chain to the PC: dd to TWRP's RAM, hash there, pull, compare.
# Every run gets its own folder; nothing is ever overwritten.
backup_boot_chain() {
	local serial dir item name src cnt rh lh t1 t2
	serial=$(adb get-serialno 2>/dev/null | tr -dc 'A-Za-z0-9._-')
	dir="$BACKUP_ROOT/${serial:-unknown}/$(date +%Y%m%d-%H%M%S)"
	while [ -e "$dir" ]; do dir="$dir+"; done
	mkdir -p "$dir" || die "cannot create the backup folder $dir"
	for item in "gpt /dev/block/mmcblk0 count=34" "boot0 /dev/block/mmcblk0boot0 -" \
			"tee1 $BYNAME/tee1 -" "tee2 $BYNAME/tee2 -" "lk $BYNAME/lk -"; do
		set -- $item; name=$1; src=$2; cnt=$3; [ "$cnt" = - ] && cnt=
		rh=$(adb shell "dd if=$src of=/tmp/xdbk.$name bs=512 $cnt 2>/dev/null && sha256sum /tmp/xdbk.$name" 2>/dev/null | awk '{print $1}')
		[ ${#rh} -eq 64 ] || die "could not read $name on the device; nothing was written."
		adb pull "/tmp/xdbk.$name" "$dir/$name.img" >/dev/null 2>&1
		lh=$(sha256sum "$dir/$name.img" 2>/dev/null | awk '{print $1}')
		[ "$rh" = "$lh" ] || die "the copy of $name did not arrive intact; nothing was written. Re-run."
		echo "$lh  $name.img" >> "$dir/SHA256SUMS"
	done
	adb shell 'rm -f /tmp/xdbk.*' >/dev/null 2>&1
	t1=$(awk '$2 == "tee1.img" {print $1}' "$dir/SHA256SUMS")
	t2=$(awk '$2 == "tee2.img" {print $1}' "$dir/SHA256SUMS")
	if [ "$t1" = "$t2" ]; then
		echo "tee1: stock (identical to its mirror tee2)" > "$dir/STATE"
	else
		echo "tee1: not stock (differs from its mirror tee2)" > "$dir/STATE"
	fi
	echo "boot chain copied to $dir ($(cat "$dir/STATE")). Keep this folder."
}

# A copy is usable for this device when its tee2 is the device's tee2, its tee1
# was still stock (so its preloader is the stock one) and boot0 is a preloader.
tee_copy_ok() {	# dir device-tee2-sha
	local d=$1
	[ -f "$d/boot0.img" ] && [ -f "$d/tee1.img" ] && [ -f "$d/tee2.img" ] || return 1
	[ "$(head -c 9 "$d/boot0.img")" = EMMC_BOOT ] || return 1
	[ "$(sha256sum < "$d/tee2.img" | cut -d' ' -f1)" = "$2" ] || return 1
	cmp -s "$d/tee1.img" "$d/tee2.img"
}

# The device-side half: both writes with read-back, rolled back on a mismatch.
# It runs detached, so a dropped cable cannot stop it between the two writes.
TEE_RESTORE_SH='
T1=$1 T2=$2 B0=$3 RO=$4 NEW=$5 NP=$6 W=/tmp/xdrs
h() { dd if="$1" bs="$2" count=1 2>/dev/null | sha256sum | cut -d" " -f1; }
end() { echo "$*" > $W.result; exit 0; }
NT=$(blockdev --getsize64 "$T2" 2>/dev/null || stat -c %s "$T2")
t2=$(h "$T2" $NT); want=$(h "$NEW" $NP)
dd if="$T1" of=$W.tee1.old bs=$NT count=1 2>/dev/null
dd if="$B0" of=$W.boot0.old bs=$NP count=1 2>/dev/null
t1old=$(h $W.tee1.old $NT); plold=$(h $W.boot0.old $NP)
[ "$t1old" = "$(h "$T1" $NT)" ] && [ "$plold" = "$(h "$B0" $NP)" ] || end "FAIL could not save the current tee1 and preloader; nothing was written"
if [ "$t1old" != "$t2" ]; then
	dd if="$T2" of="$T1" bs=$NT count=1 conv=notrunc 2>/dev/null; sync
	if [ "$(h "$T1" $NT)" != "$t2" ]; then
		dd if=$W.tee1.old of="$T1" bs=$NT count=1 conv=notrunc 2>/dev/null; sync
		end "FAIL tee1 did not read back; the previous tee1 was put back and nothing else written"
	fi
fi
if [ "$plold" != "$want" ]; then
	echo 0 > "$RO" 2>/dev/null
	dd if="$NEW" of="$B0" bs=$NP count=1 conv=notrunc 2>/dev/null; sync
	if [ "$(h "$B0" $NP)" != "$want" ]; then
		dd if=$W.boot0.old of="$B0" bs=$NP count=1 conv=notrunc 2>/dev/null
		dd if=$W.tee1.old of="$T1" bs=$NT count=1 conv=notrunc 2>/dev/null; sync
		echo 1 > "$RO" 2>/dev/null
		[ "$(h "$B0" $NP)" = "$plold" ] && [ "$(h "$T1" $NT)" = "$t1old" ] \
			&& end "FAIL the preloader did not read back; tee1 and the preloader were put back as they were" \
			|| end "BRICK the preloader is neither the old nor the stock one"
	fi
	echo 1 > "$RO" 2>/dev/null
fi
end "OK"
'

restore_tee() {
	local dir="" d serial sums t1 t2 np want pl cap st r
	sums=$(adb shell "sha256sum $BYNAME/tee1 $BYNAME/tee2" 2>/dev/null | awk '{print $1}')
	t1=$(sed -n 1p <<< "$sums"); t2=$(sed -n 2p <<< "$sums")
	[ ${#t1} -eq 64 ] && [ ${#t2} -eq 64 ] || die "could not read tee1 and tee2 on the device."
	if [ -n "$TEE_BACKUP" ]; then
		tee_copy_ok "$TEE_BACKUP" "$t2" || die "$TEE_BACKUP is not a usable copy for this device: it needs boot0.img, tee1.img and tee2.img taken from this device before its TEE was switched."
		dir=$TEE_BACKUP
	else
		serial=$(adb get-serialno 2>/dev/null | tr -dc 'A-Za-z0-9._-')
		for d in "$BACKUP_ROOT/${serial:-unknown}"/*/; do
			tee_copy_ok "$d" "$t2" && { dir=${d%/}; break; }
		done
	fi
	if [ -z "$dir" ]; then
		[ "$t1" = "$t2" ] && { echo "The TEE is stock (tee1 matches its mirror tee2); nothing to restore."; return 0; }
		die "this device runs a switched TEE and no usable copy of its stock preloader was found under $BACKUP_ROOT. Pass --tee-backup <dir>: a folder this script made, or the xdplus-tee-backup-* folder the TEE switch zip wrote. Release 3 will not boot until the stock TEE is back."
	fi
	np=$(stat -c %s "$dir/boot0.img")
	want=$(sha256sum < "$dir/boot0.img" | cut -d' ' -f1)
	pl=$(adb shell "dd if=/dev/block/mmcblk0boot0 bs=$np count=1 2>/dev/null | sha256sum" 2>/dev/null | awk '{print $1}')
	[ ${#pl} -eq 64 ] || die "could not read the preloader on the device."
	if [ "$t1" = "$t2" ] && [ "$pl" = "$want" ]; then
		echo "The TEE is already stock; nothing to restore."
		return 0
	fi
	cap=$(adb shell cat /sys/class/power_supply/battery/capacity 2>/dev/null | tr -dc 0-9)
	st=$(adb shell cat /sys/class/power_supply/battery/status 2>/dev/null | tr -d '\r')
	[ "${cap:-0}" -ge 30 ] || [ "$st" = Charging ] || [ "$st" = Full ] \
		|| die "charge to 30 % or plug in a charger first (battery ${cap:-?} %, $st)."
	echo "restoring from $dir"
	adb shell 'rm -f /tmp/xdrs.result; [ ! -e /tmp/xdrs.result ]' >/dev/null 2>&1 \
		|| die "could not clear the previous restore result on the device; nothing was written."
	adb push "$dir/boot0.img" /tmp/xdrs.boot0 >/dev/null 2>&1
	[ "$(adb shell sha256sum /tmp/xdrs.boot0 2>/dev/null | awk '{print $1}')" = "$want" ] \
		|| die "the preloader copy did not arrive intact; nothing was written. Re-run."
	d=$(mktemp); printf '%s' "$TEE_RESTORE_SH" > "$d"
	adb push "$d" /tmp/xdrs.sh >/dev/null 2>&1; rm -f "$d"
	adb shell "\$(command -v setsid) sh /tmp/xdrs.sh $BYNAME/tee1 $BYNAME/tee2 /dev/block/mmcblk0boot0 /sys/block/mmcblk0boot0/force_ro /tmp/xdrs.boot0 $np </dev/null >/dev/null 2>&1 &" >/dev/null 2>&1
	r=""; for _ in $(seq 1 60); do
		r=$(adb shell cat /tmp/xdrs.result 2>/dev/null | tr -d '\r')
		[ -n "$r" ] && break; sleep 3
	done
	case "$r" in
		OK) echo "Stock TEE restored: tee1 and the preloader read back as stock." ;;
		BRICK*) die "${r#BRICK }. DO NOT POWER OFF OR REBOOT. Re-run '$0 --restore-tee' now; if it fails again, the device needs the MediaTek boot-ROM route (mtkclient) to rewrite the preloader from $dir/boot0.img." ;;
		FAIL*) die "${r#FAIL }. Re-run '$0 --restore-tee'." ;;
		*) die "no answer from the device. Do not reboot: reconnect it and re-run '$0 --restore-tee', which checks what is on the device before writing." ;;
	esac
}

# Copy the recovery partition to the PC, write the new image, read it back.
write_recovery() {
	local serial dir part psize isize rh lh nh
	part="$BYNAME/recovery"
	psize=$(adb shell "blockdev --getsize64 $part" 2>/dev/null | tr -dc 0-9)
	isize=$(stat -c %s "$RECOVERY")
	[ -n "$psize" ] && [ "$isize" -le "$psize" ] \
		|| die "the image ($isize bytes) does not fit the recovery partition (${psize:-unknown} bytes); nothing was written."
	serial=$(adb get-serialno 2>/dev/null | tr -dc 'A-Za-z0-9._-')
	dir="$BACKUP_ROOT/${serial:-unknown}/recovery-$(date +%Y%m%d-%H%M%S)"
	while [ -e "$dir" ]; do dir="$dir+"; done
	mkdir -p "$dir" || die "cannot create the backup folder $dir"
	rh=$(adb shell "dd if=$part of=/tmp/xdrec.old bs=1M 2>/dev/null && sha256sum /tmp/xdrec.old" 2>/dev/null | awk '{print $1}')
	[ ${#rh} -eq 64 ] || die "could not read the recovery partition; nothing was written."
	adb pull /tmp/xdrec.old "$dir/recovery.img" >/dev/null 2>&1
	lh=$(sha256sum "$dir/recovery.img" 2>/dev/null | awk '{print $1}')
	[ "$rh" = "$lh" ] || die "the copy of the recovery partition did not arrive intact; nothing was written. Re-run."
	echo "$lh  recovery.img" > "$dir/SHA256SUMS"
	echo "current TWRP copied to $dir. Keep this folder."

	nh=$(sha256sum "$RECOVERY" | awk '{print $1}')
	adb push "$RECOVERY" /tmp/xdrec.new >/dev/null 2>&1
	[ "$(adb shell 'sha256sum /tmp/xdrec.new' 2>/dev/null | awk '{print $1}')" = "$nh" ] \
		|| die "the image did not arrive intact on the device; nothing was written. Re-run."
	adb shell "dd if=/tmp/xdrec.new of=$part bs=1M conv=fsync" >/dev/null 2>&1
	if [ "$(adb shell "dd if=$part bs=1M 2>/dev/null | head -c $isize | sha256sum" 2>/dev/null | awk '{print $1}')" != "$nh" ]; then
		adb shell "dd if=/tmp/xdrec.old of=$part bs=1M conv=fsync" >/dev/null 2>&1
		[ "$(adb shell "dd if=$part bs=1M 2>/dev/null | sha256sum" 2>/dev/null | awk '{print $1}')" = "$rh" ] \
			|| die "the new TWRP did not read back, and neither did the old one. Do not reboot: re-run '$0 --recovery $dir/recovery.img'."
		die "the new TWRP did not read back; the old one is back in place."
	fi
	adb shell 'rm -f /tmp/xdrec.old /tmp/xdrec.new' >/dev/null 2>&1
	echo "new TWRP written and read back."
	RECOVERY_BACKUP="$dir/recovery.img"
}

# Leave TWRP by a kernel reset: its own reboot can hang this device.
# $1 = recovery to ask LK for recovery next, anything else for the system.
reset_from_twrp() {
	local bcb="dd if=/dev/zero of=$BYNAME/para bs=2048 count=1 conv=notrunc"
	[ "$1" = recovery ] && bcb="$bcb; printf boot-recovery | dd of=$BYNAME/para bs=1 conv=notrunc; printf 'recovery\n' | dd of=$BYNAME/para bs=1 seek=64 conv=notrunc"
	adb shell "$bcb; sync; (sleep 1; echo b > /proc/sysrq-trigger) &" >/dev/null 2>&1
	sleep 5
}

if [ -n "$RECOVERY" ]; then
	step "Replacing TWRP"
	write_recovery
	step "Starting the new TWRP once"
	reset_from_twrp recovery
	if ! wait_recovery; then
		echo
		echo "The new TWRP did not come up. Start the device normally (hold power): Android"
		echo "is untouched. Then put the old TWRP back from a PC with SP Flash Tool, using"
		echo "$RECOVERY_BACKUP"
		exit 1
	fi
	echo "new TWRP is up."
	BYNAME=""
	for c in $BYNAME_CANDIDATES; do
		adb shell "[ -d $c ]" >/dev/null 2>&1 && { BYNAME="$c"; break; }
	done
	[ -n "$BYNAME" ] || die "the new TWRP shows no by-name block devices; it is not one for this device. Put the old one back: $0 --recovery $RECOVERY_BACKUP"
	if [ "$KEEP_ADB" -eq 1 ]; then
		adb shell "dd if=/dev/zero of=$BYNAME/para bs=2048 count=1 conv=notrunc" >/dev/null 2>&1
		echo; echo "Done. Device left in TWRP (--keep-adb)."
		exit 0
	fi
	reset_from_twrp system
	echo
	echo "Done. The old TWRP is kept in $RECOVERY_BACKUP"
	exit 0
fi

if [ "$RESTORE_TEE" -eq 1 ]; then
	step "Putting the stock TEE back"
	restore_tee
	echo "Done. The device is still in TWRP."
	exit 0
fi

if [ "$LAYOUT" -eq 1 ]; then
	step "Copying the boot chain to this PC (partition table, preloader, tee1, tee2)"
	backup_boot_chain
	step "Sending the package by ADB sideload (several minutes; do not unplug)"
	verdict=$(sideload_once)
	if [ "$verdict" = again ]; then
		step "The new partition table needs a fresh TWRP: rebooting to recovery, then a second pass"
		adb reboot recovery >/dev/null 2>&1
		sleep 10
		wait_recovery || die "device did not come back to TWRP. Boot it into recovery and re-run this script."
		verdict=$(sideload_once)
	fi
	case "$verdict" in
		done) ;;
		restore-done)
			step "Putting the stock TEE back if this device was switched"
			restore_tee
			echo
			echo "Done: the release-3 partition layout is back and the device is empty."
			echo "Now, without rebooting, install a release-3 zip:  $0 <release-3 zip>"
			exit 0 ;;
		*)
			adb shell 'grep -E "ERROR|Installation stopped|Nothing was written" /tmp/recovery.log | tail -5' 2>/dev/null
			die "the package reported a failure (above). Do not reboot to the system; re-run this script." ;;
	esac
	adb shell "dd if=/dev/zero of=$BYNAME/para bs=2048 count=1 conv=notrunc" >/dev/null 2>&1
	if [ "$KEEP_ADB" -eq 1 ]; then
		echo; echo "Done. Device left in TWRP (--keep-adb)."
		exit 0
	fi
	step "Rebooting into the system"
	reset_from_twrp system
	echo
	echo "Done. The first boot after this takes several minutes."
	exit 0
fi

# --- optional wipe -----------------------------------------------------------
if [ "$WIPE" -eq 1 ]; then
	step "Wiping /data and /cache"
	adb shell twrp wipe data  >/dev/null 2>&1
	adb shell twrp wipe cache >/dev/null 2>&1
fi

# --- push + verify -----------------------------------------------------------
# A freshly formatted /data (after a layout change) is not mounted yet.
adb shell 'mountpoint -q /data || mount /data' >/dev/null 2>&1
step "Pushing the release zip ($(du -h "$ZIP" | cut -f1))"
H1=$(md5sum "$ZIP" | awk '{print $1}')
OK=""
for i in 1 2 3; do
	adb push "$ZIP" /sdcard/xdplus-install.zip >/dev/null 2>&1
	H2=$(adb shell md5sum /sdcard/xdplus-install.zip 2>/dev/null | awk '{print $1}')
	[ "$H1" = "$H2" ] && { OK=1; break; }
	echo "  md5 mismatch (attempt $i/3), retrying..."
	sleep 5
done
[ -n "$OK" ] || die "zip failed to transfer intact after 3 attempts."
echo "md5 verified: $H1"

# --- install -----------------------------------------------------------------
step "Installing (this takes a few minutes — do not unplug)"
adb shell twrp install /sdcard/xdplus-install.zip 2>&1 | tee /dev/stderr | tail -1 \
	| grep -q 'script succeeded\|Done processing' || die "TWRP reported the install failed."
adb shell rm -f /sdcard/xdplus-install.zip >/dev/null 2>&1

# --- optional boot.img -------------------------------------------------------
if [ -n "$BOOTIMG" ]; then
	step "Writing boot.img (post-zip, so it wins)"
	adb push "$BOOTIMG" /tmp/boot.img >/dev/null 2>&1 || die "failed to push boot.img"
	adb shell "dd if=/tmp/boot.img of=$BYNAME/boot bs=1M conv=fsync" 2>&1 | tail -2
	adb shell "dd if=$BYNAME/boot bs=8 count=1 2>/dev/null" | grep -q 'ANDROID!' \
		|| die "boot partition does not read back as an Android image. DO NOT REBOOT — reflash boot before leaving TWRP."
	echo "boot.img written and verified."
fi

# --- clear BCB + reboot ------------------------------------------------------
# Without this the bootloader keeps finding the recovery command in `para` and
# loops back into TWRP instead of booting the system.
step "Clearing the boot control block"
adb shell "dd if=/dev/zero of=$BYNAME/para bs=2048 count=1 conv=notrunc" >/dev/null 2>&1

if [ "$KEEP_ADB" -eq 1 ]; then
	echo; echo "Done. Device left in TWRP (--keep-adb)."
	exit 0
fi

step "Rebooting into the system"
reset_from_twrp system
echo
echo "Done. First boot after a wipe takes ~1-2 minutes longer than usual."
echo "If it sits on the boot logo for more than 5 minutes, see docs/INSTALL.md"
echo "(Troubleshooting)."
