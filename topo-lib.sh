#!/bin/bash
# topo-lib.sh - QEMU launch library shared by the cxl-tests suites
#
# Usage: source this file, then call launch_qemu with topology device args.
#        Guest reachable via: guest_ssh <cmd>
#        Extents driven from the host via: dcd_add / dcd_release / dcd_status

# Configuration (override by exporting before sourcing; see README).
QEMU=${QEMU:-$HOME/cxl/qemu/build/qemu-system-x86_64}
KERNEL=${KERNEL:-$HOME/cxl/linux/arch/x86/boot/bzImage}
IMG=${IMG:-$HOME/cxl/images/qemu-image-1.img}
ROOTDEV=${ROOTDEV:-/dev/sda1}	# guest root partition (match your image)
SSH_KEY=${SSH_KEY:-}		# ssh identity file; empty = default/agent
# -drive format. Left to QEMU it probes, warns, and restricts writes to
# block 0; detected from the image below unless set here.
IMG_FORMAT=${IMG_FORMAT:-}
EXTRA_APPEND=${EXTRA_APPEND:-}	# extra kernel cmdline appended to BOOTARGS
SSHPORT=${SSHPORT:-27120}
# KVM by default; ACCEL=tcg CPU_MODEL=qemu64 runs without /dev/kvm access,
# at maybe 10x the boot time.
ACCEL=${ACCEL:-kvm}
CPU_MODEL=${CPU_MODEL:-host}
# MEM is passed to -m as given, so it can carry maxmem/slots when the guest
# needs hotplug room, e.g. MEM="8G,maxmem=64G,slots=8" for cxl_test.
SMP=${SMP:-4}
MEM=${MEM:-4G}
RUNDIR=${RUNDIR:-/tmp/cxl-tests}
QMPSOCK=$RUNDIR/qmp-sock
CONSOLE_LOG=$RUNDIR/console.log
PIDFILE=$RUNDIR/qemu.pid

# Topology knobs, consumed by topos/*.sh. Static capacity is sized so it
# ends on a 256M boundary: 2G volatile + 512M pmem => DPA 0xa0000000, which
# is where DC partition 0 must begin.
VMEM_SIZE=${VMEM_SIZE:-2G}
PMEM_SIZE=${PMEM_SIZE:-512M}
DC_SIZE=${DC_SIZE:-4G}
NUM_DC_REGIONS=${NUM_DC_REGIONS:-1}
CFMW_SIZE=${CFMW_SIZE:-8G}

mkdir -p "$RUNDIR"

# NB: no net.ifnames=0 - the guest image's netplan matches enp0s2, so the
# e1000 must stay at 00:02.0 (first -device) with predictable naming.
#
# cxl_pci dyndbg is what makes "Sending command: 0x4800" appear in dmesg;
# several suites count those to prove the driver reads Get DC Configuration
# exactly once. Do not drop it.
BOOTARGS=${BOOTARGS:-"root=$ROOTDEV console=ttyS0 serial selinux=0 audit=0 \
ignore_loglevel rw memhp_default_state=online \
cxl_acpi.dyndbg=+fplm cxl_pci.dyndbg=+fplm cxl_core.dyndbg=+fplm \
cxl_mem.dyndbg=+fplm cxl_port.dyndbg=+fplm cxl_region.dyndbg=+fplm \
$EXTRA_APPEND"}

# img_format
# qcow2 starts with the magic "QFI\xfb"; anything else is treated as raw.
# Only these two matter here - the guest image is a rootfs, not a chain.
# Read as hex: a raw image starts with NULs, which command substitution
# strips with a warning.
img_format() {
	local magic
	if [ -n "$IMG_FORMAT" ]; then
		printf '%s' "$IMG_FORMAT"
		return
	fi
	magic=$(od -A n -t x1 -N 3 "$IMG" 2>/dev/null | tr -d ' \n')
	if [ "$magic" = "514649" ]; then
		printf 'qcow2'
	else
		printf 'raw'
	fi
}

# launch_qemu <device args...>
# Boots in background; console to $CONSOLE_LOG, qmp on $QMPSOCK.
launch_qemu() {
	stop_qemu
	rm -f "$CONSOLE_LOG"
	"$QEMU" -smp "$SMP" -m "$MEM" -cpu "$CPU_MODEL" \
		-drive file="$IMG",format="$(img_format)" \
		-kernel "$KERNEL" \
		-append "$BOOTARGS" \
		-machine q35,accel=$ACCEL,cxl=on \
		-device e1000,netdev=net0 \
		-netdev user,id=net0,hostfwd=tcp:127.0.0.1:$SSHPORT-:22 \
		"$@" \
		-qmp unix:$QMPSOCK,server,wait=off \
		-display none \
		-serial file:"$CONSOLE_LOG" \
		-pidfile "$PIDFILE" \
		-daemonize
}

stop_qemu() {
	local pid i
	if [ -f "$PIDFILE" ]; then
		pid=$(cat "$PIDFILE")
		kill "$pid" 2>/dev/null
		for i in $(seq 1 20); do
			kill -0 "$pid" 2>/dev/null || break
			sleep 0.5
		done
		kill -9 "$pid" 2>/dev/null
		rm -f "$PIDFILE"
	fi
	pkill -f "qemu-system-x86_64.*hostfwd=tcp:127.0.0.1:$SSHPORT" 2>/dev/null
	for i in $(seq 1 10); do
		ss -tln 2>/dev/null | grep -q ":$SSHPORT " || break
		sleep 0.5
	done
	true
}

guest_ssh() {
	ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
	    -o ConnectTimeout=5 -o LogLevel=ERROR \
	    ${SSH_KEY:+-i "$SSH_KEY"} -p "$SSHPORT" \
	    root@localhost "$@"
}

guest_scp() {
	scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
	    -o LogLevel=ERROR ${SSH_KEY:+-i "$SSH_KEY"} -P "$SSHPORT" "$@"
}

# wait_for_guest [timeout_sec]
# Guards against talking to a stale guest from a previous topology:
# the boot_id must differ from the one recorded by the last launch.
wait_for_guest() {
	local timeout=${1:-120} i=0 bid last=""
	[ -f "$RUNDIR/boot_id" ] && last=$(cat "$RUNDIR/boot_id")
	while [ $i -lt "$timeout" ]; do
		bid=$(guest_ssh cat /proc/sys/kernel/random/boot_id 2>/dev/null)
		if [ -n "$bid" ] && [ "$bid" != "$last" ]; then
			echo "$bid" > "$RUNDIR/boot_id"
			return 0
		fi
		sleep 2
		i=$((i + 2))
	done
	echo "guest failed to come up (or stale boot); console tail:" >&2
	tail -20 "$CONSOLE_LOG" >&2
	return 1
}

# qmp_cmd '<json>'  (simple one-shot qmp; requires python3)
# Prints the raw response line. Exit 1 if the response carries an "error".
qmp_cmd() {
	python3 - "$QMPSOCK" "$1" <<'EOF'
import json, socket, sys
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
f = s.makefile("rw")
f.readline()                       # greeting
f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush()
f.readline()
f.write(sys.argv[2] + "\n"); f.flush()
line = f.readline().strip()
print(line)
sys.exit(1 if '"error"' in line else 0)
EOF
}

# --- DCD extent helpers ----------------------------------------------
# The QOM path for a topology device id is /machine/peripheral/<id>.
# Offsets and lengths are bytes and must be block-size aligned; this
# QEMU branch hardcodes a 2M DC block size (cxl_create_dc_regions()).
DEV_PATH=${DEV_PATH:-/machine/peripheral/mem0}
DCD_PATH=${DCD_PATH:-$DEV_PATH}
# An untagged extent carries the null uuid.  Send it explicitly: the QEMU
# DCD branch as fetched parses the optional tag without a NULL check and
# dies on an omitted one (qmp_cxl_process_dynamic_capacity_prescriptive).
# With the patched QEMU a release whose tag is *omitted* puts each
# extent's own tag in its record, as a real device does; pass the word
# "none" as the tag to ask for that.  An explicit null uuid is sent as is.
NULL_TAG=00000000-0000-0000-0000-000000000000
# Every helper targets $DCD_PATH unless DCD_DEV names another device.  Use
# on_dev so the override also works through host_ok, which execs "$@":
#   on_dev /machine/peripheral/mem1 dcd_add 0 0 $((16 * MiB)) "$TAG"
DCD_BLOCK=${DCD_BLOCK:-$((2 * 1024 * 1024))}

on_dev() { # on_dev <qom path> <helper> <args...>
	local DCD_DEV=$1; shift
	"$@"
}

# dcd_add <region> <offset> <len> [tag]
# dcd_add_group <region> <tag> <off1> <len1> [<off2> <len2> ...]
#
# Add several extents as ONE tag group. The driver treats a single
# Add-DC command as one complete group (cxl/mem: Enforce tag-group
# semantics), so issuing one dcd_add per extent with a shared tag makes
# the second command a duplicate and it is correctly dropped with
# "tag already committed". A real group must arrive in one command.
dcd_add_group() {
	local region=$1 tag=${2:-$NULL_TAG}; shift 2
	python3 - "$QMPSOCK" "${DCD_DEV:-$DCD_PATH}" "$region" "$tag" "$@" <<'EOF'
import json, socket, sys
sock, path, region, tag, *pairs = sys.argv[1:]
extents = [{"offset": int(pairs[i]), "len": int(pairs[i + 1])}
           for i in range(0, len(pairs), 2)]
args = {"path": path, "host-id": 0, "selection-policy": "prescriptive",
        "region": int(region), "extents": extents}
if tag:
    args["tag"] = tag
s = socket.socket(socket.AF_UNIX); s.connect(sock)
f = s.makefile("rw"); f.readline()
f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
f.write(json.dumps({"execute": "cxl-add-dynamic-capacity",
                    "arguments": args}) + "\n"); f.flush()
line = f.readline().strip(); print(line)
sys.exit(1 if '"error"' in line else 0)
EOF
}

dcd_add() {
	local region=$1 off=$2 len=$3 tag=${4:-$NULL_TAG}
	python3 - "$QMPSOCK" "${DCD_DEV:-$DCD_PATH}" "$region" "$off" "$len" "$tag" <<'EOF'
import json, socket, sys
sock, path, region, off, ln, tag = sys.argv[1:7]
args = {"path": path, "host-id": 0, "selection-policy": "prescriptive",
        "region": int(region),
        "extents": [{"offset": int(off), "len": int(ln)}]}
if tag:
    args["tag"] = tag
s = socket.socket(socket.AF_UNIX); s.connect(sock)
f = s.makefile("rw"); f.readline()
f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
f.write(json.dumps({"execute": "cxl-add-dynamic-capacity",
                    "arguments": args}) + "\n"); f.flush()
line = f.readline().strip(); print(line)
sys.exit(1 if '"error"' in line else 0)
EOF
}

# dcd_release <region> <offset> <len> [tag] [policy] [forced]
# policy: prescriptive (default) | tag-based
# dcd_release_group <region> <tag> <off1> <len1> [<off2> <len2> ...]
#
# Prescriptive release naming several extents in ONE command. QEMU emits one
# DC event record per extent with CXL_DCD_EVENT_MORE set on all but the last
# (cxl_create_dc_event_records_for_extents), so this is how a MORE-chained
# release is produced. Pass an empty <tag> to release with a null tag.
dcd_release_group() {
	local region=$1 tag=${2:-$NULL_TAG}; shift 2
	[ "$tag" = none ] && tag=
	python3 - "$QMPSOCK" "${DCD_DEV:-$DCD_PATH}" "$region" "$tag" "$@" <<'EOF'
import json, socket, sys
sock, path, region, tag, *pairs = sys.argv[1:]
extents = [{"offset": int(pairs[i]), "len": int(pairs[i + 1])}
           for i in range(0, len(pairs), 2)]
args = {"path": path, "host-id": 0, "removal-policy": "prescriptive",
        "region": int(region), "forced-removal": False, "extents": extents}
if tag:
    args["tag"] = tag
s = socket.socket(socket.AF_UNIX); s.connect(sock)
f = s.makefile("rw"); f.readline()
f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
f.write(json.dumps({"execute": "cxl-release-dynamic-capacity",
                    "arguments": args}) + "\n"); f.flush()
line = f.readline().strip(); print(line)
sys.exit(1 if '"error"' in line else 0)
EOF
}

dcd_release() {
	local region=$1 off=$2 len=$3 tag=${4:-$NULL_TAG} policy=${5:-prescriptive} forced=${6:-false}
	[ "$tag" = none ] && tag=
	python3 - "$QMPSOCK" "${DCD_DEV:-$DCD_PATH}" "$region" "$off" "$len" "$tag" \
		 "$policy" "$forced" <<'EOF'
import json, socket, sys
sock, path, region, off, ln, tag, policy, forced = sys.argv[1:9]
args = {"path": path, "host-id": 0, "removal-policy": policy,
        "region": int(region), "forced-removal": forced == "true",
        "extents": []}
if policy == "prescriptive":
    args["extents"] = [{"offset": int(off), "len": int(ln)}]
if tag:
    args["tag"] = tag
s = socket.socket(socket.AF_UNIX); s.connect(sock)
f = s.makefile("rw"); f.readline()
f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
f.write(json.dumps({"execute": "cxl-release-dynamic-capacity",
                    "arguments": args}) + "\n"); f.flush()
line = f.readline().strip(); print(line)
sys.exit(1 if '"error"' in line else 0)
EOF
}

# dcd_status <region> <tag>  -> prints the ExtentStatus "status" string
dcd_status() {
	local region=$1 tag=$2
	python3 - "$QMPSOCK" "${DCD_DEV:-$DCD_PATH}" "$region" "$tag" <<'EOF'
import json, socket, sys
sock, path, region, tag = sys.argv[1:5]
s = socket.socket(socket.AF_UNIX); s.connect(sock)
f = s.makefile("rw"); f.readline()
f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
f.write(json.dumps({"execute": "cxl-release-dynamic-capacity-status",
                    "arguments": {"path": path, "host-id": 0,
                                  "region": int(region), "tag": tag}}) + "\n")
f.flush()
r = json.loads(f.readline())
if "error" in r:
    print("error:" + r["error"].get("desc", "")); sys.exit(1)
print(r.get("return", {}).get("status", ""))
EOF
}

# --- Event log helpers -----------------------------------------------
# inject_event [log]   log: informational (default) | warning | failure | fatal
# Adds one General Media event record, which sets the log's Event Status
# bit and raises the event interrupt.
inject_event() {
	local log=${1:-informational}
	python3 - "$QMPSOCK" "$DEV_PATH" "$log" <<'EOF'
import json, socket, sys
sock, path, log = sys.argv[1:4]
s = socket.socket(socket.AF_UNIX); s.connect(sock)
f = s.makefile("rw"); f.readline()
f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
f.write(json.dumps({"execute": "cxl-inject-general-media-event",
                    "arguments": {"path": path, "log": log, "flags": 0,
                                  "dpa": 0x1000, "descriptor": 0, "type": 0,
                                  "transaction-type": 0, "sub-type": 0}}) + "\n")
f.flush()
line = f.readline().strip(); print(line)
sys.exit(1 if '"error"' in line else 0)
EOF
}
