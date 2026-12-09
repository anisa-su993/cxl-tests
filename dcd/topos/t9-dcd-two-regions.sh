#!/bin/bash
# t9: two DCD memdevs, each behind its own host bridge and fixed memory
# window, so the guest can commit one DC region per device.  QEMU's root
# ports and host bridges expose a single HDM decoder, so two regions on
# one memdev cannot both be routed; two devices still exercise the
# host-wide tag uniqueness rule.  mem0 is sn=0x1, mem1 is sn=0x2.
CXL_TESTS_DIR="$(readlink -f "$(dirname "$0")/../..")"
NUM_DC_REGIONS=${NUM_DC_REGIONS:-1}
DC_SIZE=${DC_SIZE:-1G}
source "$CXL_TESTS_DIR/topo-lib.sh"
launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-object memory-backend-file,id=pmem0,mem-path=$RUNDIR/pmem0,size=$PMEM_SIZE,share=on \
	-object memory-backend-file,id=lsa0,mem-path=$RUNDIR/lsa0,size=1M,share=on \
	-object memory-backend-ram,id=dcmem0,size=$DC_SIZE \
	-object memory-backend-ram,id=vmem1,size=$VMEM_SIZE \
	-object memory-backend-file,id=pmem1,mem-path=$RUNDIR/pmem1,size=$PMEM_SIZE,share=on \
	-object memory-backend-file,id=lsa1,mem-path=$RUNDIR/lsa1,size=1M,share=on \
	-object memory-backend-ram,id=dcmem1,size=$DC_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,persistent-memdev=pmem0,lsa=lsa0,volatile-dc-memdev=dcmem0,num-dc-regions=$NUM_DC_REGIONS,sn=0x1 \
	-device pxb-cxl,bus_nr=222,bus=pcie.0,id=cxl.2 \
	-device cxl-rp,port=0,bus=cxl.2,id=rp1,chassis=0,slot=3 \
	-device cxl-type3,bus=rp1,id=mem1,volatile-memdev=vmem1,persistent-memdev=pmem1,lsa=lsa1,volatile-dc-memdev=dcmem1,num-dc-regions=$NUM_DC_REGIONS,sn=0x2 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k,cxl-fmw.1.targets.0=cxl.2,cxl-fmw.1.size=$CFMW_SIZE,cxl-fmw.1.interleave-granularity=4k
