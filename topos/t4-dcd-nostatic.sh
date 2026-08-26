#!/bin/bash
# t4-dcd-nostatic.sh - dynamic capacity with no static capacity at all
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: no ram, no pmem, 1 x 512M DC region at DPA 0)
#
# The boundary case for the contiguity rule. With no static capacity the
# end of static capacity is DPA 0, so DC partition 0 based at 0 meets it
# exactly: neither the overlap error nor the gap warning should fire, and
# dynamic_ram_1 should be the device's only partition.
#
# This is also the topology most likely to expose an ordering assumption
# in cxl_dpa_setup() - part[0] is dynamic rather than ram.
DCD_TESTS_DIR="$(dirname "$(dirname "$(readlink -f "$0")")")"
source "$DCD_TESTS_DIR/topo-lib.sh"

NUM_DC_REGIONS=${NUM_DC_REGIONS:-1}
DC_SIZE=${DC_SIZE:-512M}

launch_qemu \
	-object memory-backend-ram,id=dcmem0,size=$DC_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-dc-memdev=dcmem0,num-dc-regions=$NUM_DC_REGIONS,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
