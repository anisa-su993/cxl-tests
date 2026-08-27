#!/bin/bash
# retry-required.sh - device answers Get and Clear Event Records with Retry
# Required for every log, so the drain never completes.
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G volatile)
#
# Exercises the other half of the bound: the driver must retry a handful of
# times and then give up, rather than either spinning or abandoning the log
# on the first error.
#
# Requires a QEMU carrying the CXL_TEST_EVENT_RETRY knob (see
# hw/cxl/cxl-events.c).
CXL_TESTS_DIR="$(readlink -f "$(dirname "$0")/../..")"
source "$CXL_TESTS_DIR/topo-lib.sh"

export CXL_TEST_EVENT_RETRY=1
unset CXL_TEST_STICKY_EVENT_STATUS

launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
