#!/bin/bash
# Host-side orchestrator for the event suites.
#
# Three of them follow one shape: boot a misbehaving device, clear the
# guest log, inject one event over QMP, let the event thread run, then ask
# the guest what landed in dmesg. irq-storm is the exception: it storms the
# event vector from boot, so it has nothing to inject and its evidence
# would be lost to a dmesg -C; it waits for the storm to resolve instead.
# Exit 0 iff all suites pass.
SUITE_DIR="$(dirname "$(readlink -f "$0")")"
CXL_TESTS_DIR="$(dirname "$SUITE_DIR")"
source "$CXL_TESTS_DIR/topo-lib.sh"
OUT=${OUT:-$RUNDIR/results}
mkdir -p "$OUT"
TOTAL_FAIL=0

# How long to let the event thread run before reading dmesg. The bounded
# loop finishes in milliseconds; this is slack for the interrupt and for
# the retry sleeps in the retry-required path.
SETTLE=${SETTLE:-5}

# irq-storm only. The storm is bounded in QEMU and normally finishes
# during boot, but ssh can be up first on a fast host. Best effort: if it
# never resolves, the guest assertions are the ones that report it.
STORM_TIMEOUT=${STORM_TIMEOUT:-90}

wait_for_storm() {
	local i=0
	while [ $i -lt "$STORM_TIMEOUT" ]; do
		guest_ssh "dmesg | grep -q 'Disabling IRQ #'" 2>/dev/null && return 0
		sleep 3
		i=$((i + 3))
	done
	return 1
}

run_suite() { # run_suite <topo-script> <suite>
	local topo=$1 suite=$2 rc=0
	echo "=== $suite ($(basename "$topo")) ==="
	"$topo" || { echo "launch failed"; TOTAL_FAIL=$((TOTAL_FAIL+1)); return; }
	if ! wait_for_guest "${BOOT_TIMEOUT:-180}"; then
		echo "guest boot failed"; TOTAL_FAIL=$((TOTAL_FAIL+1)); return
	fi
	guest_scp "$SUITE_DIR/guest/run-tests.sh" root@localhost:/tmp/ >/dev/null

	if [ "$suite" = irq-storm ]; then
		# Nothing to inject and nothing to clear: the storm ran
		# during boot and the report is boot-time dmesg.
		if wait_for_storm; then
			echo "ok host1 - the guest disabled a screaming vector" \
				| tee "$OUT/$suite.tap"
		else
			echo "# host1 - no 'Disabling IRQ #' after ${STORM_TIMEOUT}s" \
				| tee "$OUT/$suite.tap"
		fi
	else
		# Clear first so the probe-time drain does not count against
		# the per-interrupt assertions, then inject.
		guest_ssh "dmesg -C" >/dev/null 2>&1
		if ! inject_event informational >/dev/null; then
			echo "not ok host1 - inject event" | tee "$OUT/$suite.tap"
			TOTAL_FAIL=$((TOTAL_FAIL+1))
			stop_qemu
			return
		fi
		echo "ok host1 - injected general media event (informational log)" \
			| tee "$OUT/$suite.tap"
		sleep "$SETTLE"
	fi

	guest_ssh "bash /tmp/run-tests.sh $suite" | tee -a "$OUT/$suite.tap"
	rc=${PIPESTATUS[0]}

	# expect_quiet clears the ring, so prefer the snapshot it leaves
	# behind; suites that never call it just have the live ring.
	guest_ssh "cat /tmp/dmesg-pre-quiet.log 2>/dev/null; dmesg" \
		> "$OUT/$suite.dmesg" 2>/dev/null
	[ "$rc" -ne 0 ] && TOTAL_FAIL=$((TOTAL_FAIL+1))
	stop_qemu
}

declare -A TOPO=(
	[sticky-status]=sticky-status.sh
	[retry-required]=retry-required.sh
	[bad-record-count]=bad-record-count.sh
	[endless-records]=endless-records.sh
	[irq-storm]=irq-storm.sh
)
ORDER="sticky-status retry-required bad-record-count endless-records irq-storm"

# No args: run everything. Otherwise run only the named suites, e.g.
#   ./run-all.sh retry-required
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
