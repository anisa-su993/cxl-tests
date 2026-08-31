#!/bin/bash
# In-guest driver for the event suites. TAP-ish output on stdout.
# Usage: run-tests.sh <suite>
#   suite: sticky-status, retry-required, bad-record-count, irq-storm
#
# Every suite is read from dmesg. For the first three run-all.sh clears the
# log, injects one event over QMP, waits for the event thread to settle,
# then calls this, so everything asserted below belongs to that one
# interrupt. irq-storm is different: its storm runs during boot and is over
# before ssh is up, so the log is not cleared and the evidence is boot-time
# dmesg.

SUITE=${1:-sticky-status}
PASS=0; FAIL=0; N=0

# Stale from a previous suite: /tmp is on disk in the guest image.
rm -f /tmp/dmesg-pre-quiet.log

# Every suite needs a CXL memdev. Without one -- CXL built as modules,
# which this harness never installs into the guest -- there is no event
# thread to interrupt, and every assertion below fails as though the
# driver were broken. Bail out loudly instead.
if [ ! -d /sys/bus/cxl/devices ] || [ -z "$(ls -A /sys/bus/cxl/devices 2>/dev/null)" ]; then
	echo "Bail out! no CXL memdev; kernel needs CONFIG_CXL_*=y (the harness installs no modules)"
	exit 2
fi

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
# command at all over a few seconds is the bug.
#
# Clear the ring rather than diffing counts across it: a real spin fills
# the buffer, old lines scroll out, and the count plateaus at whatever
# fits -- which reads as quiet. Every suite calls this last, so nothing
# below depends on what is being discarded.
#
# Clearing the ring would also throw away the log run-all.sh collects for
# post-mortem, so snapshot it first and leave it where run-all.sh can
# find it.
DMESG_SNAPSHOT=/tmp/dmesg-pre-quiet.log
expect_quiet() {
	dmesg > "$DMESG_SNAPSHOT"
	dmesg -C >/dev/null
	sleep 3
	expect_eq "event thread stopped querying the log" "$(mbox_count 0x0100)" "0"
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
	# The message names the budget, so it distinguishes giving up after
	# the retries from failing once on something non-retryable -- both
	# used to print the same line.
	has "driver gave up after the retry budget" \
	    "Event log drain gave up after 3 attempts: -11"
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
endless-records)
	# The inner loop is bounded at CXL_EVENT_LOG_MAX_PASSES. Asserted
	# exactly: one Get and one Clear per pass, and the bound is the
	# number the driver names when it gives up.
	has "driver gave up on a log that never drains" \
	    "Still reporting records after 128 passes"
	has "the give-up reached the event thread" "Event log drain failed: -5"
	expect_eq "the log was read exactly 128 times" "$(mbox_count 0x0100)" "128"
	expect_eq "and cleared exactly 128 times" "$(mbox_count 0x0101)" "128"
	expect_quiet
	;;
irq-storm)
	# note_interrupt() wants 100000 interrupts before it will disable
	# anything, so first prove the storm actually got that far. A pass
	# on a vector that was never hammered means nothing.
	irq_line() { grep "^ *$1:" /proc/interrupts; }
	irq_count() { # sum the per-cpu columns; the trailing ones are names
		irq_line "$1" | awk '{s=0; for (i=2; i<=NF; i++) if ($i ~ /^[0-9]+$/) s+=$i; print s+0}'
	}

	# The disabled irq names itself, and it is the one to follow into
	# /proc/interrupts.
	irq=$(dmesg | sed -n 's/.*Disabling IRQ #\([0-9]\+\).*/\1/p' | tail -1)
	if [ -n "$irq" ]; then
		ok "the screaming vector was disabled (IRQ $irq)"
	else
		fail "the screaming vector was disabled (no 'Disabling IRQ #' in dmesg)"
	fi

	has "spurious interrupts were reported" "nobody cared"

	# __report_bad_irq() dumps the handler list right after the "nobody
	# cared" line; the threaded handler named there is what ties the
	# disabled vector to the CXL event path.
	if dmesg | grep -A40 "nobody cared" | grep -q "cxl_event_thread"; then
		ok "the disowned handler is cxl_event_thread"
	else
		fail "the disowned handler is cxl_event_thread"
	fi

	bdf=$(ls /sys/bus/pci/drivers/cxl_pci/ 2>/dev/null \
		| grep -E '^[0-9a-f]{4}:' | head -1)

	if [ -z "$irq" ]; then
		fail "IRQ belongs to the CXL memdev (nothing was disabled)"
	elif [ -n "$bdf" ] && irq_line "$irq" | grep -qF "$bdf"; then
		ok "IRQ $irq belongs to the CXL memdev ($bdf)"
	else
		fail "IRQ $irq belongs to the CXL memdev (got '$(irq_line "$irq")')"
	fi

	# Counted from the device's own vectors, not from the disabled irq:
	# when nothing was disabled this is the number that says whether the
	# storm happened at all. Zero means QEMU never fired (wrong branch,
	# stale build, or the knob never reached the process); a large count
	# means it fired and the kernel claimed every one of them.
	storm=0
	for v in $(grep -F "$bdf" /proc/interrupts 2>/dev/null | sed 's/ *\([0-9]\+\):.*/\1/'); do
		c=$(irq_count "$v")
		[ "${c:-0}" -gt "$storm" ] && storm=$c
	done
	if [ "$storm" -ge 99000 ]; then
		ok "the vector really was stormed ($storm interrupts)"
	else
		fail "the vector really was stormed (peak vector saw $storm interrupts)"
	fi

	# Every one of those interrupts found the Event Status register
	# empty, so none of them should have reached the mailbox. Probe
	# drains all four logs once unconditionally, hence the slack.
	if [ "$(mbox_count 0x0100)" -le 8 ]; then
		ok "the storm never reached the mailbox"
	else
		fail "the storm never reached the mailbox ($(mbox_count 0x0100) Get Event Records)"
	fi
	;;
*)
	echo "unknown suite '$SUITE'" >&2
	exit 2
	;;
esac

echo "# $SUITE: $PASS passed, $FAIL failed"
exit $((FAIL != 0))
