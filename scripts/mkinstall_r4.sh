#!/bin/bash
# Build the release-4 installer: one TWRP zip that moves an XD+ from the
# release-3 layout (system, vendor, cache) to one super partition and installs
# a build onto it. It erases the device; see r4install/update-binary.
#
# Contents: super.img (sparse, every logical partition as slot _a, empty _b),
# boot.img, logo.bin, gpt_layout.sh, SHA256SUMS, and the shell update-binary
# with the super size and build number filled in. No member may reach 4 GiB:
# TWRP's unzip has no Zip64.
#
# Usage: mkinstall_r4.sh --target-files ZIP|DIR --logo LOGO.bin
#            --tee-zip TEE_SWITCH.zip | --no-tee
#            [--boot BOOT.img] [--out OUT.zip] [--unsigned]
#   --boot defaults to the target-files' own boot.img; with XDVB_SIGN set to
#   the boot signer, an unsigned boot.img is refused.
#   --tee-zip: a TEE switch zip built without vendor; its payload and switch
#   script go in tee/, and the installer moves the device to OP-TEE (the
#   build's vendor has no MTEE client). --no-tee: units already switched.
#   Host tools: XD_HOST_BIN (lpmake, simg2img), else $XDROOT/out/host.
source "$(dirname "$0")/env.sh" >/dev/null 2>&1
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)

TF= LOGO= BOOT= OUT= SIGN=1 TEEZIP= NOTEE=
while [ $# -gt 0 ]; do
	case "$1" in
		--target-files) TF=$2; shift 2 ;;
		--logo) LOGO=$2; shift 2 ;;
		--boot) BOOT=$2; shift 2 ;;
		--out) OUT=$2; shift 2 ;;
		--unsigned) SIGN=; shift ;;
		--tee-zip) TEEZIP=$2; shift 2 ;;
		--no-tee) NOTEE=1; shift ;;
		*) echo "unknown arg: $1" >&2; exit 2 ;;
	esac
done
[ -e "$TF" ] && [ -f "$LOGO" ] || { sed -n '12,21p' "$0"; exit 2; }
[ -n "$TEEZIP$NOTEE" ] || { echo "ERROR: pass --tee-zip or --no-tee" >&2; exit 2; }
[ -z "$TEEZIP" ] || [ -z "$NOTEE" ] || { echo "ERROR: --tee-zip and --no-tee" >&2; exit 2; }
H=${XD_HOST_BIN:-${XDROOT:-}/out/host/linux-x86/bin}
for t in lpmake simg2img; do [ -x "$H/$t" ] || { echo "ERROR: $H/$t missing (set XD_HOST_BIN)" >&2; exit 2; }; done

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/tf" "$W/pkg/META-INF/com/google/android"
if [ -d "$TF" ]; then
	cp -r "$TF/META" "$TF/IMAGES" "$W/tf/"
	mkdir -p "$W/tf/SYSTEM"; cp "$TF/SYSTEM/build.prop" "$W/tf/SYSTEM/"
else
	unzip -q "$TF" 'META/*' 'IMAGES/*' SYSTEM/build.prop -d "$W/tf"
fi
TF=$W/tf
mi() { sed -n "s/^$1=//p" "$TF/META/misc_info.txt"; }
[ "$(mi virtual_ab)" = true ] || { echo "ERROR: not a Virtual A/B build" >&2; exit 3; }
SS=$(mi super_partition_size) G=$(mi super_partition_groups)
GS=$(mi "super_${G}_group_size")
# The build's date stamp, as in the OTA file names.
UTC=$(sed -n 's/^ro.build.date.utc=//p' "$TF/SYSTEM/build.prop" | head -1)
[[ $UTC =~ ^[0-9]+$ ]] || { echo "ERROR: no ro.build.date.utc in SYSTEM/build.prop" >&2; exit 3; }
BUILD=$(date -d "@$UTC" +%Y%m%d%H%M)

LP=()
for p in $(mi "super_${G}_partition_list"); do
	"$H/simg2img" "$TF/IMAGES/$p.img" "$W/$p.raw" 2>/dev/null || cp "$TF/IMAGES/$p.img" "$W/$p.raw"
	LP+=(--partition "${p}_a:readonly:$(stat -c %s "$W/$p.raw"):${G}_a"
		--partition "${p}_b:readonly:0:${G}_b" --image "${p}_a=$W/$p.raw")
done
"$H/lpmake" --metadata-size 65536 --metadata-slots 3 --virtual-ab --device "super:$SS" \
	--super-name super --group "${G}_a:$GS" --group "${G}_b:$GS" "${LP[@]}" \
	--sparse --output "$W/pkg/super.img" >/dev/null
rm -f "$W"/*.raw

cp "${BOOT:-$TF/IMAGES/boot.img}" "$W/pkg/boot.img"
if [ -n "${XDVB_SIGN:-}" ] && [ "$(python3 "$XDVB_SIGN" mode --in "$W/pkg/boot.img")" = unsigned ]; then
	echo "ERROR: boot.img is unsigned; an enforcing tee1 would refuse it" >&2; exit 3
fi
cp "$LOGO" "$W/pkg/logo.bin"
cp "$HERE/gpt_layout.sh" "$W/pkg/"
MEMBERS="super.img boot.img logo.bin gpt_layout.sh"
if [ -n "$TEEZIP" ]; then
	unzip -q "$TEEZIP" 'tee/*' -d "$W/pkg" || { echo "ERROR: no tee/ payload in $TEEZIP" >&2; exit 3; }
	grep -q '^TARGET=optee$' "$W/pkg/tee/tee.conf" || { echo "ERROR: not an OP-TEE switch payload" >&2; exit 3; }
	grep -q '^VENDOR_SHA=$' "$W/pkg/tee/tee.conf" || { echo "ERROR: the TEE payload carries a vendor image; build it with --no-vendor" >&2; exit 3; }
	cp "$HERE/tee_switch_device.sh" "$W/pkg/tee/switch.sh"
	MEMBERS="$MEMBERS $(cd "$W/pkg" && find tee -type f | sort | tr '\n' ' ')"
fi
for f in "$W"/pkg/*; do
	[ "$(stat -c %s "$f")" -lt 4294967296 ] || { echo "ERROR: $(basename "$f") reaches 4 GiB" >&2; exit 3; }
done
(cd "$W/pkg" && sha256sum $MEMBERS > SHA256SUMS)
sed -e "s/@SUPER_BYTES@/$SS/" -e "s/@BUILD@/$BUILD/" "$HERE/r4install/update-binary" \
	> "$W/pkg/META-INF/com/google/android/update-binary"
echo "# shell installer: see update-binary" > "$W/pkg/META-INF/com/google/android/updater-script"

OUT=${OUT:-$PWD/xdplus-release4-install-$BUILD.zip}
(cd "$W/pkg" && zip -q -r "$W/unsigned.zip" META-INF SHA256SUMS gpt_layout.sh boot.img logo.bin super.img $([ -z "$TEEZIP" ] || echo tee))
if [ -n "$SIGN" ]; then
	SIGNAPK=$XDROOT/out/host/linux-x86/framework/signapk.jar
	LIB=$XDROOT/out/host/linux-x86/lib64
	LD_LIBRARY_PATH="$LIB" java -Djava.library.path="$LIB" -jar "$SIGNAPK" -w \
		"$XDDEV/keys/releasekey.x509.pem" "$XDDEV/keys/releasekey.pk8" "$W/unsigned.zip" "$OUT"
else
	cp "$W/unsigned.zip" "$OUT"
fi
echo "super: $SS bytes, group $G; build $BUILD; TEE: ${TEEZIP:+OP-TEE switch $(sed -n 's/^TEE1_RESULT_SHA=//p' "$W/pkg/tee/tee.conf" | cut -c1-16)}${NOTEE:+none}"
echo "OUT: $OUT ($(stat -c %s "$OUT") bytes)"
