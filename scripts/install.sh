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
#
# A partition-layout package (the release-4 installer, or the way back to the
# release-3 layout) is sent by ADB sideload instead: it erases internal storage,
# so it must not live there. Such a package erases the device whatever --wipe
# says, and --boot does not apply to it. Before sending one, the script copies
# the boot chain (partition table, preloader, tee1, tee2) to this PC, under
# --backup-dir (default ./xdplus-backup/<serial>/<time>); without that copy
# there is no way back to the stock TEE, so a failed copy stops the install.
#
# This script does NOT flash TWRP and cannot install onto a stock device that has
# no TWRP. See docs/INSTALL.md for how to get TWRP on via SP Flash Tool first.
set -uo pipefail

BACKUP_ROOT=./xdplus-backup
BOOTIMG=""; WIPE=0; ASSUME_YES=0; KEEP_ADB=0; ZIP=""
while [ $# -gt 0 ]; do
	case "$1" in
		--boot)     BOOTIMG="$2"; shift 2;;
		--wipe)     WIPE=1; shift;;
		--keep-adb) KEEP_ADB=1; shift;;
		--backup-dir) BACKUP_ROOT="$2"; shift 2;;
		-y|--yes)   ASSUME_YES=1; shift;;
		-h|--help)  sed -n '2,30p' "$0"; exit 0;;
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

# --- route to recovery -------------------------------------------------------
step "Routing device to TWRP recovery"
if ! adb devices | grep -q 'recovery$'; then
	if adb devices | grep -q 'device$'; then
		echo "device is booted; rebooting to bootloader..."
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
			"tee1 $BYNAME/tee1 -" "tee2 $BYNAME/tee2 -"; do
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
	adb shell twrp reboot system >/dev/null 2>&1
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
adb shell twrp reboot system >/dev/null 2>&1
echo
echo "Done. First boot after a wipe takes ~1-2 minutes longer than usual."
echo "If it sits on the boot logo for more than 5 minutes, see docs/INSTALL.md"
echo "(Troubleshooting)."
