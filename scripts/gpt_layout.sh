#!/bin/bash
# Read or rewrite the XD+ eMMC partition table between the two layouts.
#
#   release 3 (Android 11):  p22 system, p23 vendor, p24 cache, p25 userdata
#   release 4 (Android 16):  p22 super,  p23 xdlog (128 MiB), p24 unused,
#                            p25 userdata, shortened at its start
#
# The eMMC carries only a primary GPT (LBA 0-33); the bootloader neither
# validates it nor looks these partitions up by name. Partition GUIDs, types,
# the disk GUID and every other entry are kept; only p22-p25 change, and both
# CRCs are recomputed. Runs on a PC and in TWRP (bash, od, dd, gzip): the
# CRC32 is the one in gzip's trailer.
#
# Usage: gpt_layout.sh state  DISK            prints r3, r4 or unknown
#        gpt_layout.sh list   DISK
#        gpt_layout.sh to-r4  DISK OUT --super-bytes N
#        gpt_layout.sh to-r3  DISK OUT [--cache-guid HEX32]
# DISK is the whole eMMC (/dev/block/mmcblk0) or a copy of its first 34
# sectors; OUT receives the new 34 sectors, to be written at sector 0.
set -euo pipefail

SEC=512
ENT=1024	# entry array at LBA 2
XDLOG_SECTORS=262144
R3_SYSTEM=5447680
R3_VENDOR=819200
R3_CACHE=819200
MIN_USERDATA=$((8 * 1024 * 1024 * 2))	# 8 GiB in sectors

die() { echo "gpt_layout: $*" >&2; exit 1; }

u32() { od -An -tu4 -j "$2" -N4 "$1" | tr -d ' \n'; }
u64() { od -An -tu8 -j "$2" -N8 "$1" | tr -d ' \n'; }
hexat() { od -An -tx1 -j "$2" -N "$3" "$1" | tr -d ' \n'; }

# Write little-endian bytes of a hex string (as printed by printf %0Nx).
put_hex() {	# file offset hexbytes(in file order)
	printf '%b' "$(printf '%s' "$3" | sed 's/../\\x&/g')" |
		dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}
le() {	# value bytes -> hex in little-endian order
	local h i out=
	h=$(printf "%0$(($2 * 2))x" "$1")
	for ((i = $2 * 2 - 2; i >= 0; i -= 2)); do out+=${h:i:2}; done
	printf '%s' "$out"
}
put_u32() { put_hex "$1" "$2" "$(le "$3" 4)"; }
put_u64() { put_hex "$1" "$2" "$(le "$3" 8)"; }

crc32() {	# file offset length
	tail -c +$(($2 + 1)) "$1" | head -c "$3" | gzip -c | tail -c 8 | od -An -tu4 -N4 | tr -d ' \n'
}

name_at() {	# file entry-offset -> ASCII name
	local h c i out=
	h=$(hexat "$1" $(($2 + 56)) 72)
	for ((i = 0; i < 144; i += 4)); do
		c=${h:i:2}
		[ "$c" = 00 ] && break
		out+=$(printf '%b' "\\x$c")
	done
	printf '%s' "$out"
}
put_name() {	# file entry-offset ascii
	local h= i
	for ((i = 0; i < ${#3}; i++)); do h+=$(printf '%02x00' "'${3:i:1}"); done
	while [ ${#h} -lt 144 ]; do h+=00; done
	put_hex "$1" $(($2 + 56)) "$h"
}

load() {	# DISK -> $W/gpt, header checks
	dd if="$1" of="$W/gpt" bs=$SEC count=34 2>/dev/null
	[ "$(stat -c %s "$W/gpt")" = $((34 * SEC)) ] || die "cannot read 34 sectors from $1"
	[ "$(hexat "$W/gpt" $SEC 8)" = 4546492050415254 ] || die "no GPT header at LBA 1"
	HSIZE=$(u32 "$W/gpt" $((SEC + 12)))
	N=$(u32 "$W/gpt" $((SEC + 80)))
	ESZ=$(u32 "$W/gpt" $((SEC + 84)))
	LAST=$(u64 "$W/gpt" $((SEC + 48)))
	[ "$(u64 "$W/gpt" $((SEC + 72)))" = 2 ] && [ "$ESZ" = 128 ] && [ "$N" = 128 ] ||
		die "unexpected entry array geometry"
	[ "$(crc32 "$W/gpt" $ENT $((N * ESZ)))" = "$(u32 "$W/gpt" $((SEC + 88)))" ] ||
		die "entry array CRC mismatch"
	cp "$W/gpt" "$W/h"
	put_u32 "$W/h" $((SEC + 16)) 0
	[ "$(crc32 "$W/h" $SEC "$HSIZE")" = "$(u32 "$W/gpt" $((SEC + 16)))" ] ||
		die "header CRC mismatch"
}

eoff() { echo $((ENT + ($1 - 1) * 128)); }
first() { u64 "$W/gpt" $(($(eoff "$1") + 32)); }
last() { u64 "$W/gpt" $(($(eoff "$1") + 40)); }
used() { [ "$(hexat "$W/gpt" "$(eoff "$1")" 16)" != 00000000000000000000000000000000 ]; }
pname() { used "$1" && name_at "$W/gpt" "$(eoff "$1")" || true; }

state() {
	local n22 n23 n24 n25
	n22=$(pname 22) n23=$(pname 23) n24=$(pname 24) n25=$(pname 25)
	if [ "$n22.$n23.$n24.$n25" = system.vendor.cache.userdata ] &&
		[ "$(first 23)" = $(($(last 22) + 1)) ] &&
		[ "$(first 24)" = $(($(last 23) + 1)) ] &&
		[ "$(first 25)" = $(($(last 24) + 1)) ]; then
		echo r3
	elif [ "$n22.$n23.$n24.$n25" = super.xdlog..userdata ] &&
		[ "$(first 23)" = $(($(last 22) + 1)) ] &&
		[ "$(first 25)" = $(($(last 23) + 1)) ]; then
		echo r4
	else
		echo unknown
	fi
}

finish() {	# recompute both CRCs, write OUT
	put_u32 "$W/gpt" $((SEC + 88)) "$(crc32 "$W/gpt" $ENT $((N * ESZ)))"
	put_u32 "$W/gpt" $((SEC + 16)) 0
	put_u32 "$W/gpt" $((SEC + 16)) "$(crc32 "$W/gpt" $SEC "$HSIZE")"
	cp "$W/gpt" "$1"
}

set_range() { put_u64 "$W/gpt" $(($(eoff "$1") + 32)) "$2"; put_u64 "$W/gpt" $(($(eoff "$1") + 40)) "$3"; }

to_r4() {	# OUT super-bytes
	local s22 e22 s23 e23 s25 e25
	[ "$(state)" = r3 ] || die "not on the release-3 layout ($(state))"
	[ $(($2 % SEC)) = 0 ] || die "super size is not a whole number of sectors"
	s22=$(first 22); e22=$((s22 + $2 / SEC - 1))
	s23=$((e22 + 1)); e23=$((s23 + XDLOG_SECTORS - 1))
	s25=$((e23 + 1)); e25=$(last 25)
	[ $((e25 - s25 + 1)) -ge $MIN_USERDATA ] || die "userdata would be under 8 GiB"
	set_range 22 "$s22" "$e22"; put_name "$W/gpt" "$(eoff 22)" super
	set_range 23 "$s23" "$e23"; put_name "$W/gpt" "$(eoff 23)" xdlog
	dd if=/dev/zero of="$W/gpt" bs=1 seek="$(eoff 24)" count=128 conv=notrunc 2>/dev/null
	set_range 25 "$s25" "$e25"
	finish "$1"
}

to_r3() {	# OUT cache-guid-hex
	local s22 o24 guid
	[ "$(state)" = r4 ] || die "not on the release-4 layout ($(state))"
	guid=${2:-$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')}
	[[ $guid =~ ^[0-9a-f]{32}$ ]] || die "bad --cache-guid"
	s22=$(first 22); o24=$(eoff 24)
	set_range 22 "$s22" $((s22 + R3_SYSTEM - 1)); put_name "$W/gpt" "$(eoff 22)" system
	set_range 23 $((s22 + R3_SYSTEM)) $((s22 + R3_SYSTEM + R3_VENDOR - 1)); put_name "$W/gpt" "$(eoff 23)" vendor
	put_hex "$W/gpt" "$o24" "$(hexat "$W/gpt" "$(eoff 23)" 16)"
	put_hex "$W/gpt" $((o24 + 16)) "$guid"
	set_range 24 $((s22 + R3_SYSTEM + R3_VENDOR)) $((s22 + R3_SYSTEM + R3_VENDOR + R3_CACHE - 1))
	put_u64 "$W/gpt" $((o24 + 48)) 0
	put_name "$W/gpt" "$o24" cache
	set_range 25 $((s22 + R3_SYSTEM + R3_VENDOR + R3_CACHE)) "$(last 25)"
	finish "$1"
}

list() {
	local i
	for ((i = 1; i <= N; i++)); do
		used $i && printf '%3d %10d %10d %10d %s\n' $i "$(first $i)" "$(last $i)" \
			$(($(last $i) - $(first $i) + 1)) "$(pname $i)"
	done
	echo "last usable LBA $LAST"
}

[ $# -ge 2 ] || { sed -n '15,19p' "$0"; exit 2; }
CMD=$1 DISK=$2; shift 2
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
load "$DISK"
case $CMD in
	state) state ;;
	list) list ;;
	to-r4)
		OUT=${1:?OUT}; shift
		[ "${1:-}" = --super-bytes ] && [ -n "${2:-}" ] || die "to-r4 needs --super-bytes N"
		to_r4 "$OUT" "$2" ;;
	to-r3)
		OUT=${1:?OUT}; shift
		G=
		[ "${1:-}" = --cache-guid ] && G=${2:?}
		to_r3 "$OUT" "$G" ;;
	*) die "unknown command $CMD" ;;
esac
