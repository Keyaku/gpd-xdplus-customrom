#!/bin/bash
# Build the TWRP zip that takes an XD+ from the release-4 layout back to the
# release-3 partition table (system, vendor, cache), erasing it; a release-3
# zip is flashed right after. See r3restore/update-binary.
#
# Release 3 needs the stock MediaTek TEE. On a unit switched to OP-TEE,
# install.sh puts it back after this zip, from the copy it took before
# release 4; flashed by hand, the zip only says so.
#
# Usage: mkrestore_r3.sh [--out OUT.zip] [--unsigned]
source "$(dirname "$0")/env.sh" >/dev/null 2>&1
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=$PWD/xdplus-release3-restore.zip SIGN=1
while [ $# -gt 0 ]; do
	case "$1" in
		--out) OUT=$2; shift 2 ;;
		--unsigned) SIGN=; shift ;;
		*) echo "unknown arg: $1" >&2; exit 2 ;;
	esac
done
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/pkg/META-INF/com/google/android"
cp "$HERE/gpt_layout.sh" "$W/pkg/"
cp "$HERE/r3restore/update-binary" "$W/pkg/META-INF/com/google/android/"
echo "# shell installer: see update-binary" > "$W/pkg/META-INF/com/google/android/updater-script"
(cd "$W/pkg" && sha256sum gpt_layout.sh > SHA256SUMS && zip -q -r "$W/unsigned.zip" META-INF SHA256SUMS gpt_layout.sh)
if [ -n "$SIGN" ]; then
	LIB=$XDROOT/out/host/linux-x86/lib64
	LD_LIBRARY_PATH="$LIB" java -Djava.library.path="$LIB" -jar "$XDROOT/out/host/linux-x86/framework/signapk.jar" -w \
		"$XDDEV/keys/releasekey.x509.pem" "$XDDEV/keys/releasekey.pk8" "$W/unsigned.zip" "$OUT" 2>/dev/null
else
	cp "$W/unsigned.zip" "$OUT"
fi
echo "OUT: $OUT ($(stat -c %s "$OUT") bytes)"
