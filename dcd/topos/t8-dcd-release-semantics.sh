#!/bin/bash
# t8-dcd-release-semantics.sh - release is all-or-nothing over whole groups
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G ram + 512M pmem static, 1 x 2G DC region)
#
# Same topology as t5/t6.  Exercises the release-chain validation: a release
# must name entire tag groups, matched as a set, and anything else is refused
# without a Release-DC response so the device keeps the capacity.
#
# QEMU emits one DC event record per extent with CXL_DCD_EVENT_MORE set on
# all but the last, so a multi-extent prescriptive release is what produces a
# MORE-chained release.
CXL_TESTS_DIR="$(readlink -f "$(dirname "$0")/../..")"
NUM_DC_REGIONS=${NUM_DC_REGIONS:-1}
DC_SIZE=${DC_SIZE:-2G}

source "$CXL_TESTS_DIR/topo-lib.sh"
launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-object memory-backend-file,id=pmem0,mem-path=$RUNDIR/pmem0,size=$PMEM_SIZE,share=on \
	-object memory-backend-file,id=lsa0,mem-path=$RUNDIR/lsa0,size=1M,share=on \
	-object memory-backend-ram,id=dcmem0,size=$DC_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,persistent-memdev=pmem0,lsa=lsa0,volatile-dc-memdev=dcmem0,num-dc-regions=$NUM_DC_REGIONS,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
