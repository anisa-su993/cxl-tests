#!/bin/bash
# Host-side orchestrator for the event suites.
#
# Both suites follow the same shape: boot a misbehaving device, clear the
# guest log, inject one event over QMP, let the event thread run, then ask
# the guest what landed in dmesg. Exit 0 iff all suites pass.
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

run_suite() { # run_suite <topo-script> <suite>
	local topo=$1 suite=$2 rc=0
	echo "=== $suite ($(basename "$topo")) ==="
	"$topo" || { echo "launch failed"; TOTAL_FAIL=$((TOTAL_FAIL+1)); return; }
	if ! wait_for_guest "${BOOT_TIMEOUT:-180}"; then
		echo "guest boot failed"; TOTAL_FAIL=$((TOTAL_FAIL+1)); return
	fi
	guest_scp "$SUITE_DIR/guest/run-tests.sh" root@localhost:/tmp/ >/dev/null

	# Clear first so the probe-time drain does not count against the
	# per-interrupt assertions, then inject.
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

	guest_ssh "bash /tmp/run-tests.sh $suite" | tee -a "$OUT/$suite.tap"
	rc=${PIPESTATUS[0]}

	guest_ssh "dmesg" > "$OUT/$suite.dmesg" 2>/dev/null
	[ "$rc" -ne 0 ] && TOTAL_FAIL=$((TOTAL_FAIL+1))
	stop_qemu
}

declare -A TOPO=(
	[sticky-status]=sticky-status.sh
	[retry-required]=retry-required.sh
	[bad-record-count]=bad-record-count.sh
)
ORDER="sticky-status retry-required bad-record-count"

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
