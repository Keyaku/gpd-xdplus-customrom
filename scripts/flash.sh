#!/bin/bash
# Route to recovery, push current zip (md5-verified, ≤3 retries), TWRP install,
# clear BCB (para), reboot to system. Does NOT rebuild. Returns 0 on flash OK.
# The zip's boot.img is stock, so a flash ALWAYS drops Magisk -- this re-patches
# it and writes it back in the same recovery trip. XDNOMAGISK=1 to skip.
source "$(dirname "$0")/env.sh"

# The zip carries a boot.img, so a flash replaces the running kernel — and the
# MT8176 LK is unforgiving about the device tree blob appended to it. Refuse to
# flash a kernel whose DTB does not match the shipped one. XDDTB_FORCE=1 when you
# are deliberately testing a changed DTB.
if ! DTB=$(xddtb_check); then
	echo "$DTB"
	[ "${XDDTB_FORCE:-0}" = "1" ] || { echo "FLASH-ABORT: DTB differs from shipped (XDDTB_FORCE=1 to override)"; exit 4; }
	echo "FLASH: DTB mismatch overridden by XDDTB_FORCE"
else
	echo "$DTB"
fi

# Magisk-patch the boot.img BEFORE leaving Android: boot_patch.sh needs
# /system/bin/sh and /data/local/tmp, neither of which TWRP gives us.
PATCHED=""
if [ "${XDNOMAGISK:-0}" != "1" ]; then
	PATCHED="$XDSTATE/magisk-boot.img"
	if ! "$(dirname "$0")/magisk_patch.sh" "$XDOUT/boot.img" "$PATCHED"; then
		echo "FLASH-ABORT: Magisk patch failed (XDNOMAGISK=1 to flash without root)"
		exit 5
	fi
fi

# Route to recovery: system -> bootloader -> fastboot oem reboot-recovery.
if ! adb devices | grep -q 'recovery$'; then
	adb reboot bootloader 2>/dev/null
	for _ in $(seq 1 40); do fastboot devices 2>/dev/null | grep -q fastboot && break; sleep 3; done
	# ⚠️ Bounded, because this command succeeds by making the device disappear.
	# The device leaves the fastboot bus for recovery and the client then waits
	# forever for a reply that can never arrive -- observed hanging 7 minutes with
	# the device sitting happily in TWRP and nothing on its screen, which reads
	# exactly like a dead flash. A timeout here is not a failure path: the only
	# way to know it worked is the recovery-state loop below, so treat the hang
	# and the clean return identically and let that loop be the judge.
	timeout 20 fastboot oem reboot-recovery >/dev/null 2>&1
fi
for _ in $(seq 1 40); do adb devices | grep -q 'recovery$' && break; sleep 5; done
adb devices | grep -q 'recovery$' || { echo "FLASH-FAIL: no recovery"; exit 2; }

H1=$(md5sum "$XDZIP" | awk '{print $1}')
OK=""
for i in 1 2 3; do
	adb push "$XDZIP" /tmp/auto.zip >/dev/null 2>&1
	H2=$(adb shell md5sum /tmp/auto.zip 2>/dev/null | awk '{print $1}')
	[ "$H1" = "$H2" ] && { OK=1; break; }
	sleep 5
done
[ -n "$OK" ] || { echo "FLASH-FAIL: md5 mismatch after 3 tries"; exit 2; }

adb shell twrp install /tmp/auto.zip 2>&1 | tail -1 | grep -q 'script succeeded\|Done processing' \
	|| { echo "FLASH-FAIL: twrp install"; exit 2; }
# Clear BCB (the `para` partition) so LK doesn't loop straight back into recovery,
# then boot. Note the by-name path differs under the TWRP kernel from the one the
# running system uses, so try both.
# Overwrite the zip's stock boot with the Magisk-patched one, in this same
# recovery trip. Read back exactly as many bytes as the image has -- a fixed-size
# read hashes trailing partition garbage and always mismatches.
if [ -n "$PATCHED" ]; then
	adb push "$PATCHED" /tmp/mgk.img >/dev/null 2>&1 || { echo "FLASH-FAIL: push patched boot"; exit 2; }
	adb shell "dd if=/tmp/mgk.img of=$XDBYNAME_TWRP/boot bs=1M conv=notrunc" >/dev/null 2>&1
	PSZ=$(stat -c%s "$PATCHED"); PM=$(md5sum "$PATCHED" | awk '{print $1}')
	GOT=$(adb shell "dd if=$XDBYNAME_TWRP/boot bs=$PSZ count=1 2>/dev/null | md5sum" | awk '{print $1}')
	[ "$PM" = "$GOT" ] || { echo "FLASH-FAIL: patched boot verify ($PM != $GOT)"; exit 2; }
	echo "FLASH: Magisk boot written + verified"
fi

adb shell "for BN in $XDBYNAME_TWRP $XDBYNAME; do dd if=/dev/zero of=\$BN/para bs=2048 count=1 conv=notrunc 2>/dev/null && break; done; twrp reboot system" >/dev/null 2>&1
echo "FLASH-OK $(date -Iseconds)"
exit 0
