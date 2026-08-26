#!/bin/bash
# In-guest CXL Dynamic Capacity test driver. TAP-ish output on stdout.
# Usage: run-tests.sh <suite>   (suite: t1..t6, or a phase: t5b, t6b)
#
# Host-side phases (extent add/release over QMP) are driven from
# run-all.sh; this script provides the guest halves as separate suites so
# the host can interleave: t5 sets up, t5b asserts after the host has
# added extents, and so on.

SUITE=${1:-t1}
CXL=/sys/bus/cxl/devices
DAX=/sys/bus/dax/devices
STATE=/tmp/dcd-state
PASS=0; FAIL=0; SKIP=0; N=0

ok()   { N=$((N+1)); PASS=$((PASS+1)); echo "ok $N - $1"; }
fail() { N=$((N+1)); FAIL=$((FAIL+1)); echo "not ok $N - $1"; }
skip() { N=$((N+1)); SKIP=$((SKIP+1)); echo "ok $N - $1 # SKIP $2"; }
check() { # check <desc> <cmd...>
	local desc="$1"; shift
	if "$@" >/dev/null 2>&1; then ok "$desc"; else fail "$desc"; fi
}
expect_eq() { # expect_eq <desc> <actual> <expected>
	if [ "$2" = "$3" ]; then ok "$1"; else fail "$1 (got '$2' want '$3')"; fi
}
expect_ne() { # expect_ne <desc> <actual> <notexpected>
	if [ "$2" != "$3" ]; then ok "$1"; else fail "$1 (got '$2')"; fi
}

# --- discovery helpers ----------------------------------------------
the_memdev() { basename "$(ls -d $CXL/mem* 2>/dev/null | head -1)"; }

bdf_for_mem() { # memN -> 0000:bb:dd.f
	readlink -f $CXL/$1 |
		grep -oE '[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]' | tail -1
}

# Sysfs emits these as %#llx ("0x2000000000"). Everything downstream
# compares and does arithmetic, so normalise to decimal on the way in --
# a raw "0x0" is not string-equal to "0" and silently passes a zero check.
num() { printf '%d' "${1:-0}" 2>/dev/null || echo 0; }

part_size() { # part_size <memN> <ram|pmem|dynamic_ram_1> -> bytes (0 if absent)
	local f=$CXL/$1/$2/size
	[ -e "$f" ] && num "$(cat "$f")" || echo 0
}

# DPA layout as the driver built it, from the cxl_core dyndbg lines:
#   "DPA(dynamic_ram_1): [mem 0xa0000000-0xbfffffff flags 0x200]"
dpa_line() { # dpa_line <ram|pmem|dynamic_ram_1>
	dmesg | grep -oE "DPA\($1\): \[mem [0-9a-fx]+-[0-9a-fx]+" | tail -1
}
# Empty (not 0) when the line is absent, so callers can tell "no dyndbg"
# from "based at DPA 0".
dpa_start() {
	local h; h=$(dpa_line "$1" | grep -oE '0x[0-9a-f]+' | head -1)
	[ -n "$h" ] && num "$h"
}
dpa_end() {
	local h; h=$(dpa_line "$1" | grep -oE '0x[0-9a-f]+' | tail -1)
	[ -n "$h" ] && num "$h"
}

# How many Get DC Configuration (opcode 0x4800) commands the driver sent.
# This is the single-read regression: it must be 1 no matter how many
# partitions the device reports.
get_dc_config_count() {
	dmesg | grep -c "Sending command: 0x4800"
}
# True when the mailbox trace is present at all. Without it the count
# above is 0, which must read as "cannot tell" rather than "the driver
# sent zero commands" -- otherwise a kernel built without dyndbg reports
# a spurious failure of the sharpest assertion in the suite.
mbox_trace_available() {
	dmesg | grep -q "Sending command: 0x"
}

ep_decoder_for_mem() { # memN -> endpoint decoderX.Y name
	local mem=$1 ep
	for ep in $CXL/endpoint*; do
		[ -d "$ep" ] || continue
		if [ "$(basename "$(readlink -f $ep/uport)")" = "$mem" ]; then
			basename "$(ls -d $ep/decoder*.0 2>/dev/null | head -1)"
			return
		fi
	done
}
root_decoder() { # first root decoder that can create a ram region
	local d
	for d in $CXL/decoder0.*; do
		[ -e "$d/create_ram_region" ] && { basename "$d"; return; }
	done
}

# --- DC region provisioning ------------------------------------------
# A DC-backed region is created against the dynamic_ram_1 partition; the
# endpoint decoder must be switched to that mode before dpa_size is set.
create_dc_region() { # create_dc_region <memN> -> regionN
	local mem=$1 rd region R dec sz
	rd=$(root_decoder) || return 1
	region=$(cat $CXL/$rd/create_ram_region) || return 1
	echo "$region" > $CXL/$rd/create_ram_region || return 1
	R=$CXL/$region
	dec=$(ep_decoder_for_mem "$mem")
	[ -n "$dec" ] || return 1
	sz=$(part_size "$mem" dynamic_ram_1)
	[ "$sz" -gt 0 ] || return 1
	echo dynamic_ram_1 > $CXL/$dec/mode || return 1
	echo 256 > $R/interleave_granularity || return 1
	echo 1 > $R/interleave_ways || return 1
	echo "$sz" > $CXL/$dec/dpa_size || return 1
	echo "$sz" > $R/size || return 1
	echo "$dec" > $R/target0 || return 1
	echo "$region"
}
commit_region()  { echo 1 > $CXL/$1/commit; }
destroy_region() {
	echo 0 > $CXL/$1/commit 2>/dev/null
	echo "$1" > $CXL/"$(root_decoder)"/delete_region 2>/dev/null
}

dax_region_for() { # regionN -> dax_regionN
	basename "$(ls -d $CXL/$1/dax_region* 2>/dev/null | head -1)"
}
extents_in() { # dax_regionN -> count of extentX.Y children
	ls -d $CXL/$1/extent*.* 2>/dev/null | wc -l
}
extent_dirs() { ls -d $CXL/$1/extent*.* 2>/dev/null; }

# =====================================================================
echo "# DCD guest tests, suite $SUITE, kernel $(uname -r)"
mem=$(the_memdev)
[ -n "$mem" ] || { echo "Bail out! no CXL memdev found"; exit 1; }

case $SUITE in
# ---------------------------------------------------------------------
t1|t2|t3|t4)
	# Enumeration suites. These assert the prep-series contract: the
	# driver reads Get DC Configuration once, surfaces partition 0 as
	# dynamic_ram_1, and places it immediately above static capacity.

	expect_eq "DCD enumerated: dynamic_ram_1 partition present" \
		"$([ -d $CXL/$mem/dynamic_ram_1 ] && echo yes)" yes

	# The single-read regression. Before "validate only the DC partition
	# Linux configures" the driver looped until it had read every
	# partition the device advertised; it now issues exactly one command
	# with Partition Count 1.
	if mbox_trace_available; then
		expect_eq "Get DC Configuration issued exactly once" \
			"$(get_dc_config_count)" 1
	else
		skip "Get DC Configuration issued exactly once" \
		     "no mailbox trace (needs CONFIG_DYNAMIC_DEBUG + cxl_pci.dyndbg=+fplm)"
	fi

	dcsz=$(part_size "$mem" dynamic_ram_1)
	expect_ne "dynamic_ram_1 has non-zero size" "$dcsz" 0

	ramsz=$(part_size "$mem" ram)
	pmemsz=$(part_size "$mem" pmem)
	static=$((ramsz + pmemsz))

	# Contiguity: partition 0 begins exactly where static capacity ends.
	# This is the Linux constraint cxl_dpa_setup() imposes, and the only
	# DPA relationship the driver still enforces.
	dcstart=$(dpa_start dynamic_ram_1)
	if [ -n "$dcstart" ]; then
		expect_eq "dynamic_ram_1 begins at end of static capacity" \
			"$dcstart" "$static"
	else
		skip "dynamic_ram_1 begins at end of static capacity" \
		     "no DPA dyndbg line (needs cxl_core.dyndbg=+fplm)"
	fi

	# No partition Linux does not map may be mentioned, and nothing may
	# have disabled DCD.
	check "no DCD failure reported" \
		bash -c '! dmesg | grep -q "Failed to read Dynamic Capacity config"'
	check "no partition-0 validation error" \
		bash -c '! dmesg | grep -qE "DC partition 0 (invalid|zero|base)"'

	case $SUITE in
	t2)
		# The device advertises 8 partitions; exactly one becomes a
		# Linux partition, and its size is one region's worth (512M),
		# not the whole 4G of dynamic capacity.
		expect_eq "only one dynamic partition surfaces" \
			"$(ls -d $CXL/$mem/dynamic_ram_* 2>/dev/null | wc -l)" 1
		expect_eq "dynamic_ram_1 is one partition, not the whole DC span" \
			"$dcsz" $((512 * 1024 * 1024))
		# Partitions 1..7 are never read, so the driver must never
		# have logged anything about them.
		check "partitions above 0 never mentioned" \
			bash -c '! dmesg | grep -qE "DC partition [1-7]"'
		;;
	t3)
		expect_eq "no pmem partition on this device" "$pmemsz" 0
		expect_eq "dynamic_ram_1 follows ram directly" \
			"$dcstart" "$ramsz"
		# The old message named pmem for a check against total static
		# capacity; on a device with no pmem that wording is provably
		# wrong. Nothing should complain here at all.
		check "no static-capacity complaint" \
			bash -c '! dmesg | grep -qE "(overlaps|leaves a gap from) static capacity"'
		;;
	t4)
		expect_eq "no static capacity at all" "$static" 0
		expect_eq "dynamic_ram_1 is based at DPA 0" "$dcstart" 0
		check "no static-capacity complaint" \
			bash -c '! dmesg | grep -qE "(overlaps|leaves a gap from) static capacity"'
		;;
	esac

	# Region + DAX plumbing: a DC-backed region should reach committed
	# state and bring up a dax_region with no extents yet.
	region=$(create_dc_region "$mem")
	if [ -n "$region" ]; then
		check "DC region commits" commit_region "$region"
		dr=$(dax_region_for "$region")
		expect_ne "dax_region created for DC region" "$dr" ""
		expect_eq "no extents before any are added" \
			"$(extents_in "$dr")" 0
		echo "$region" > $STATE.region
		echo "$dr" > $STATE.daxregion
	else
		fail "DC region creation"
	fi
	;;

# ---------------------------------------------------------------------
t5)	# Phase A: bring up a committed DC region, then hand back to the
	# host, which adds extents over QMP and re-enters at t5b.
	region=$(create_dc_region "$mem") || true
	[ -n "$region" ] || { echo "Bail out! DC region creation failed"; exit 1; }
	check "DC region commits" commit_region "$region"
	dr=$(dax_region_for "$region")
	expect_ne "dax_region created" "$dr" ""
	expect_eq "region starts with no extents" "$(extents_in "$dr")" 0
	echo "$region" > $STATE.region
	echo "$dr" > $STATE.daxregion
	;;

t5b)	# Phase B: the host has added two extents. Assert they surfaced.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	[ -n "$dr" ] || { echo "Bail out! no dax_region recorded"; exit 1; }
	expect_eq "two extents surfaced after add" "$(extents_in "$dr")" 2

	for e in $(extent_dirs "$dr"); do
		check "extent $(basename $e) exposes offset" test -e "$e/offset"
		check "extent $(basename $e) exposes length" test -e "$e/length"
		check "extent $(basename $e) exposes uuid" test -e "$e/uuid"
		expect_ne "extent $(basename $e) length is non-zero" \
			"$(num "$(cat $e/length 2>/dev/null)")" 0
	done

	# Extent lengths must be a multiple of the DC block size (2M on this
	# QEMU); a misaligned extent is dropped rather than surfaced.
	for e in $(extent_dirs "$dr"); do
		len=$(num "$(cat $e/length 2>/dev/null)")
		expect_eq "extent $(basename $e) length is block aligned" \
			$((len % (2 * 1024 * 1024))) 0
	done
	check "no extent rejection logged" \
		bash -c '! dmesg | grep -qi "not in a valid DC partition"'
	;;

t5c)	# Phase C: the host released the first extent. One must remain.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "one extent remains after partial release" \
		"$(extents_in "$dr")" 1
	;;

t5d)	# Phase D: the host released the rest.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "no extents remain after full release" \
		"$(extents_in "$dr")" 0
	check "dax_region still present after releases" \
		test -d "$CXL/$dr"
	;;

# ---------------------------------------------------------------------
t6)	# Phase A: same setup as t5, for tagged extent groups.
	region=$(create_dc_region "$mem") || true
	[ -n "$region" ] || { echo "Bail out! DC region creation failed"; exit 1; }
	check "DC region commits" commit_region "$region"
	dr=$(dax_region_for "$region")
	expect_ne "dax_region created" "$dr" ""
	echo "$region" > $STATE.region
	echo "$dr" > $STATE.daxregion
	;;

t6b)	# Phase B: host added a two-extent group under one tag.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "tagged group surfaced both extents" "$(extents_in "$dr")" 2

	# Every extent in a tag group shares one uuid: the group is the unit
	# the driver tracks, not the individual extent.
	uuids=$(for e in $(extent_dirs "$dr"); do cat $e/uuid 2>/dev/null; done |
		sort -u | wc -l)
	expect_eq "extents in one tag group share a uuid" "$uuids" 1
	check "no tag-group error logged" \
		bash -c '! dmesg | grep -qi "tag"' || true
	;;

t6c)	# Phase C: host released the group by tag.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "tag-based release removed the whole group" \
		"$(extents_in "$dr")" 0
	;;

# ---------------------------------------------------------------------
t7)	# Malformed Get DC Configuration payloads.
	#
	# Not reachable on the QEMU branch this suite targets: DC regions are
	# built by cxl_create_dc_regions() from num-dc-regions and the backend
	# size, with a hardcoded 2M block size, decode_len == region_len, and
	# bases derived contiguously from static capacity. There is no
	# property or environment hook that lets a topology emit a bad field,
	# so every case below needs a QEMU patch first. See README, "The
	# validation matrix needs a QEMU patch".
	for c in "invalid block size (not a power of 2)" \
		 "invalid block size (not a multiple of 0x40)" \
		 "zero decode length" \
		 "zero length" \
		 "length exceeds decode length" \
		 "length not a multiple of block size" \
		 "base not aligned to 256M" \
		 "DSMAD handle wider than 8 bits" \
		 "0 partitions available" \
		 "9 partitions available" \
		 "DC partition 0 overlapping static capacity" \
		 "DC partition 0 leaving a gap above static capacity"; do
		skip "$c disables DCD and keeps static capacity" \
		     "needs QEMU support for malformed Get DC Config"
	done
	;;

*)
	echo "Bail out! unknown suite '$SUITE'"
	exit 1
	;;
esac

echo "1..$N"
echo "# pass $PASS fail $FAIL skip $SKIP"
exit $((FAIL != 0))
