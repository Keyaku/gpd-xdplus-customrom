#!/bin/bash
# Build the TWRP-flashable package that moves a device onto the A/B layout.
#
# A device on a full-zip release (plain system partition, or the retrofit
# super) cannot reach the Virtual A/B layout through an OTA: the system
# partition needs new launch-style LP metadata holding system_a/system_b, and
# boot, vendor and /metadata change with it. This zip writes all of that from
# recovery; every update after it is an A/B payload.
#
# It writes:
#   system    <- super image: the build's logical images as the _a slot, empty _b
#   vendor    <- VIMG (writing vendor turns on file-based encryption)
#   boot      <- the build's boot.img
#   metadata  <- a fresh ext4 filesystem, for the update snapshots
#   para      <- the A/B slot records cleared (2 KiB and 32 KiB); LK's ENV_v1
#                at 128 KiB and the recovery message at 0 are left alone
# /data is not touched.
#
# Usage: migrate_ab.sh --vendor-img VIMG [--target-files DIR] [--out OUT.zip]
#   defaults: the newest target-files directory in $XDOUT,
#             out = <build>-AB-MIGRATE.zip in $XDOUT
# env.sh probes adb and may return non-zero with the device away.
source "$(dirname "$0")/env.sh"
set -euo pipefail

TF=""; VIMG=""; OUT=""
while [ $# -gt 0 ]; do
	case "$1" in
		--target-files) TF="$2"; shift 2;;
		--vendor-img)   VIMG="$2"; shift 2;;
		--out)          OUT="$2"; shift 2;;
		*) echo "unknown arg: $1" >&2; exit 2;;
	esac
done

[ -n "$TF" ] || TF=$(ls -td "$XDOUT"/obj/PACKAGING/target_files_intermediates/*/ 2>/dev/null | head -1)
TF=${TF%/}
[ -d "$TF" ] || { echo "ERROR: target-files directory not found: $TF" >&2; exit 2; }
[ -f "$VIMG" ] || { echo "ERROR: vendor image not found: $VIMG" >&2; exit 2; }
build=$(basename "$TF" | sed 's/.*target_files-//')
[ -n "$OUT" ] || OUT="$XDOUT/lineage_xdplus-${build}-AB-MIGRATE.zip"

HOSTBIN="$XDROOT/out/host/linux-x86/bin"
SIGNAPK="$XDROOT/out/host/linux-x86/framework/signapk.jar"
CONSCRYPT="$XDROOT/out/host/linux-x86/lib64"
UPDATER="$XDOUT/obj/EXECUTABLES/updater_intermediates/updater"
PK8="$XDDEV/keys/releasekey.pk8"
PEM="$XDDEV/keys/releasekey.x509.pem"
for f in "$HOSTBIN/lpmake" "$HOSTBIN/simg2img" "$SIGNAPK" "$UPDATER" "$PK8" "$PEM" \
		"$TF/IMAGES/system.img" "$TF/IMAGES/boot.img" "$TF/META/misc_info.txt"; do
	[ -f "$f" ] || { echo "ERROR: missing: $f" >&2; exit 2; }
done

# The super geometry comes from the build that made system.img.
mi() { sed -n "s/^$1=//p" "$TF/META/misc_info.txt"; }
[ "$(mi virtual_ab)" = true ] || { echo "ERROR: not a Virtual A/B build" >&2; exit 3; }
SUPER_SIZE=$(mi super_partition_size)
GROUP=$(mi super_partition_groups)
GROUP_SIZE=$(mi "super_${GROUP}_group_size")
[ -n "$SUPER_SIZE" ] && [ -n "$GROUP" ] && [ -n "$GROUP_SIZE" ] ||
	{ echo "ERROR: super geometry missing from misc_info.txt" >&2; exit 3; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PARTS=$(mi "super_${GROUP}_partition_list")
[ -n "$PARTS" ] || PARTS=system
echo "super: $SUPER_SIZE bytes, group $GROUP of $GROUP_SIZE: $PARTS"
LPARGS=()
for p in $PARTS; do
	[ -f "$TF/IMAGES/$p.img" ] || { echo "ERROR: missing: $TF/IMAGES/$p.img" >&2; exit 2; }
	"$HOSTBIN/simg2img" "$TF/IMAGES/$p.img" "$WORK/$p.raw" 2>/dev/null ||
		cp "$TF/IMAGES/$p.img" "$WORK/$p.raw"
	LPARGS+=(--partition "${p}_a:readonly:$(stat -c %s "$WORK/$p.raw"):${GROUP}_a"
		--partition "${p}_b:readonly:0:${GROUP}_b" --image "${p}_a=$WORK/$p.raw")
done
"$HOSTBIN/lpmake" --metadata-size 65536 --metadata-slots 3 --virtual-ab \
	--device "super:$SUPER_SIZE" --super-name super \
	--group "${GROUP}_a:$GROUP_SIZE" --group "${GROUP}_b:$GROUP_SIZE" \
	"${LPARGS[@]}" --force-full-image \
	--output "$WORK/super.img" >/dev/null 2>&1 ||
	{ echo "ERROR: lpmake failed" >&2; exit 4; }
rm -f "$WORK"/*.raw
cp "$TF/IMAGES/boot.img" "$WORK/boot.img"
cp "$VIMG" "$WORK/vendor.img"

# TWRP resolves this by-name form through its own symlink, like every zip here.
BN=/dev/block/platform/mtk-msdc.0/11230000.MSDC0/by-name
mkdir -p "$WORK/META-INF/com/google/android"
cp "$UPDATER" "$WORK/META-INF/com/google/android/update-binary"
cat > "$WORK/META-INF/com/google/android/updater-script" <<EOF
assert(getprop("ro.product.device") == "xdplus" || getprop("ro.build.product") == "xdplus" || abort("E3004: This package is for device: xdplus; this device is " + getprop("ro.product.device") + "."););
ui_print("Moving to the A/B layout (build $build)");
ui_print("Writing system (A/B super)...");
package_extract_file("super.img", "$BN/system");
ui_print("Writing vendor...");
package_extract_file("vendor.img", "$BN/vendor");
ui_print("Writing boot...");
package_extract_file("boot.img", "$BN/boot");
ui_print("Formatting metadata...");
run_program("/system/bin/mke2fs", "-F", "-t", "ext4", "-L", "metadata", "$BN/metadata") == 0 || abort("E3005: could not format metadata.");
ui_print("Clearing the slot records...");
run_program("/system/bin/dd", "if=/dev/zero", "of=$BN/para", "bs=2048", "seek=1", "count=1", "conv=notrunc") == 0 || abort("E3006: could not clear the slot record.");
run_program("/system/bin/dd", "if=/dev/zero", "of=$BN/para", "bs=2048", "seek=16", "count=1", "conv=notrunc") == 0 || abort("E3006: could not clear the snapshot record.");
ui_print("Done. The first boot takes longer than usual.");
EOF

# What ota_publish.sh and the Updater read: build, variant and date.
bp() { sed -n "s/^$1=//p" "$TF/SYSTEM/build.prop" | head -1; }
mkdir -p "$WORK/META-INF/com/android"
cat > "$WORK/META-INF/com/android/metadata" <<EOF
ota-type=BLOCK
post-build=$(bp ro.system.build.fingerprint)
post-build-incremental=$(bp ro.build.version.incremental)
post-timestamp=$(bp ro.build.date.utc)
pre-device=xdplus
EOF

echo "packing (deflate; the super image is mostly empty)..."
( cd "$WORK" && zip -q -r unsigned.zip META-INF super.img vendor.img boot.img )
echo "signing (releasekey, whole-file)..."
LD_LIBRARY_PATH="$CONSCRYPT" java -Djava.library.path="$CONSCRYPT" \
	-jar "$SIGNAPK" -w "$PEM" "$PK8" "$WORK/unsigned.zip" "$OUT"
unzip -l "$OUT" | grep -q super.img || { echo "ERROR: super.img missing from output" >&2; exit 4; }
echo "OUT: $OUT ($(stat -c %s "$OUT") bytes, sha256 $(sha256sum "$OUT" | cut -c1-16)...)"
