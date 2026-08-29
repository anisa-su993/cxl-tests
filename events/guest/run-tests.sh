#!/bin/bash
# In-guest driver for the general CXL suites. TAP-ish output on stdout.
# Usage: run-tests.sh <suite>   (suite: sticky-status, retry-required, bad-record-count)
#
# Both suites are read from dmesg. run-all.sh clears the log, injects one
# event over QMP, waits for the event thread to settle, then calls this.
# Everything asserted below therefore belongs to that single interrupt.

SUITE=${1:-sticky-status}
PASS=0; FAIL=0; N=0

ok()   { N=$((N+1)); PASS=$((PASS+1)); echo "ok $N - $1"; }
fail() { N=$((N+1)); FAIL=$((FAIL+1)); echo "not ok $N - $1"; }
expect_eq() { # expect_eq <desc> <actual> <expected>
	if [ "$2" = "$3" ]; then ok "$1"; else fail "$1 (got '$2' want '$3')"; fi
}
has() { # has <desc> <pattern>
	if dmesg | grep -qF "$2"; then ok "$1"; else fail "$1 (no '$2' in dmesg)"; fi
}

# Get Event Records (0x0100) and Clear Event Records (0x0101) show up in
# dmesg through cxl_pci dyndbg, which topo-lib.sh puts on the cmdline.
mbox_count() { dmesg | grep -c "Sending command: $1"; }

# The thread is bounded, so the mailbox must go quiet. A device with a
# stuck status bit spun at ~660k commands/sec on real hardware, so any
# growth at all over a few seconds is the bug.
expect_quiet() {
	local before after
	before=$(mbox_count 0x0100)
	sleep 3
	after=$(mbox_count 0x0100)
	expect_eq "event thread stopped querying the log" "$after" "$before"
}

case $SUITE in
sticky-status)
	# The record itself must still be reported and cleared: giving up on
	# the status bit must not cost us the event that was actually there.
	has "record was drained (Clear Event Records sent)" "Sending command: 0x0101"
	has "driver reported the stuck status bit" \
	    "set with no records to read"
	expect_quiet
	;;
retry-required)
	# Retry Required arrives as -EAGAIN (-11) once cxl_event_retry_rc()
	# picks it back out of -ENXIO.
	has "Retry Required surfaced as -EAGAIN" \
	    "Failed to query event records : -11"
	has "driver gave up after the retry budget" \
	    "Event log drain failed: -11"
	# One log bit set, one Get per attempt, CXL_EVENT_DRAIN_ATTEMPTS of
	# them. Bare "not ok" here means the bound moved.
	expect_eq "drain was attempted 3 times" "$(mbox_count 0x0100)" "3"
	expect_quiet
	;;
bad-record-count)
	# The count is rejected before any record is read, so nothing is
	# traced and nothing is cleared.
	has "bad record count was rejected" "mismatch in"
	has "driver gave up on the log" "Event log drain failed: -5"
	if dmesg | grep -q "Sending command: 0x0101"; then
		fail "no records were cleared"
	else
		ok "no records were cleared"
	fi
	expect_quiet
	;;
*)
	echo "unknown suite '$SUITE'" >&2
	exit 2
	;;
esac

echo "# $SUITE: $PASS passed, $FAIL failed"
exit $((FAIL != 0))
