#!/bin/bash
# t7-dcd-fault.sh - the t2 topology with one field of the Get DC
# Configuration reply malformed
#
#   pxb-cxl (cxl.1)
#     cxl-rp (rp0)
#       cxl-type3 (mem0: 2G ram + 512M pmem static, 8 x 512M DC regions)
#
# The malformation comes from the CXL_TEST_* environment knobs carried by
# the dcd-tests QEMU branch (hw/cxl/cxl-mailbox-utils.c,
# cmd_dcd_get_dyn_cap_config): the device realizes normally and only the
# outgoing payload is corrupted. Pass the knob as FAULT="VAR=VALUE"; an
# empty FAULT boots the clean baseline. One QEMU process per case, since
# the environment is fixed for the life of the process.
#
#   CXL_TEST_UNAVAIL=N    regions >= N report the all-zero (unavailable) record
#   CXL_TEST_BASE=N:V     region N reports base V
#   CXL_TEST_DECODE=N:V   region N reports decode length V (256M units)
#   CXL_TEST_LEN=N:V      region N reports length V
#   CXL_TEST_BLKSIZE=N:V  region N reports block size V
#   CXL_TEST_HANDLE=N:V   region N reports DSMAD handle V
#   CXL_TEST_NUMREG=V     reply advertises V available regions
CXL_TESTS_DIR="$(readlink -f "$(dirname "$0")/../..")"
NUM_DC_REGIONS=${NUM_DC_REGIONS:-8}
DC_SIZE=${DC_SIZE:-4G}

source "$CXL_TESTS_DIR/topo-lib.sh"
unset CXL_TEST_UNAVAIL CXL_TEST_BASE CXL_TEST_DECODE CXL_TEST_LEN \
      CXL_TEST_BLKSIZE CXL_TEST_HANDLE CXL_TEST_NUMREG
[ -n "${FAULT:-}" ] && export "$FAULT"
launch_qemu \
	-object memory-backend-ram,id=vmem0,size=$VMEM_SIZE \
	-object memory-backend-file,id=pmem0,mem-path=$RUNDIR/pmem0,size=$PMEM_SIZE,share=on \
	-object memory-backend-file,id=lsa0,mem-path=$RUNDIR/lsa0,size=1M,share=on \
	-object memory-backend-ram,id=dcmem0,size=$DC_SIZE \
	-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
	-device cxl-rp,port=0,bus=cxl.1,id=rp0,chassis=0,slot=2 \
	-device cxl-type3,bus=rp0,id=mem0,volatile-memdev=vmem0,persistent-memdev=pmem0,lsa=lsa0,volatile-dc-memdev=dcmem0,num-dc-regions=$NUM_DC_REGIONS,sn=0x1 \
	-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=$CFMW_SIZE,cxl-fmw.0.interleave-granularity=4k
