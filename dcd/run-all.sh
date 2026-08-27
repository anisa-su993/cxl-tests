#!/bin/bash
# Host-side DCD test orchestrator: boots each topology, pushes the guest
# driver, runs the suite, collects TAP + dmesg. Exit 0 iff all suites
# pass.
#
# Enumeration suites (t1-t4, t7) are one guest call. The extent suites
# (t5, t6) interleave: the guest sets up a committed DC region, the host
# drives extents over QMP, and the guest is re-entered to assert what
# surfaced.
SUITE_DIR="$(dirname "$(readlink -f "$0")")"
CXL_TESTS_DIR="$(dirname "$SUITE_DIR")"
source "$CXL_TESTS_DIR/topo-lib.sh"
OUT=${OUT:-$RUNDIR/results}
mkdir -p "$OUT"
TOTAL_FAIL=0

MiB=$((1024 * 1024))

# guest_phase <suite> <tapfile> <append?>
# Runs one guest phase, tees TAP, returns the guest's exit status.
guest_phase() {
	local suite=$1 tap=$2 append=${3:-}
	if [ -n "$append" ]; then
		guest_ssh "bash /tmp/run-tests.sh $suite" | tee -a "$tap"
	else
		guest_ssh "bash /tmp/run-tests.sh $suite" | tee "$tap"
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

run_suite() { # run_suite <topo-script> <suite>
	local topo=$1 suite=$2 rc=0
	echo "=== $suite ($(basename "$topo")) ==="
	"$topo" || { echo "launch failed"; TOTAL_FAIL=$((TOTAL_FAIL+1)); return; }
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
				dcd_release 0 0 $((16 * MiB)) "" prescriptive true \
				| tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t5c "$OUT/$suite.tap" append || rc=1

			echo "--- t5 phase D: release the rest ---" | tee -a "$OUT/$suite.tap"
			host_ok "release extent 1" \
				dcd_release 0 $((32 * MiB)) $((16 * MiB)) "" prescriptive true \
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
				host_ok "add tagged extent (offset 0, 16M, tag grp1)" \
					dcd_add 0 0 $((16 * MiB)) grp1
				host_ok "add tagged extent (offset 32M, 16M, tag grp1)" \
					dcd_add 0 $((32 * MiB)) $((16 * MiB)) grp1
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t6b "$OUT/$suite.tap" append || rc=1

			echo "--- t6 phase C: release the group by tag ---" \
				| tee -a "$OUT/$suite.tap"
			{
				host_ok "tag-based release of grp1" \
					dcd_release 0 0 0 grp1 tag-based true
				echo "# release status for grp1: $(dcd_status 0 grp1 2>&1)"
			} | tee -a "$OUT/$suite.tap"
			sleep 3
			guest_phase t6c "$OUT/$suite.tap" append || rc=1
		fi
		;;
	*)
		guest_ssh "dmesg -C" >/dev/null 2>&1
		# Enumeration suites read dmesg for the DPA layout and the
		# Get DC Config command count, both emitted at probe. Clearing
		# the log first would erase them, so re-probe instead: unbind
		# and rebind cxl_pci to replay enumeration into a clean log.
		guest_ssh "dmesg -C; \
			   b=\$(basename \$(readlink -f /sys/bus/cxl/devices/mem0/../..)); \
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
	[t7]=t1-dcd-basic.sh
)
# Enumeration first: the extent suites only mean something once the
# partition they hang off is shown to enumerate correctly.
ORDER="t1 t2 t3 t4 t5 t6 t7"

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
	run_suite "$SUITE_DIR/topos/$topo" "$s"
done

echo "==================================================="
echo "suites failed: $TOTAL_FAIL (results in $OUT)"
exit $((TOTAL_FAIL != 0))
