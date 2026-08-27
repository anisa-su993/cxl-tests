#!/bin/bash
# sticky-status.sh - device leaves the Event Status bit set after
# the log has been drained, the Montage c003 (FW 31.0001.04.600R) behaviour
# that cxl_event_thread() used to spin on.
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G volatile)
#
# No dynamic capacity here: the loop is in the generic event drain path, so
# the informational log is enough to reach it.
#
# Requires a QEMU carrying the CXL_TEST_STICKY_EVENT_STATUS knob (see
# hw/cxl/cxl-events.c).
CXL_TESTS_DIR="$(readlink -f "$(dirname "$0")/../..")"
source "$CXL_TESTS_DIR/topo-lib.sh"

export CXL_TEST_STICKY_EVENT_STATUS=1
unset CXL_TEST_EVENT_RETRY

launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
