#!/bin/bash
# In-guest CXL Dynamic Capacity test driver. TAP-ish output on stdout.
# Usage: run-tests.sh <suite> [arg]   (suite: t1..t9, or a phase: t5b, t6b,
#        t8c; t7 takes the malformed-reply case name as its second argument)
#
# Host-side phases (extent add/release over QMP) are driven from
# run-all.sh; this script provides the guest halves as separate suites so
# the host can interleave: t5 sets up, t5b asserts after the host has
# added extents, and so on.

SUITE=${1:-t1}
CASE=${2:-}	# t7 only: which malformed-reply case this guest was booted with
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
# How many mailbox commands of one opcode the driver sent since the log
# was last cleared: 0x4801 Get DC Extent List, 0x4802 Add DC Response,
# 0x4803 Release DC.  Meaningless without the trace; see above.
mbox_cmd_count() { # mbox_cmd_count <0xNNNN>
	dmesg | grep -c "Sending command: $1\b"
}
# cxl_dc_check() emits one "DC partition N start ..." line per partition it
# validates. Linux validates only partition 0, however many the device
# reports and however many reads that takes.
dc_partitions_checked() {
	dmesg | grep -c "DC partition [0-9] start"
}
dc_trace_available() {
	dmesg | grep -q "Adding dynamic ram partition"
}
# The cxl_core dyndbg trace is present whenever the read loop logged a
# "Read N/M DC partitions" line, which it does whether or not partition 0
# then configures; t7 needs that distinction.
dc_read_trace_available() {
	dmesg | grep -qE "Read [0-9]+/[0-9]+ DC partitions"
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
# First endpoint decoder of memN with no DPA allocated: the next region
# over the same memdev takes the next decoder (t9 puts two regions on one
# DC partition).
free_ep_decoder_for_mem() { # memN -> endpoint decoderX.Y name
	local mem=$1 ep d
	for ep in $CXL/endpoint*; do
		[ -d "$ep" ] || continue
		[ "$(basename "$(readlink -f $ep/uport)")" = "$mem" ] || continue
		for d in $(ls -d $ep/decoder*.* 2>/dev/null | sort -t. -k2 -n); do
			[ "$(num "$(cat $d/dpa_size 2>/dev/null)")" -eq 0 ] || continue
			basename "$d"
			return
		done
	done
}
root_decoder() { # first root decoder that can create a ram region
	local d
	for d in $CXL/decoder0.*; do
		[ -e "$d/create_ram_region" ] && { basename "$d"; return; }
	done
}
root_decoders() { # every root decoder that can create a ram region
	local d
	for d in $CXL/decoder0.*; do
		[ -e "$d/create_ram_region" ] && basename "$d"
	done
}
memdev_by_serial() { # memdev_by_serial <0xN> -> memN (QEMU sn=)
	local m
	for m in $CXL/mem*; do
		[ "$(num "$(cat $m/serial 2>/dev/null)")" -eq "$(num "$1")" ] && \
			{ basename "$m"; return; }
	done
	return 1
}
region_root_decoder() { # regionN -> the root decoder it was created on
	basename "$(readlink -f $CXL/$1/..)"
}

# --- DC region provisioning ------------------------------------------
# A DC-backed region is created against the dynamic_ram_1 partition with
# the root decoder's create_dynamic_ram_region (the shareable / read-only
# variants select the other partition kinds); the endpoint decoder is
# switched to the matching 'dynamic_ram' mode before dpa_size is set.
# With a size, the region takes that much of the partition on the next
# free endpoint decoder, so two regions can share one partition.
# One region per root decoder attempt: with several fixed memory windows
# each root decoder reaches one host bridge, and the target0 write refuses
# an endpoint decoder that is not below it, so try them in turn.
__create_dc_region_on() { # __create_dc_region_on <decoder0.N> <memN> <size>
	local rd=$1 mem=$2 sz=$3 region R dec
	region=$(cat $CXL/$rd/create_dynamic_ram_region) || return 1
	echo "$region" > $CXL/$rd/create_dynamic_ram_region || return 1
	R=$CXL/$region
	dec=$(free_ep_decoder_for_mem "$mem")
	if [ -z "$dec" ] || ! echo dynamic_ram > $CXL/$dec/mode 2>/dev/null ||
	   ! echo 256 > $R/interleave_granularity 2>/dev/null ||
	   ! echo 1 > $R/interleave_ways 2>/dev/null ||
	   ! echo "$sz" > $CXL/$dec/dpa_size 2>/dev/null ||
	   ! echo "$sz" > $R/size 2>/dev/null ||
	   ! echo "$dec" > $R/target0 2>/dev/null; then
		echo 0 > $CXL/$dec/dpa_size 2>/dev/null
		echo "$region" > $CXL/$rd/delete_region 2>/dev/null
		return 1
	fi
	echo "$region"
}
create_dc_region() { # create_dc_region <memN> [size] -> regionN
	local mem=$1 sz=${2:-} rd region
	[ -n "$sz" ] || sz=$(part_size "$mem" dynamic_ram_1)
	[ "$sz" -gt 0 ] || return 1
	for rd in $(root_decoders); do
		region=$(__create_dc_region_on "$rd" "$mem" "$sz") && \
			{ echo "$region"; return 0; }
	done
	return 1
}
commit_region()  {
	echo 1 > $CXL/$1/commit || return 1
	# Committing sets CXL_CONFIG_COMMIT but does not attach the region
	# driver, so cxl_region_probe() never runs and no dax_region appears.
	# Bind explicitly. Not DC-specific: plain ram regions behave the same.
	[ -e $CXL/$1/driver ] || \
		echo "$1" > /sys/bus/cxl/drivers/cxl_region/bind 2>/dev/null
	return 0
}
destroy_region() {
	echo 0 > $CXL/$1/commit 2>/dev/null
	echo "$1" > $CXL/"$(region_root_decoder "$1")"/delete_region 2>/dev/null
}

dax_region_for() { # regionN -> dax_regionN
	basename "$(ls -d $CXL/$1/dax_region* 2>/dev/null | head -1)"
}
# An untagged extent is a direct extentX.Y child of the dax_region; a
# tagged one sits under its tag_groupX.Y, which carries the group's uuid
# and size.  Count and list both kinds.
extent_dirs() {
	ls -d $CXL/$1/extent*.* $CXL/$1/tag_group*.*/extent*.* 2>/dev/null
}
extents_in() { # dax_regionN -> count of extents, tagged or not
	extent_dirs "$1" | wc -l
}
tag_group_dirs() { ls -d $CXL/$1/tag_group*.* 2>/dev/null; }
tag_groups_in() { # dax_regionN -> count of tag groups
	tag_group_dirs "$1" | wc -l
}
group_uuids() { # dax_regionN -> one uuid per tag group
	local g
	for g in $(tag_group_dirs "$1"); do cat $g/uuid 2>/dev/null; done
}
dax_region_driver() { # dax_regionN -> bound driver name, or ""
	basename "$(readlink -f $CXL/$1/driver 2>/dev/null)" 2>/dev/null
}
# A DAX device over DC capacity is built the way daxctl create-device
# does it: a write to the dax_region's create attribute adds a size-0
# device and makes it the region's seed, and writing a tag to the seed's
# uuid claims every dax_resource of that tag group, giving the device the
# group's size.  (The size-0 device the dax_region driver adds at probe is
# not registered as the seed, so the seed attribute reads empty until a
# create.)  Writing 0 to size and the name to the region's delete
# attribute is how daxctl destroy-device returns the capacity.
dax_seed_for() { # dax_regionN -> daxN.M, a fresh unbound seed, or ""
	echo 1 > $CXL/$1/dax_region/create 2>/dev/null || return 1
	cat $CXL/$1/dax_region/seed 2>/dev/null
}
dax_dev_size() { # daxN.M -> bytes
	num "$(cat $DAX/$1/size 2>/dev/null)"
}
group_total() { # dax_regionN -> sum of every extent's length
	local e total=0
	for e in $(extent_dirs "$1"); do
		total=$((total + $(num "$(cat $e/length)")))
	done
	echo $total
}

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

	# The validation regression. Before "validate only the DC partition
	# Linux configures" every partition the device advertised was checked,
	# so a defect in one Linux never maps cost the device its dynamic
	# capacity. All partitions are still read to complete the enumeration;
	# only partition 0 is validated. The number of Get DC Configuration
	# commands that read takes is a function of the mailbox payload, not
	# of this behaviour, so it is deliberately not asserted here.
	if dc_trace_available; then
		expect_eq "only partition 0 is validated" \
			"$(dc_partitions_checked)" 1
	else
		skip "only partition 0 is validated" \
		     "no DC dyndbg lines (needs CONFIG_DYNAMIC_DEBUG + cxl_core.dyndbg=+fplm)"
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

	# Untagged extents are direct children of the dax_region: no
	# tag_group wraps them and nothing carries a uuid.  t6 covers the
	# tagged case, where the tag_group must be present.
	expect_eq "untagged extents form no tag group" "$(tag_groups_in "$dr")" 0
	for e in $(extent_dirs "$dr"); do
		check "extent $(basename $e) exposes offset" test -e "$e/offset"
		check "extent $(basename $e) exposes length" test -e "$e/length"
		check "extent $(basename $e) sits directly under the dax_region" \
			test "$(dirname "$e")" = "$CXL/$dr"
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
t6|t10)	# Phase A: same setup as t5, for tagged extent groups.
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

	# A tag group is the unit the driver tracks: one tag_groupX.Y device
	# carrying the uuid, with both extentX.Y devices under it.
	expect_eq "both extents sit under one tag_group" "$(tag_groups_in "$dr")" 1
	expect_eq "tag_group exposes the tag as uuid" \
		"$(group_uuids "$dr" | grep -cE '^[0-9a-f-]{36}$')" 1
	for e in $(extent_dirs "$dr"); do
		check "extent $(basename $e) is a tag_group child" \
			test "$(basename "$(dirname "$e")")" != "$dr"
	done
	g=$(tag_group_dirs "$dr" | head -1)
	expect_eq "tag_group size is the sum of its extents" \
		"$(num "$(cat $g/size 2>/dev/null)")" "$(group_total "$dr")"
	# Match the driver's actual tag-group rejections, not the word "tag":
	# healthy dyndbg output says "tag" constantly ("Alloc new tag group",
	# "Notify: type 0 tag ..."), so a bare grep can never pass.
	check "no tag-group error logged" \
		bash -c '! dmesg | grep -qE "dropping group|tag already committed"' || true
	;;

t6c)	# Phase C: host released the group by tag.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "tag-based release removed the whole group" \
		"$(extents_in "$dr")" 0
	;;


# ---------------------------------------------------------------------
# t8: release is all-or-nothing over whole tag groups.
t8)	# Phase A: committed DC region, same shape as t5/t6.
	region=$(create_dc_region "$mem") || true
	[ -n "$region" ] || { echo "Bail out! DC region creation failed"; exit 1; }
	check "DC region commits" commit_region "$region"
	dr=$(dax_region_for "$region")
	expect_ne "dax_region created" "$dr" ""
	echo "$region" > $STATE.region
	echo "$dr" > $STATE.daxregion
	;;

t8b)	# Phase B: host added a two-extent group under one tag.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "two-extent group surfaced" "$(extents_in "$dr")" 2
	expect_eq "both extents share one tag_group" "$(tag_groups_in "$dr")" 1
	;;

t8c)	# Phase C: host released both extents but with a null tag, so no
	# owned extent is named: the range matches but the tag does not.
	# This is the shape seen on hardware that drops the per-extent tag on
	# release. Nothing may be torn down and the device must not be acked;
	# the record is held for the device to retry.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "untagged release tore nothing down" "$(extents_in "$dr")" 2
	check "unmatched release held for retry in log" \
		bash -c 'dmesg | grep -q "names no owned extent; holding for retry"'
	;;

t8d)	# Phase D: host released only extent 0 of the two-extent group,
	# correctly tagged.  A tag group is one allocation: naming any extent
	# of it releases the whole group, and the member the device did not
	# name goes back as an unsolicited release (CXL r4.0 9.13.3), which
	# the device must accept.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "naming one extent released the whole group" \
		"$(extents_in "$dr")" 0
	expect_eq "tag_group gone with its extents" "$(tag_groups_in "$dr")" 0
	check "dax_region survives the release" test -d "$CXL/$dr"
	check "no refusal logged for the valid release" \
		bash -c '! dmesg | grep -q "names no owned extent"'
	;;

t8e)	# Phase E: host re-added the group, then released both extents,
	# correctly tagged, in one MORE-chained command with the extents
	# named in reverse DPA order. The chain is matched as a set, so order
	# must not matter.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "whole-group chain released every extent" "$(extents_in "$dr")" 0
	check "dax_region survives the release" test -d "$CXL/$dr"
	check "no refusal logged for the valid chain" \
		bash -c '! dmesg | grep -q "names no owned extent"'
	;;

t8f)	# Phase F: host added two separate one-extent tag groups.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "two tag groups surfaced" "$(extents_in "$dr")" 2
	expect_eq "one tag_group per tag" "$(tag_groups_in "$dr")" 2
	expect_eq "the two groups carry different tags" \
		"$(group_uuids "$dr" | sort -u | wc -l)" 2
	;;

t8g)	# Phase G: one chain naming both whole groups must be accepted.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "chain spanning two groups released both" "$(extents_in "$dr")" 0
	expect_eq "no tag_group remains" "$(tag_groups_in "$dr")" 0
	;;

t8h)	# Phase H: host re-added grp1.  Build a DAX device over it, so the
	# capacity is in use when the host asks for it back.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "grp1 back for the DAX-held release" "$(extents_in "$dr")" 2
	tag=$(group_uuids "$dr" | head -1)
	seed=$(dax_seed_for "$dr")
	expect_ne "create adds a seed device" "$seed" ""
	check "claiming grp1's tag populates the seed" \
		sh -c "echo $tag > $DAX/$seed/uuid"
	expect_eq "DAX device size is the group's size" \
		"$(dax_dev_size "$seed")" "$(group_total "$dr")"
	expect_eq "DAX device reports grp1's tag" "$(cat $DAX/$seed/uuid 2>/dev/null)" "$tag"
	echo "$seed" > $STATE.daxdev
	;;

t8i)	# Phase I: host asked for grp1 back while the DAX device holds it.
	# The DAX layer is asked before anything is torn down and refuses,
	# so the group stays, no Release DC goes out, and the device keeps
	# the capacity assigned for a retry.  Then tear the DAX device down
	# the way daxctl destroy-device does.
	dr=$(cat $STATE.daxregion 2>/dev/null); dd=$(cat $STATE.daxdev 2>/dev/null)
	expect_eq "release of a claimed group tore nothing down" \
		"$(extents_in "$dr")" 2
	expect_eq "tag_group still present" "$(tag_groups_in "$dr")" 1
	expect_ne "DAX device keeps its capacity" "$(dax_dev_size "$dd")" 0
	if mbox_trace_available; then
		check "release deferred by the DAX layer in log" \
			bash -c 'dmesg | grep -q "DC release of tag .* deferred: -16"'
		expect_eq "no Release DC sent for the held group" \
			"$(mbox_cmd_count 0x4803)" 0
	else
		skip "release deferred by the DAX layer in log" "no mailbox trace"
		skip "no Release DC sent for the held group" "no mailbox trace"
	fi
	[ -e $DAX/$dd/driver ] && echo "$dd" > $DAX/$dd/driver/unbind 2>/dev/null
	check "DAX device shrinks to 0" sh -c "echo 0 > $DAX/$dd/size"
	check "DAX device deleted" sh -c "echo $dd > $CXL/$dr/dax_region/delete"
	expect_eq "teardown alone returns nothing to the device" \
		"$(extents_in "$dr")" 2
	;;

t8j)	# Phase J: host asked again; nothing holds the group now.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "retried release removed the group" "$(extents_in "$dr")" 0
	expect_eq "no tag_group remains" "$(tag_groups_in "$dr")" 0
	check "dax_region survives the release" test -d "$CXL/$dr"
	if mbox_trace_available; then
		expect_eq "exactly one Release DC, for the retry" \
			"$(mbox_cmd_count 0x4803)" 1
	else
		skip "exactly one Release DC, for the retry" "no mailbox trace"
	fi
	;;

# ---------------------------------------------------------------------
# t10: host responses split across the 256-byte mailbox payload.  The
# dcd-tests QEMU branch drops the payload to the spec minimum, so an Add
# DC Response or Release DC carries ten extents and a Get DC Extent List
# read returns six: a twelve-extent tag group splits every one of them.
t10b)	# Phase B: host added a twelve-extent group under one tag.  The
	# Add DC Response goes out as two payloads, the first with the More
	# flag, and the device must keep the pending group until the second.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "twelve-extent group surfaced whole" "$(extents_in "$dr")" 12
	expect_eq "all twelve sit under one tag_group" "$(tag_groups_in "$dr")" 1
	g=$(tag_group_dirs "$dr" | head -1)
	expect_eq "tag_group size is the sum of its extents" \
		"$(num "$(cat $g/size 2>/dev/null)")" "$(group_total "$dr")"
	check "no tag-group error logged" \
		bash -c '! dmesg | grep -qE "dropping group|tag already committed|refusing the group"' || true
	if mbox_trace_available; then
		expect_eq "Add DC Response sent as two payloads" \
			"$(mbox_cmd_count 0x4802)" 2
		expect_eq "no Release DC: the device took both payloads" \
			"$(mbox_cmd_count 0x4803)" 0
	else
		skip "Add DC Response sent as two payloads" "no mailbox trace"
		skip "no Release DC: the device took both payloads" "no mailbox trace"
	fi
	;;

t10c)	# Phase C: the guest rebooted with the group still accepted by the
	# device, as a host reboot leaves it.  Creating the region again
	# makes the cxl_dax_region probe read the extent list back: twelve
	# extents at six per payload is two reads, and the group comes back
	# whole and tagged, with no Add DC Response for recovered extents.
	tag=$CASE
	dmesg -C
	region=$(create_dc_region "$mem") || true
	[ -n "$region" ] || { echo "Bail out! DC region creation failed after the reboot"; exit 1; }
	check "DC region commits after the reboot" commit_region "$region"
	dr=$(dax_region_for "$region")
	expect_ne "dax_region created after the reboot" "$dr" ""
	echo "$region" > $STATE.region
	echo "$dr" > $STATE.daxregion
	for i in $(seq 1 10); do
		[ "$(extents_in "$dr")" -eq 12 ] && break
		sleep 1
	done
	expect_eq "all twelve extents recovered" "$(extents_in "$dr")" 12
	expect_eq "recovered as one tag_group" "$(tag_groups_in "$dr")" 1
	expect_eq "recovered group keeps its tag" "$(group_uuids "$dr")" "$tag"
	if mbox_trace_available; then
		expect_eq "extent list read in two payloads" \
			"$(mbox_cmd_count 0x4801)" 2
		check "first read returned extents 0-5 of 12" \
			bash -c 'dmesg | grep -q "Got extent list 0-5 of 12"'
		check "second read returned extents 6-11 of 12" \
			bash -c 'dmesg | grep -q "Got extent list 6-11 of 12"'
		expect_eq "no Add DC Response for recovered extents" \
			"$(mbox_cmd_count 0x4802)" 0
		expect_eq "no Release DC on recovery" "$(mbox_cmd_count 0x4803)" 0
	else
		skip "extent list read in two payloads" "no mailbox trace"
		skip "first read returned extents 0-5 of 12" "no mailbox trace"
		skip "second read returned extents 6-11 of 12" "no mailbox trace"
		skip "no Add DC Response for recovered extents" "no mailbox trace"
		skip "no Release DC on recovery" "no mailbox trace"
	fi
	;;

t10d)	# Phase D: host released the group by tag.  Twelve extents are
	# acked in two Release DC payloads, the first with the More flag.
	dr=$(cat $STATE.daxregion 2>/dev/null)
	expect_eq "tag-based release removed the whole group" \
		"$(extents_in "$dr")" 0
	expect_eq "no tag_group remains" "$(tag_groups_in "$dr")" 0
	if mbox_trace_available; then
		expect_eq "Release DC sent as two payloads" \
			"$(mbox_cmd_count 0x4803)" 2
	else
		skip "Release DC sent as two payloads" "no mailbox trace"
	fi
	;;

# ---------------------------------------------------------------------
# t9: two regions over one DC partition (one endpoint decoder each).  A
# tag group is confined to one region and a tag is unique across the
# host, so a chain whose extents land in both regions is dropped whole and
# a tag already online in one region is refused in the other.
t9)	# Phase A: one committed DC region on each of two memdevs.  QEMU's
	# root ports and host bridges expose a single HDM decoder, so two
	# regions of one memdev cannot both be routed (the kernel reports
	# "next decoder to commit ... is already reserved"); a group spanning
	# two regions of one device is covered by the cxl_test ndctl suite.
	# Here the point is host-wide tag uniqueness across two devices.
	ma=$(memdev_by_serial 0x1); mb=$(memdev_by_serial 0x2)
	[ -n "$ma" ] && [ -n "$mb" ] || { echo "Bail out! need two memdevs (sn 1, 2)"; exit 1; }
	ra=$(create_dc_region "$ma") || true
	[ -n "$ra" ] || { echo "Bail out! region A creation failed"; exit 1; }
	check "region A commits" commit_region "$ra"
	rb=$(create_dc_region "$mb") || true
	[ -n "$rb" ] || { echo "Bail out! region B creation failed"; exit 1; }
	check "region B commits" commit_region "$rb"
	dra=$(dax_region_for "$ra"); drb=$(dax_region_for "$rb")
	expect_ne "dax_region created for region A" "$dra" ""
	expect_ne "dax_region created for region B" "$drb" ""
	expect_ne "the two regions have distinct dax_regions" "$dra" "$drb"
	expect_eq "region A starts with no extents" "$(extents_in "$dra")" 0
	expect_eq "region B starts with no extents" "$(extents_in "$drb")" 0
	echo "$dra" > $STATE.daxregion_a
	echo "$drb" > $STATE.daxregion_b
	;;

t9c)	# Phase C: host added grp1 to region A, then offered grp1 to B.
	# The repeated tag is refused in the Add DC Response itself, so the
	# device never counts the second offer as accepted: two offers, two
	# responses, and no Release DC to take anything back.
	dra=$(cat $STATE.daxregion_a); drb=$(cat $STATE.daxregion_b)
	expect_eq "grp1 surfaced in region A" "$(extents_in "$dra")" 1
	expect_eq "grp1 is one tag_group in A" "$(tag_groups_in "$dra")" 1
	expect_eq "grp1 refused in region B" "$(extents_in "$drb")" 0
	check "cross-region tag refusal logged" \
		bash -c 'dmesg | grep -q "already online on this host; refusing the group"'
	if mbox_trace_available; then
		expect_eq "both offers answered with an Add DC Response" \
			"$(mbox_cmd_count 0x4802)" 2
		expect_eq "the refused offer was never accepted: no Release DC" \
			"$(mbox_cmd_count 0x4803)" 0
	else
		skip "both offers answered with an Add DC Response" "no mailbox trace"
		skip "the refused offer was never accepted: no Release DC" "no mailbox trace"
	fi
	;;

t9d)	# Phase D: host added grp2 to region B.
	dra=$(cat $STATE.daxregion_a); drb=$(cat $STATE.daxregion_b)
	expect_eq "region A still holds grp1" "$(extents_in "$dra")" 1
	expect_eq "grp2 surfaced in region B" "$(extents_in "$drb")" 1
	expect_eq "the regions carry different tags" \
		"$( (group_uuids "$dra"; group_uuids "$drb") | sort -u | wc -l)" 2
	;;

t9e)	# Phase E: host released grp1 by tag.
	dra=$(cat $STATE.daxregion_a); drb=$(cat $STATE.daxregion_b)
	expect_eq "tag-based release emptied region A" "$(extents_in "$dra")" 0
	expect_eq "region B untouched by A's release" "$(extents_in "$drb")" 1
	;;

t9f)	# Phase F: host offered grp1 to region B again.  The tag left the
	# host-wide list with its group, so the same tag is accepted now.
	dra=$(cat $STATE.daxregion_a); drb=$(cat $STATE.daxregion_b)
	expect_eq "grp1 accepted in region B once A released it" \
		"$(extents_in "$drb")" 2
	expect_eq "region B holds two tag groups" "$(tag_groups_in "$drb")" 2
	expect_eq "region A stays empty" "$(extents_in "$dra")" 0
	;;

# ---------------------------------------------------------------------
t7)	# One malformed Get DC Configuration reply per boot; run-all.sh
	# picks the CXL_TEST_* knob and passes the case name here. Each case
	# names the message the driver must log (fixed string, grep -F) and
	# whether DCD may end up configured. Every rejecting case must leave
	# the memdev attached with its static capacity.
	#
	# "dbg:" marks a dev_dbg() line that needs cxl_core.dyndbg=+fplm; it
	# is skipped, not failed, when the trace is absent.
	case $CASE in
	baseline)        want=yes; msg="" ;;
	unavail-tail)    want=yes; msg="" ;;
	unavail-all)     want=no;  msg="dbg:Partition 0 unavailable for DC" ;;
	overlap-dc)      want=yes; msg="" ;;
	gap-dc)          want=yes; msg="" ;;
	blksize-trunc)   want=no;  msg="DC partition 0 invalid block size 0x100000040" ;;
	blksize-line)    want=no;  msg="DC partition 0 invalid block size 0x30" ;;
	base-unaligned)  want=no;  msg="DC partition 0 base 0xa0001000 not aligned to 256M" ;;
	handle-9bit)     want=no;  msg="DSMAD handle 0x100 exceeds the 8 bit CDAT DSMAD handle" ;;
	numreg-zero)     want=no;  msg="Device reported no DC partitions" ;;
	numreg-nine)     want=yes; msg="dbg:Read 5/9 DC partitions" ;;
	static-gap)      want=no;  msg="DC partition 0 base 0xb0000000 leaves a gap from static capacity ending at 0xa0000000" ;;
	static-overlap)  want=no;  msg="DC partition 0 base 0x90000000 overlaps static capacity ending at 0xa0000000" ;;
	zero-decode)     want=no;  msg="DC partition 0 zero decode length" ;;
	decode-overflow) want=no;  msg="DC partition 0 decode length 0x1000000000 overflows" ;;
	dpa-overflow)    want=no;  msg="DC partition 0 size 0xfffffffff0000000 overflows DPA space ending at 0xa0000000" ;;
	*)	echo "Bail out! unknown t7 case '$CASE'"; exit 1 ;;
	esac

	echo "# t7 case $CASE"
	if [ -n "$msg" ]; then
		if [ "${msg#dbg:}" != "$msg" ] && ! dc_read_trace_available; then
			skip "$CASE: driver logs '${msg#dbg:}'" \
			     "dev_dbg line (needs cxl_core.dyndbg=+fplm)"
		else
			check "$CASE: driver logs '${msg#dbg:}'" \
				bash -c 'dmesg | grep -qF "$1"' _ "${msg#dbg:}"
		fi
	fi
	expect_eq "$CASE: dynamic_ram_1 configured = $want" \
		"$([ -d $CXL/$mem/dynamic_ram_1 ] && echo yes || echo no)" "$want"
	expect_ne "$CASE: memdev keeps its static capacity" \
		"$(( $(part_size "$mem" ram) + $(part_size "$mem" pmem) ))" 0
	if [ "$want" = yes ]; then
		expect_eq "$CASE: dynamic_ram_1 is one 512M partition" \
			"$(part_size "$mem" dynamic_ram_1)" $((512 * 1024 * 1024))
		check "$CASE: no partition-0 validation error" \
			bash -c '! dmesg | grep -qE "DC partition 0 (invalid|zero|base|size|decode length)"'
	fi
	;;

*)
	echo "Bail out! unknown suite '$SUITE'"
	exit 1
	;;
esac

echo "1..$N"
echo "# pass $PASS fail $FAIL skip $SKIP"
exit $((FAIL != 0))
