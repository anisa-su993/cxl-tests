#!/bin/bash
# t3-dcd-volatile-only.sh - static capacity with no pmem
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G ram static, no pmem, 1 x 512M DC region)
#
# cxl_configure_dcd() compares the first DC partition's base against the
# end of *total static capacity*, not against the end of pmem. A device
# with no persistent capacity is the case that tells the two apart: DC
# partition 0 must begin at 0x80000000 (end of ram), and the driver must
# not go looking for a pmem partition that does not exist.
DCD_TESTS_DIR="$(dirname "$(dirname "$(readlink -f "$0")")")"
source "$DCD_TESTS_DIR/topo-lib.sh"

NUM_DC_REGIONS=${NUM_DC_REGIONS:-1}
DC_SIZE=${DC_SIZE:-512M}

launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-object memory-backend-ram,id=dcmem0,size=$DC_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,volatile-dc-memdev=dcmem0,num-dc-regions=$NUM_DC_REGIONS,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
