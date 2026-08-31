#!/bin/bash
# endless-records.sh - device acknowledges Clear Event Records but never
# removes anything, so the log always has records to report.
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G volatile)
#
# cxl_mem_get_records_log() loops while the device keeps reporting records,
# and until CXL_EVENT_LOG_MAX_PASSES nothing bounded that loop: a device
# whose log never drains kept the event thread reading, tracing and
# re-clearing the same records forever.
#
# Distinct from sticky-status, which is a device lying about the Event
# Status register in the *outer* loop. This one is honest about the
# register and wrong about the log, so it pins the inner loop instead.
#
# Requires a QEMU carrying the CXL_TEST_ENDLESS_RECORDS knob (see
# hw/cxl/cxl-events.c).
CXL_TESTS_DIR="$(readlink -f "$(dirname "$0")/../..")"
source "$CXL_TESTS_DIR/topo-lib.sh"

export CXL_TEST_ENDLESS_RECORDS=1
unset CXL_TEST_STICKY_EVENT_STATUS CXL_TEST_EVENT_RETRY \
      CXL_TEST_BAD_RECORD_COUNT CXL_TEST_EVENT_IRQ_STORM

launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
