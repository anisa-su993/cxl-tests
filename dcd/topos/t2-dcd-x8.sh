#!/bin/bash
# t2-dcd-x8.sh - eight DC partitions, only the first of which Linux maps
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G ram + 512M pmem static, 8 x 512M DC regions)
#
# The regression topology for "validate partition 0 only". Before that
# rework the driver validated all eight partitions, so a defect in one
# Linux never maps disabled DCD. All eight are still read to complete the
# enumeration -- on the 256 byte mailbox that takes two Get DC
# Configuration commands -- but only partition 0 is checked.
#
# 4G across 8 regions = 512M each, laid out contiguously from 0xa0000000.
CXL_TESTS_DIR="$(readlink -f "$(dirname "$0")/../..")"
NUM_DC_REGIONS=${NUM_DC_REGIONS:-8}
DC_SIZE=${DC_SIZE:-4G}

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
