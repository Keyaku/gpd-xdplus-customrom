#!/bin/bash
# Magisk-patch a boot.img headlessly, reproducing exactly what the Magisk app's
# "Install Directly" produces. Verified byte-identical against an app-patched
# image; the two KEEP* values below are what makes it match, and they are not
# the script's defaults.
# Usage: magisk_patch.sh <stock-boot.img> <out-patched.img>
#
# Patching runs ON THE DEVICE: magiskboot/magiskinit are arm64 Android binaries
# and there is no host build. Needs the device booted into Android (it stages in
# /data/local/tmp), not recovery. Does not need root.
set -u
source "$(dirname "$0")/env.sh"

IN="${1:?usage: magisk_patch.sh <stock-boot.img> <out-patched.img>}"
OUT="${2:?usage: magisk_patch.sh <stock-boot.img> <out-patched.img>}"
STAGE=/data/local/tmp/magisk_patch

die() { echo "MAGISK-PATCH-ABORT: $*"; exit 3; }
[ -f "$IN" ] || die "no input image $IN"
[ -n "${MAGISK_APK:-}" ] || die "MAGISK_APK unset (set it in xdplus.env)"
[ -f "$MAGISK_APK" ] || die "no apk at $MAGISK_APK"
adb devices | grep -q 'device$' || die "device not in Android (recovery cannot run boot_patch.sh)"

# Stage the patcher out of the APK. boot_patch.sh requires every one of these in
# ONE directory, and Android ships the executables as lib*.so so the installer
# extracts them -- they are plain arm64 binaries, the name is the only lie.
HOSTSTAGE=$(mktemp -d) || die "mktemp"
trap 'rm -rf "$HOSTSTAGE"' EXIT
unzip -o -q "$MAGISK_APK" 'assets/*' 'lib/arm64-v8a/*' -d "$HOSTSTAGE" || die "unzip apk"
(
	cd "$HOSTSTAGE" || exit 1
	mv assets/boot_patch.sh assets/util_functions.sh assets/stub.apk . || exit 1
	mv assets/chromeos . 2>/dev/null
	mv lib/arm64-v8a/libmagiskboot.so magiskboot || exit 1
	mv lib/arm64-v8a/libmagiskinit.so magiskinit || exit 1
	mv lib/arm64-v8a/libmagisk.so      magisk     || exit 1
	mv lib/arm64-v8a/libinit-ld.so     init-ld    || exit 1
	rm -rf assets lib
) || die "apk layout unexpected -- did the Magisk version change?"

adb shell "rm -rf $STAGE; mkdir -p $STAGE" >/dev/null 2>&1
adb push -q "$HOSTSTAGE/." "$STAGE/" >/dev/null 2>&1 || die "push patcher"
adb push -q "$IN" "$STAGE/stock.img" >/dev/null 2>&1 || die "push image"
adb shell "cd $STAGE && chmod 755 magiskboot magiskinit magisk init-ld boot_patch.sh" >/dev/null 2>&1

# KEEPVERITY/KEEPFORCEENCRYPT default to false when the app is not driving this,
# which silently produces a DIFFERENT image than the app does. /data here is FBE,
# so both must stay true or the patched boot fights the encryption.
adb shell "cd $STAGE && KEEPVERITY=true KEEPFORCEENCRYPT=true sh boot_patch.sh stock.img" >/dev/null 2>&1
adb shell "[ -f $STAGE/new-boot.img ]" || die "boot_patch.sh produced nothing"

# Prove the output is actually patched before handing it to a flasher. The
# extracted .magisk config keeps its cpio mode 0000, hence the chmod: without it
# this reads only under adb root and silently fails as shell.
CFG=$(adb shell "cd $STAGE && rm -rf v && mkdir v && cd v && ../magiskboot unpack ../new-boot.img >/dev/null 2>&1 && ../magiskboot cpio ramdisk.cpio 'extract .backup/.magisk cfg' >/dev/null 2>&1 && chmod 644 cfg && cat cfg" 2>/dev/null | tr -d '\r')
echo "$CFG" | grep -q '^KEEPVERITY=true'      || die "output not patched as expected: $CFG"
echo "$CFG" | grep -q '^KEEPFORCEENCRYPT=true' || die "output not patched as expected: $CFG"

adb pull -q "$STAGE/new-boot.img" "$OUT" >/dev/null 2>&1 || die "pull result"
adb shell "rm -rf $STAGE" >/dev/null 2>&1
echo "MAGISK-PATCH-OK $(md5sum "$OUT" | awk '{print $1}')  $OUT"
echo "$CFG" | grep '^SHA1=' | sed 's/^/MAGISK-PATCH-SRC /'
exit 0
