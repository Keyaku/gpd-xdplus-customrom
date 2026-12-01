#!/sbin/sh
# tee_switch_device.sh — the update-binary of a TEE switch zip, run by TWRP.
#
# Moves the device between the stock MediaTek TEE (MTEE) and TF-A + OP-TEE.
# It never ships a MediaTek binary: the preloader is patched in place (three
# small regions) and tee1 is built from the device's own tee2, the untouched
# stock mirror the preloader falls back to. Every input and every result is
# checked against a hash fixed when the zip was built; anything unknown aborts
# before the first write.
#
# Write order: vendor (if in the payload), tee1, preloader. Each is read back
# after the write; a mismatch puts the previous content back and aborts.
#
# Usage (from TWRP): update-binary <api> <outfd> <zip>
# Test hook: XDTEE_ROOT=<dir> runs against image files in <dir> instead of
# block devices (boot0, tee1, tee2, vendor), with no battery or device checks.
#
# Inside the release-4 installer: XDTEE_PAYLOAD=<dir> takes the tee/ payload
# from a directory, XDTEE_TEE1/XDTEE_TEE2 name the partitions, XDTEE_CHECK=1
# stops after every check (nothing written), XDTEE_BACKUP_DIR sets the backup
# folder and XDTEE_INSTALLER=1 drops the Format Data advice. A payload without
# vendor.img (VENDOR_SHA empty) leaves vendor alone.
#
# Strict boot: with XDTEE_STRICT=1, or the file /tmp/xdplus-strict-boot present
# (install.sh --strict-boot creates it), the payload's second BL31 is installed
# instead: the device then starts only boot images signed with the project key.
# A payload without that variant refuses. XDTEE_STRICT=0 ignores the file.

OUTFD=$2
ZIP=$3
W=/tmp/xdtee

say() {
	if [ -n "$OUTFD" ] && [ -e "/proc/self/fd/$OUTFD" ]; then
		echo "ui_print $*" >&"$OUTFD"
		echo "ui_print" >&"$OUTFD"
	else
		echo "$*"
	fi
}
die() {
	say "ABORT: $*"
	exit 1
}
sha() { sha256sum "$1" | cut -d' ' -f1; }

rm -rf "$W"
mkdir -p "$W"
if [ -n "$XDTEE_PAYLOAD" ]; then
	cp -r "$XDTEE_PAYLOAD" "$W/tee" || die "no payload"
elif [ -n "$ZIP" ]; then
	unzip -o -q "$ZIP" 'tee/*' -d "$W" || die "cannot unpack the zip"
else
	cp -r "$(dirname "$0")/tee" "$W/" || die "no payload"
fi
. "$W/tee/tee.conf"
if [ -z "$XDTEE_STRICT" ] && [ -e "${XDTEE_STRICT_MARK:-/tmp/xdplus-strict-boot}" ]; then
	XDTEE_STRICT=1
fi

if [ -n "$XDTEE_ROOT" ]; then
	BOOT0=$XDTEE_ROOT/boot0
	TEE1=$XDTEE_ROOT/tee1
	TEE2=$XDTEE_ROOT/tee2
	VENDOR=$XDTEE_ROOT/vendor
	FORCE_RO=$XDTEE_ROOT/force_ro
else
	BN=/dev/block/platform/mtk-msdc.0/11230000.MSDC0/by-name
	[ -d "$BN" ] || BN=/dev/block/platform/soc/11230000.mmc/by-name
	BOOT0=/dev/block/mmcblk0boot0
	TEE1=${XDTEE_TEE1:-$BN/tee1}
	TEE2=${XDTEE_TEE2:-$BN/tee2}
	VENDOR=$BN/vendor
	FORCE_RO=/sys/block/mmcblk0boot0/force_ro
	dev=$(getprop ro.product.device)
	[ "$dev" = xdplus ] || die "this zip is for the GPD XD+ (xdplus), not '$dev'"
	cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)
	st=$(cat /sys/class/power_supply/battery/status 2>/dev/null)
	[ "${cap:-0}" -ge 50 ] || [ "$st" = Charging ] || [ "$st" = Full ] ||
		die "charge to 50 % or plug in a charger first (battery ${cap:-?} %, $st)"
fi

if [ "$XDTEE_STRICT" = 1 ]; then
	[ -n "$BL31_STRICT_SHA" ] && [ -n "$TEE1_RESULT_STRICT_SHA" ] ||
		die "strict boot was asked for, but this package does not carry it"
	say "TEE switch to $TARGET, strict boot: only signed boot images will start"
else
	say "TEE switch to $TARGET"
fi

# --- what is on the device now ---------------------------------------------
dd if="$BOOT0" of="$W/pl.cur" bs="$PL_SIZE" count=1 2>/dev/null
pl=$(sha "$W/pl.cur")
case "$pl" in
	"$PL_FROM_SHA") say "preloader is stock; this switch will patch it";;
	"$PL_TO_SHA")   say "preloader is already patched; re-verifying the rest";;
	*) die "unknown preloader (sha ${pl:0:16}); refusing to touch an unexpected device";;
esac

dd if="$TEE2" of="$W/tee2.cur" bs=1048576 count=$((TEE_SIZE / 1048576)) 2>/dev/null
[ "$(sha "$W/tee2.cur")" = "$TEE2_SHA" ] ||
	die "tee2 mirror is not the stock image this zip was built against"

# The shipped bodies must be the ones the hashes below were computed from.
[ "$(sha "$W/tee/bl31.bin")" = "$BL31_SHA" ] || die "payload bl31.bin is corrupt"
[ "$(sha "$W/tee/optee.bin")" = "$OPTEE_SHA" ] || die "payload optee.bin is corrupt"
if [ "$XDTEE_STRICT" = 1 ]; then
	[ "$(sha "$W/tee/bl31-strict.bin")" = "$BL31_STRICT_SHA" ] || die "payload bl31-strict.bin is corrupt"
	# From here on the strict BL31 is the body, and its tee1 the expected result.
	cp "$W/tee/bl31-strict.bin" "$W/tee/bl31.bin"
	TEE1_RESULT_SHA=$TEE1_RESULT_STRICT_SHA
fi
if [ -n "$VENDOR_SHA" ]; then
	[ "$(sha "$W/tee/vendor.img")" = "$VENDOR_SHA" ] || die "payload vendor.img is corrupt"
	VSZ=$(stat -c %s "$W/tee/vendor.img")
fi

# --- back up the irreplaceable partitions (real device only) ----------------
if [ -z "$XDTEE_CHECK" ] && { [ -z "$XDTEE_ROOT" ] || [ -n "$XDTEE_BACKUP_DIR" ]; }; then
	BK=$XDTEE_BACKUP_DIR
	[ -n "$BK" ] || for d in /external_sd /sdcard /data/media/0; do
		[ -d "$d" ] && { BK="$d/xdplus-tee-backup-$(date +%Y%m%d-%H%M%S)"; break; }
	done
	[ -n "$BK" ] || die "no place to store the backup (no microSD or /data); refusing"
	mkdir -p "$BK" || die "cannot create backup dir $BK"
	say "backing up boot0, tee1, tee2${VENDOR_SHA:+ and vendor} to $BK"
	cp "$W/pl.cur" "$BK/boot0.img"
	dd if="$TEE1" of="$BK/tee1.img" bs=1048576 count=$((TEE_SIZE / 1048576)) 2>/dev/null
	cp "$W/tee2.cur" "$BK/tee2.img"
	[ -z "$VENDOR_SHA" ] || dd if="$VENDOR" of="$BK/vendor-before.img" bs=1 count="$VSZ" 2>/dev/null
	sync
	say "backup done; keep that folder until the switch is confirmed good"
fi

# --- assemble the new tee1 from the device's own tee2 + our bodies ----------
cp "$W/tee2.cur" "$W/tee1.new"
set -- $TEE_BODIES
while [ $# -ge 3 ]; do
	dd if="$W/tee/$1" of="$W/tee1.new" bs="$2" seek="$3" conv=notrunc 2>/dev/null
	shift 3
done
set -- $TEE_PATCHES
while [ $# -ge 3 ]; do
	dd if="$W/tee/$1" of="$W/tee1.new" bs="$2" seek="$3" conv=notrunc 2>/dev/null
	shift 3
done
[ "$(sha "$W/tee1.new")" = "$TEE1_RESULT_SHA" ] ||
	die "assembled tee1 does not match the expected image; not writing anything"

# --- build the patched preloader from the device's own boot0 ----------------
cp "$W/pl.cur" "$W/pl.new"
set -- $PL_PATCHES
while [ $# -ge 3 ]; do
	dd if="$W/tee/$1" of="$W/pl.new" bs="$2" seek="$3" conv=notrunc 2>/dev/null
	shift 3
done
[ "$(sha "$W/pl.new")" = "$PL_TO_SHA" ] ||
	die "patched preloader does not match the expected image; not writing anything"
if [ -n "$XDTEE_CHECK" ]; then
	say "TEE switch checks passed; nothing written"
	exit 0
fi

# --- write: vendor, then tee1, then preloader last --------------------------
# Order matters: the preloader is the point of no return. vendor and tee1 are
# verified and rolled back on failure while the still-stock preloader can boot;
# only once both are good do we touch boot0.
restore() { # src dev — put the old content back, best effort
	say "restoring $2"
	dd if="$1" of="$2" bs=1048576 conv=notrunc 2>/dev/null
	sync
}

if [ -n "$VENDOR_SHA" ]; then
	say "writing vendor"
	dd if="$W/tee/vendor.img" of="$VENDOR" bs=1048576 conv=notrunc 2>/dev/null; sync
	dd if="$VENDOR" of="$W/vendor.rb" bs=1 count="$VSZ" 2>/dev/null
	if [ "$(sha "$W/vendor.rb")" != "$VENDOR_SHA" ]; then
		[ -n "${BK:-}" ] && restore "$BK/vendor-before.img" "$VENDOR"
		die "vendor read-back mismatch; restored and aborted"
	fi
fi

say "writing tee1"
dd if="$W/tee1.new" of="$TEE1" bs=1048576 conv=notrunc 2>/dev/null; sync
dd if="$TEE1" of="$W/tee1.rb" bs=1048576 count=$((TEE_SIZE / 1048576)) 2>/dev/null
if [ "$(sha "$W/tee1.rb")" != "$TEE1_RESULT_SHA" ]; then
	restore "$W/tee2.cur" "$TEE1"
	die "tee1 read-back mismatch; restored and aborted"
fi

say "writing preloader (do not remove power)"
echo 0 > "$FORCE_RO" 2>/dev/null || true
dd if="$W/pl.new" of="$BOOT0" bs="$PL_SIZE" count=1 conv=notrunc 2>/dev/null; sync
dd if="$BOOT0" of="$W/pl.rb" bs="$PL_SIZE" count=1 2>/dev/null
pl_ok=$([ "$(sha "$W/pl.rb")" = "$PL_TO_SHA" ] && echo 1 || echo 0)
if [ "$pl_ok" != 1 ]; then
	dd if="$W/pl.cur" of="$BOOT0" bs="$PL_SIZE" count=1 conv=notrunc 2>/dev/null; sync
fi
echo 1 > "$FORCE_RO" 2>/dev/null || true
[ "$pl_ok" = 1 ] || die "preloader read-back mismatch; restored the original and aborted"

say "TEE switch to $TARGET complete."
[ "$XDTEE_STRICT" != 1 ] || say "Strict boot is on: an unsigned or modified boot image will not start."
[ -n "$XDTEE_INSTALLER" ] ||
	say "Now use TWRP's Wipe -> Format Data: the TEE changed and the old encryption keys are gone."
exit 0