#!/bin/bash
# irq-storm.sh - device screams on its event interrupt with every
# log empty.
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G volatile)
#
# cxl_event_thread() used to return IRQ_HANDLED whether or not the Event
# Status register named a log to drain. It is registered with no primary
# handler, so its return is what feeds threads_handled, which is what
# note_interrupt() uses to spot a screaming interrupt on a threaded
# handler. Claiming every interrupt means a device flooding its MSI vector
# is never detected, and the line is shared.
#
# The storm starts a couple of seconds after the driver sets the event
# interrupt policy and runs until the kernel masks the vector, so it is
# over well before ssh is up: the evidence is boot-time dmesg, which
# run-all.sh does not clear for this suite. log_buf_len keeps it there.
#
# Requires a QEMU carrying the CXL_TEST_EVENT_IRQ_STORM knob (see
# hw/cxl/cxl-events.c).
export EXTRA_APPEND="${EXTRA_APPEND:-} log_buf_len=8M"
CXL_TESTS_DIR="$(readlink -f "$(dirname "$0")/../..")"
source "$CXL_TESTS_DIR/topo-lib.sh"

export CXL_TEST_EVENT_IRQ_STORM=1
unset CXL_TEST_STICKY_EVENT_STATUS CXL_TEST_EVENT_RETRY CXL_TEST_BAD_RECORD_COUNT

launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
