#!/bin/bash
# bad-record-count.sh - device reports more event records than the
# payload it just returned holds.
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G volatile)
#
# The count indexes a flexible array in a buffer sized to the mailbox
# payload, so an unvalidated count walks off the end of it, feeds whatever
# is there to the tracepoints, and hands the same bytes back to the device
# in Clear Event Records.
#
# Requires a QEMU carrying the CXL_TEST_BAD_RECORD_COUNT knob (see
# hw/cxl/cxl-events.c).
CXL_TESTS_DIR="$(readlink -f "$(dirname "$0")/../..")"
source "$CXL_TESTS_DIR/topo-lib.sh"

export CXL_TEST_BAD_RECORD_COUNT=1
unset CXL_TEST_STICKY_EVENT_STATUS CXL_TEST_EVENT_RETRY

launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
