#!/bin/bash
# t5-dcd-extents.sh - topology for the extent add/release lifecycle
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G ram + 512M pmem static, 1 x 2G DC region)
#
# Same shape as t1, with a DC partition large enough to hold several
# extents at once so add/release ordering and partial release can be
# exercised. The host drives extents over QMP (dcd_add / dcd_release);
# the guest asserts what surfaces under dax_regionX/extentX.Y.
#
# Shared with t6, which uses the same layout for tag-group tests.
DCD_TESTS_DIR="$(dirname "$(dirname "$(readlink -f "$0")")")"
source "$DCD_TESTS_DIR/topo-lib.sh"

NUM_DC_REGIONS=${NUM_DC_REGIONS:-1}
DC_SIZE=${DC_SIZE:-2G}

launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-object memory-backend-file,id=pmem0,mem-path=$RUNDIR/pmem0,size=$PMEM_SIZE,share=on \
	-object memory-backend-file,id=lsa0,mem-path=$RUNDIR/lsa0,size=1M,share=on \
	-object memory-backend-ram,id=dcmem0,size=$DC_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,persistent-memdev=pmem0,lsa=lsa0,volatile-dc-memdev=dcmem0,num-dc-regions=$NUM_DC_REGIONS,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
