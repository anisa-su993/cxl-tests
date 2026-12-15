#!/bin/bash
# Host-side DCD test orchestrator: boots each topology, pushes the guest
# driver, runs the suite, collects TAP + dmesg. Exit 0 iff all suites
# pass.
#
# Enumeration suites (t1-t4, t7) are one guest call. The extent suites
# (t5, t6, t8, t9, t10) interleave: the guest sets up a committed DC
# region, the host drives extents over QMP, and the guest is re-entered to
# assert what surfaced.
SUITE_DIR="$(dirname "$(readlink -f "$0")")"
CXL_TESTS_DIR="$(dirname "$SUITE_DIR")"
source "$CXL_TESTS_DIR/topo-lib.sh"
OUT=${OUT:-$RUNDIR/results}
mkdir -p "$OUT"
TOTAL_FAIL=0

# A CXL extent tag is a 16-byte UUID. qemu_uuid_parse() in
# hw/mem/cxl_type3.c does not check its return, so a non-UUID string
# silently becomes an all-zero tag and every extent lands in its own group.
GRP1_TAG=${GRP1_TAG:-0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0}
GRP2_TAG=${GRP2_TAG:-7c6b5a49-3827-4615-9a0b-1c2d3e4f5061}
MiB=$((1024 * 1024))

# guest_phase <suite> <tapfile> [append] [arg]
# Runs one guest phase, tees TAP, returns the guest's exit status.  <arg>
# is handed to the guest driver as its second argument.
guest_phase() {
	local suite=$1 tap=$2 append=${3:-} arg=${4:-}
	if [ -n "$append" ]; then
		guest_ssh "bash /tmp/run-tests.sh $suite $arg" | tee -a "$tap"
	else
		guest_ssh "bash /tmp/run-tests.sh $suite $arg" | tee "$tap"
	fi
	return "${PIPESTATUS[0]}"
}

# host_ok <desc> <cmd...> - a TAP line for a host-side QMP step
HN=0
host_ok() {
	local desc="$1"; shift
	HN=$((HN + 1))
	if "$@" >/dev/null 2>&1; then
		echo "ok host$HN - $desc"
	else
		echo "not ok host$HN - $desc"
		return 1
	fi
}
# host_fails <desc> <cmd...> - a TAP line for a QMP step QEMU must refuse,
# e.g. releasing an extent the device never recorded as accepted.
host_fails() {
	local desc="$1"; shift
	HN=$((HN + 1))
	if "$@" >/dev/null 2>&1; then
		echo "not ok host$HN - $desc"
		return 1
	else
		echo "ok host$HN - $desc"
	fi
}

# t7: one guest boot per malformed Get DC Configuration reply. Each entry
# is <case>=<CXL_TEST knob>; the guest driver holds the matching expectation
# (which message names the bad field, and whether DCD may configure).
# Static capacity ends at 0xa0000000; DC partitions are 512M each from there.
T7_ALL="baseline= \
	unavail-tail=CXL_TEST_UNAVAIL=1 \
	unavail-all=CXL_TEST_UNAVAIL=0 \
	overlap-dc=CXL_TEST_BASE=1:0xa0000000 \
	gap-dc=CXL_TEST_BASE=2:0x120000000 \
	blksize-trunc=CXL_TEST_BLKSIZE=0:0x100000040 \
	blksize-line=CXL_TEST_BLKSIZE=0:0x30 \
	base-unaligned=CXL_TEST_BASE=0:0xa0001000 \
	handle-9bit=CXL_TEST_HANDLE=0:0x100 \
	numreg-zero=CXL_TEST_NUMREG=0 \
	numreg-nine=CXL_TEST_NUMREG=9 \
	static-gap=CXL_TEST_BASE=0:0xb0000000 \
	static-overlap=CXL_TEST_BASE=0:0x90000000 \
	zero-decode=CXL_TEST_DECODE=0:0 \
	decode-overflow=CXL_TEST_DECODE=0:0x1000000000 \
	dpa-overflow=CXL_TEST_DECODE=0:0xfffffffff"
# T7_CASES="numreg-zero dpa-overflow" runs a subset.
T7_CASES=${T7_CASES:-}

run_t7() { # run_t7 <topo-script>
	local topo=$1 entry name knob rc=0 tap=$OUT/t7.tap
	echo "=== t7 ($(basename "$topo")) ==="
	: > "$tap"
	for entry in $T7_ALL; do
		name=${entry%%=*}; knob=${entry#*=}
		if [ -n "$T7_CASES" ] && ! [[ " $T7_CASES " == *" $name "* ]]; then
			continue
		fi
		echo "--- t7 case $name: ${knob:-clean} ---" | tee -a "$tap"
		if ! FAULT="$knob" "$topo"; then
			echo "not ok - $name: launch failed" | tee -a "$tap"; rc=1; continue
		fi
		if ! wait_for_guest "${BOOT_TIMEOUT:-180}"; then
			echo "not ok - $name: guest boot failed" | tee -a "$tap"; rc=1
			stop_qemu; continue
		fi
		guest_scp "$SUITE_DIR/guest/run-tests.sh" root@localhost:/tmp/ \
			>/dev/null
		guest_ssh "bash /tmp/run-tests.sh t7 $name" | tee -a "$tap"
		[ "${PIPESTATUS[0]}" -eq 0 ] || rc=1
		guest_ssh "dmesg" > "$OUT/t7-$name.dmesg" 2>/dev/null
		stop_qemu
	done
	[ "$rc" -ne 0 ] && TOTAL_FAIL=$((TOTAL_FAIL+1))
}

# Per-suite environment for the QEMU launch.  t10 queues a twelve-record
# add chain, more than the eight records QEMU's event log holds before it
# overflows; the dcd-tests branch reads the depth from this knob.
declare -A SUITE_ENV=(
	[t10]="CXL_TEST_EVENT_LOG_DEPTH=16"
)

run_suite() { # run_suite <topo-script> <suite>
	local topo=$1 suite=$2 rc=0
	echo "=== $suite ($(basename "$topo")) ==="
	env ${SUITE_ENV[$suite]:-} "$topo" || { echo "launch failed"; TOTAL_FAIL=$((TOTAL_FAIL+1)); return; }
	if ! wait_for_guest "${BOOT_TIMEOUT:-180}"; then
		echo "guest boot failed"; TOTAL_FAIL=$((TOTAL_FAIL+1)); return
	fi
	guest_scp "$SUITE_DIR/guest/run-tests.sh" root@localhost:/tmp/ \
		>/dev/null

	case $suite in
	t5)
		guest_ssh "dmesg -C" >/dev/null 2>&1
		guest_phase t5 "$OUT/$suite.tap" || rc=1
		if [ $rc -eq 0 ]; then
			echo "--- t5 phase B: add two extents ---" | tee -a "$OUT/$suite.tap"
			{
				host_ok "add extent 0 (offset 0, 16M)" \
					dcd_add 0 0 $((16 * MiB))
				host_ok "add extent 1 (offset 32M, 16M)" \
					dcd_add 0 $((32 * MiB)) $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t5b "$OUT/$suite.tap" append || rc=1

			echo "--- t5 phase C: release one extent ---" | tee -a "$OUT/$suite.tap"
			host_ok "release extent 0" \
				dcd_release 0 0 $((16 * MiB)) "" prescriptive false \
				| tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t5c "$OUT/$suite.tap" append || rc=1

			echo "--- t5 phase D: release the rest ---" | tee -a "$OUT/$suite.tap"
			host_ok "release extent 1" \
				dcd_release 0 $((32 * MiB)) $((16 * MiB)) "" prescriptive false \
				| tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t5d "$OUT/$suite.tap" append || rc=1
		fi
		;;
	t6)
		guest_ssh "dmesg -C" >/dev/null 2>&1
		guest_phase t6 "$OUT/$suite.tap" || rc=1
		if [ $rc -eq 0 ]; then
			echo "--- t6 phase B: add a two-extent tag group ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "add two-extent group (0+32M, 16M each, tag grp1)" \
					dcd_add_group 0 "$GRP1_TAG" \
						0 $((16 * MiB)) \
						$((32 * MiB)) $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t6b "$OUT/$suite.tap" append || rc=1

			echo "--- t6 phase C: release the group by tag ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "tag-based release of grp1" \
					dcd_release 0 0 0 "$GRP1_TAG" tag-based false
				echo "# release status for grp1: $(dcd_status 0 "$GRP1_TAG" 2>&1)"
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t6c "$OUT/$suite.tap" append || rc=1

		fi
		;;
	t8)
		guest_ssh "dmesg -C" >/dev/null 2>&1
		guest_phase t8 "$OUT/$suite.tap" || rc=1
		if [ $rc -eq 0 ]; then
			echo "--- t8 phase B: add a two-extent tag group ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "add two-extent group (0+32M, tag grp1)" \
					dcd_add_group 0 "$GRP1_TAG" \
						0 $((16 * MiB)) \
						$((32 * MiB)) $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t8b "$OUT/$suite.tap" append || rc=1

			echo "--- t8 phase C: whole group, but released untagged ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "release both extents with a null tag" \
					dcd_release_group 0 "" \
						0 $((16 * MiB)) \
						$((32 * MiB)) $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t8c "$OUT/$suite.tap" append || rc=1

			echo "--- t8 phase D: one extent named, whole group released ---" \
				| tee -a "$OUT/$suite.tap"
			guest_ssh "dmesg -C" >/dev/null 2>&1
			{
				host_ok "release only extent 0 of grp1" \
					dcd_release_group 0 "$GRP1_TAG" 0 $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t8d "$OUT/$suite.tap" append || rc=1

			echo "--- t8 phase E: re-add, then whole group, MORE chain, reverse order ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "re-add two-extent group (0+32M, tag grp1)" \
					dcd_add_group 0 "$GRP1_TAG" \
						0 $((16 * MiB)) \
						$((32 * MiB)) $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_ssh "dmesg -C" >/dev/null 2>&1
			{
				host_ok "release grp1 whole, extents named high DPA first" \
					dcd_release_group 0 "$GRP1_TAG" \
						$((32 * MiB)) $((16 * MiB)) \
						0 $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t8e "$OUT/$suite.tap" append || rc=1

			echo "--- t8 phase F: two separate single-extent tag groups ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "add grp1 extent at 0" \
					dcd_add_group 0 "$GRP1_TAG" 0 $((16 * MiB))
				host_ok "add grp2 extent at 32M" \
					dcd_add_group 0 "$GRP2_TAG" $((32 * MiB)) $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t8f "$OUT/$suite.tap" append || rc=1

			echo "--- t8 phase G: one chain naming both whole groups ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "release grp1+grp2 in one chain" \
					dcd_release_group 0 none \
						0 $((16 * MiB)) \
						$((32 * MiB)) $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t8g "$OUT/$suite.tap" append || rc=1

			echo "--- t8 phase H: re-add grp1, guest builds a DAX device over it ---" \
				| tee -a "$OUT/$suite.tap"
			guest_ssh "dmesg -C" >/dev/null 2>&1
			{
				host_ok "re-add two-extent group (0+32M, tag grp1)" \
					dcd_add_group 0 "$GRP1_TAG" \
						0 $((16 * MiB)) \
						$((32 * MiB)) $((16 * MiB))
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t8h "$OUT/$suite.tap" append || rc=1

			echo "--- t8 phase I: release refused while the DAX device holds grp1 ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "tag-based release of grp1 while claimed" \
					dcd_release 0 0 0 "$GRP1_TAG" tag-based false
				echo "# release status for grp1: $(dcd_status 0 "$GRP1_TAG" 2>&1)"
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t8i "$OUT/$suite.tap" append || rc=1

			echo "--- t8 phase J: release again, DAX device gone ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "tag-based release of grp1 after teardown" \
					dcd_release 0 0 0 "$GRP1_TAG" tag-based false
				echo "# release status for grp1: $(dcd_status 0 "$GRP1_TAG" 2>&1)"
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t8j "$OUT/$suite.tap" append || rc=1
		fi
		;;
	t9)
		# One DC region per memdev (QEMU sn=0x1 is mem0, sn=0x2 is mem1).
		MEM1=/machine/peripheral/mem1
		guest_ssh "dmesg -C" >/dev/null 2>&1
		guest_phase t9 "$OUT/$suite.tap" || rc=1
		if [ $rc -eq 0 ]; then
			echo "--- t9 phase C: grp1 to region A, then grp1 offered to B ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "add grp1 extent in region A (mem0)" \
					dcd_add 0 0 $((16 * MiB)) "$GRP1_TAG"
				sleep 3
				host_ok "offer grp1 again, in region B (mem1)" \
					on_dev $MEM1 dcd_add 0 0 $((16 * MiB)) "$GRP1_TAG"
				sleep 3
				# Refused in the Add DC Response: QEMU drops the
				# offer, so the range is not there to release.
				host_fails "mem1 never recorded the refused extent" \
					on_dev $MEM1 dcd_release 0 0 $((16 * MiB)) \
						"$GRP1_TAG" prescriptive false
			} | tee -a "$OUT/$suite.tap"
			guest_phase t9c "$OUT/$suite.tap" append || rc=1

			echo "--- t9 phase D: grp2 to region B ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "add grp2 extent in region B (mem1)" \
					on_dev $MEM1 dcd_add 0 $((32 * MiB)) $((16 * MiB)) "$GRP2_TAG"
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t9d "$OUT/$suite.tap" append || rc=1

			echo "--- t9 phase E: release grp1 by tag ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "tag-based release of grp1 (mem0)" \
					dcd_release 0 0 0 "$GRP1_TAG" tag-based false
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t9e "$OUT/$suite.tap" append || rc=1

			echo "--- t9 phase F: grp1 offered to region B again ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "add grp1 extent in region B (mem1), A released it" \
					on_dev $MEM1 dcd_add 0 0 $((16 * MiB)) "$GRP1_TAG"
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t9f "$OUT/$suite.tap" append || rc=1
		fi
		;;
	t10)
		# Twelve 16M extents at 32M strides: more than the ten an Add
		# DC Response or Release DC carries in one 256-byte payload,
		# and two reads of the extent list at six per payload.
		local t10_extents="" i
		for i in $(seq 0 11); do
			t10_extents="$t10_extents $((i * 32 * MiB)) $((16 * MiB))"
		done
		guest_ssh "dmesg -C" >/dev/null 2>&1
		guest_phase t10 "$OUT/$suite.tap" || rc=1
		if [ $rc -eq 0 ]; then
			echo "--- t10 phase B: add a twelve-extent tag group ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "add twelve-extent group (16M at 32M strides, tag grp1)" \
					dcd_add_group 0 "$GRP1_TAG" $t10_extents
			} | tee -a "$OUT/$suite.tap"
			sleep 5
			guest_phase t10b "$OUT/$suite.tap" append || rc=1

			echo "--- t10 phase C: reboot the guest, create the region again ---" \
				| tee -a "$OUT/$suite.tap"
			# A reboot resets the type3 device but not its accepted
			# extents, as a host reboot leaves a real device.
			guest_ssh "(sleep 1; systemctl reboot || reboot) >/dev/null 2>&1 &" \
				>/dev/null 2>&1
			sleep 5
			if wait_for_guest "${BOOT_TIMEOUT:-180}"; then
				guest_scp "$SUITE_DIR/guest/run-tests.sh" \
					root@localhost:/tmp/ >/dev/null
				guest_phase t10c "$OUT/$suite.tap" append "$GRP1_TAG" || rc=1
			else
				echo "not ok - guest did not come back from the reboot" \
					| tee -a "$OUT/$suite.tap"
				rc=1
			fi

			echo "--- t10 phase D: release the group by tag ---" \
				| tee -a "$OUT/$suite.tap"
			# Phase C's log (the reboot took B's, which the guest checked
			# in place); D counts from a clean one.
			guest_ssh "dmesg" > "$OUT/$suite-c.dmesg" 2>/dev/null
			guest_ssh "dmesg -C" >/dev/null 2>&1
			{
				host_ok "tag-based release of grp1" \
					dcd_release 0 0 0 "$GRP1_TAG" tag-based false
				echo "# release status for grp1: $(dcd_status 0 "$GRP1_TAG" 2>&1)"
			} | tee -a "$OUT/$suite.tap"
			sleep 5
			guest_phase t10d "$OUT/$suite.tap" append || rc=1
		fi
		;;
	*)
		guest_ssh "dmesg -C" >/dev/null 2>&1
		# Enumeration suites read dmesg for the DPA layout and the
		# Get DC Config command count, both emitted at probe. Clearing
		# the log first would erase them, so re-probe instead: unbind
		# and rebind cxl_pci to replay enumeration into a clean log.
		guest_ssh "dmesg -C; \
			   b=\$(basename \$(readlink -f /sys/bus/cxl/devices/mem0/..)); \
			   echo \$b > /sys/bus/pci/drivers/cxl_pci/unbind 2>/dev/null; \
			   sleep 1; \
			   echo \$b > /sys/bus/pci/drivers/cxl_pci/bind 2>/dev/null; \
			   sleep 2" >/dev/null 2>&1
		guest_phase "$suite" "$OUT/$suite.tap" || rc=1
		;;
	esac

	guest_ssh "dmesg" > "$OUT/$suite.dmesg" 2>/dev/null
	[ "$rc" -ne 0 ] && TOTAL_FAIL=$((TOTAL_FAIL+1))
	stop_qemu
}

# suite -> topology script
declare -A TOPO=(
	[t1]=t1-dcd-basic.sh
	[t2]=t2-dcd-x8.sh
	[t3]=t3-dcd-volatile-only.sh
	[t4]=t4-dcd-nostatic.sh
	[t5]=t5-dcd-extents.sh
	[t6]=t6-dcd-tags.sh
	[t7]=t7-dcd-fault.sh
	[t8]=t8-dcd-release-semantics.sh
	[t9]=t9-dcd-two-regions.sh
	[t10]=t6-dcd-tags.sh
)
# Enumeration first: the extent suites only mean something once the
# partition they hang off is shown to enumerate correctly.
ORDER="t1 t2 t3 t4 t5 t6 t8 t9 t10 t7"

# No args: run everything. Otherwise run only the named suites, e.g.
#   ./run-all.sh t2          # one suite
#   ./run-all.sh t5 t6       # a subset
SUITES="${*:-$ORDER}"
for s in $SUITES; do
	topo=${TOPO[$s]}
	if [ -z "$topo" ]; then
		echo "unknown suite '$s' (choices: $ORDER)" >&2
		exit 2
	fi
	if [ "$s" = t7 ]; then
		run_t7 "$SUITE_DIR/topos/$topo"
	else
		run_suite "$SUITE_DIR/topos/$topo" "$s"
	fi
done

echo "==================================================="
echo "suites failed: $TOTAL_FAIL (results in $OUT)"
exit $((TOTAL_FAIL != 0))
