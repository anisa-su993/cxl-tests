# CXL test suites

QEMU-driven validation of the Linux CXL stack. Two suites share one
harness:

| suite | what it covers |
|---|---|
| **`dcd/`** | Dynamic Capacity: DC partition enumeration, the DPA layout rules the driver enforces, extent add/release lifecycle, tagged extent groups, and what all of that surfaces through sysfs and DAX. |
| **`events/`** | The event log drain path, and the event interrupt itself, against a misbehaving device. |

Each suite owns its `run-all.sh`, `topos/` and `guest/run-tests.sh`;
`topo-lib.sh` at the top level is shared.

The DCD suites:

The harness boots a kernel built from the DCD series under an emulated
CXL topology, drives extents from the host over QMP, runs an in-guest
TAP driver over ssh, and collects TAP + dmesg. Nine suites cover the
enumeration contract (partition count, contiguity, static-capacity
shapes), the extent lifecycle, tag groups, capacity in use, and
host-wide tag uniqueness.

> **Scope.** **Enumeration** (t1–t4) and the **malformed-payload matrix**
> (t7) guard the prep series; t7 needs the fault-injection knobs on the
> `dcd-tests` QEMU branch (see "Fault injection" below). **Extents**
> (t5, t6, t8, t9, t10) exercise the add/release path that QEMU models well;
> t8, t9 and t10 need the release and tag-group semantics of the full series.

---

## What you need

This targets **out-of-tree work-in-progress branches** — it will not run
against a stock kernel or stock QEMU. Three moving parts:

| part | what it is |
|---|---|
| **kernel** | a `bzImage` built from the DCD series. The enumeration suites need only the prep series (through "cxl/core: Enforce partition order"); the extent and tag suites need the full series (extent handling, `dax_regionX/extentX.Y`, tag groups). |
| **QEMU** | a `qemu-system-x86_64` with DCD support: `cxl-type3` `num-dc-regions`/`volatile-dc-memdev`/`dc-regions-total-size`, and the `cxl-add-dynamic-capacity` / `cxl-release-dynamic-capacity` QMP commands. t6 additionally needs `cxl-release-dynamic-capacity-status`. |
| **guest image** | any small Debian/Ubuntu qcow2 used purely as a **userland**. |

> QEMU: `https://github.com/anisa-su993/qemu-anisa` — the topologies were
> written against `tag-support-cxl-2026-03-25-draft`, whose tip commit is
> the release-status QMP command t6 uses. Two fault-injection branches sit
> on top of it, one per suite, because neither set of knobs is upstream:
>
> - `dcd-tests` — malformed Get DC Configuration replies and the 256-byte
>   mailbox. **Run `dcd/` against this one**: t7 cannot run without it,
>   and t2 is a coverage test rather than a regression test.
> - `event-tests` — the four event knobs below. Run `events/`
>   against this one.

### The key simplification

The harness boots your kernel **directly** with QEMU `-kernel`, so the
guest image is only a root filesystem + userland. **Build all CXL/DAX
functionality into the `bzImage` (`=y`, not modules)** — the harness
installs no modules into the guest.

---

## Host requirements

- **KVM**: `/dev/kvm` accessible. The launcher uses `-cpu host
  -enable-kvm`; pure TCG works but needs a `launch_qemu` edit in
  `topo-lib.sh` and is much slower.
- **Packages** (Debian/Ubuntu names): `openssh-client`, `python3`,
  `iproute2` (for `ss`), and your QEMU build. To create the guest image:
  `libguestfs-tools` (`virt-customize`).
- An ssh keypair — the guest trusts your public key.

---

## Setup

### 1. Build QEMU

Build the branch above and sanity-check that it has the DCD knobs the
topologies use:

    $QEMU -device cxl-type3,help | grep -E 'num-dc-regions|volatile-dc-memdev'

Both should print. If they don't, your QEMU lacks DCD support.

### 2. Build the kernel

On top of a CXL-enabled config, built-in:

    CONFIG_CXL_BUS=y CONFIG_CXL_MEM=y CONFIG_CXL_REGION=y
    CONFIG_CXL_ACPI=y CONFIG_CXL_PCI=y CONFIG_CXL_PORT=y
    CONFIG_DEV_DAX=y CONFIG_DEV_DAX_CXL=y CONFIG_DEV_DAX_HMEM=y
    CONFIG_DYNAMIC_DEBUG=y       # REQUIRED: several assertions read
                                 # dyndbg output from dmesg

`CONFIG_DYNAMIC_DEBUG` is not optional here. Two assertions parse dmesg:
the DPA layout lines (`DPA(dynamic_ram_1): [mem ...]`) and the count of
Get DC Configuration mailbox commands. Without dyndbg those tests skip
or fail rather than silently passing.

### 3. Create the guest image

Any Debian/Ubuntu qcow2 that has a serial console, `sshd` accepting your
key as root, and DHCP on the first NIC (`enp0s2`):

    wget https://cloud.debian.org/images/cloud/bookworm/latest/\
debian-12-genericcloud-amd64.qcow2 -O cxl-test.qcow2

    export LIBGUESTFS_BACKEND=direct
    NETPLAN='network:\n  version: 2\n  ethernets:\n    enp0s2:\n      dhcp4: true\n'
    virt-customize -a cxl-test.qcow2 \
      --root-password password:root \
      --install openssh-server,pciutils \
      --ssh-inject root:file:$HOME/.ssh/id_ed25519.pub \
      --run-command 'systemctl enable ssh' \
      --run-command "printf '$NETPLAN' > /etc/netplan/50-enp0s2.yaml" \
      --run-command 'chmod 600 /etc/netplan/50-enp0s2.yaml'

The launcher passes `root=/dev/sda1`; set `ROOTDEV` if yours differs.
The guest bootloader is bypassed (`-kernel`), so this cmdline is what
counts, not the image's grub. Never set `net.ifnames=0` — predictable
naming is what keeps the NIC at `enp0s2`.

### 4. Point the harness at your builds

    export QEMU=$HOME/cxl/qemu/build/qemu-system-x86_64
    export KERNEL=/path/to/linux/arch/x86/boot/bzImage
    export IMG=/path/to/cxl-test.qcow2

---

## Run

    ./dcd/run-all.sh         # dynamic capacity
    ./events/run-all.sh      # event log and event interrupt

Boots each topology in turn (one QEMU at a time, ssh forwarded on
`127.0.0.1:$SSHPORT`), runs its suite, and collects TAP + dmesg under
`$RUNDIR/results/`. Exit status is 0 iff every suite passes.

    ./dcd/run-all.sh t2          # one suite
    ./dcd/run-all.sh t1 t2       # a subset, in the given order
    ./events/run-all.sh retry-required   # same shape

Valid names: `t1 t2 t3 t4 t5 t6 t7 t8 t9 t10` for `dcd/`; `sticky-status`,
`retry-required`, `bad-record-count`, `endless-records` and `irq-storm`
for `events/`.
Wall-clock is dominated by one guest boot per suite.

---

## Configuration

Environment variables read by `topo-lib.sh` / `run-all.sh`. Defaults in
parentheses.

**Paths and environment**

    QEMU          qemu-system-x86_64 binary   (~/cxl/qemu/build/...)
    KERNEL        bzImage to boot with -kernel (~/cxl/linux/arch/x86/boot/bzImage)
    IMG           guest rootfs image           (~/cxl/images/qemu-image-1.img)
    IMG_FORMAT    -drive format; empty auto-detects qcow2 vs raw      ()
    ROOTDEV       guest root partition         (/dev/sda1)
    SSH_KEY       ssh identity file; empty uses your default/agent  ()
    EXTRA_APPEND  extra kernel cmdline appended to BOOTARGS         ()
    SSHPORT       host-forwarded guest ssh port (27120)
    ACCEL         qemu accelerator             (kvm)
    CPU_MODEL     -cpu model                   (host)
    BOOT_TIMEOUT  seconds to wait for the guest (180)
    SMP           guest vcpus                  (4)
    MEM           -m argument, verbatim        (4G)
    BOOTARGS      full guest cmdline; replaces the default entirely
    RUNDIR        scratch: console.log, qmp-sock, pidfile, boot_id
                  (/tmp/cxl-tests)
    OUT           results dir: per-suite TAP + dmesg  (RUNDIR/results)

Without `/dev/kvm` access, `ACCEL=tcg CPU_MODEL=qemu64` works but boots
roughly ten times slower, so raise `BOOT_TIMEOUT` to match.

**Topology knobs** (consumed by `dcd/topos/*.sh`)

    VMEM_SIZE        volatile static capacity      (2G)
    PMEM_SIZE        persistent static capacity    (512M)
    DC_SIZE          total dynamic capacity        (per-topology)
    NUM_DC_REGIONS   DC partitions the device reports (per-topology)
    CFMW_SIZE        CFMWS window size             (8G)

The default static capacity is chosen so it ends on a 256M boundary:
2G + 512M = DPA `0xa0000000`, which is where DC partition 0 must begin.
If you change `VMEM_SIZE`/`PMEM_SIZE`, keep the sum 256M-aligned or the
device will not realize.

e.g. a one-off four-partition run on the basic topology:

    NUM_DC_REGIONS=4 DC_SIZE=2G ./dcd/topos/t1-dcd-basic.sh

---

## The DCD suites

### t1 — enumeration happy path (~9 checks)

    rp0 -- mem0     2G ram + 512M pmem static, 1 x 512M DC region

The baseline. Proves DCD enumerates, `dynamic_ram_1` appears with
non-zero size, Get DC Configuration is issued **exactly once**, the
partition begins exactly at the end of static capacity, nothing
disabled DCD, and a DC-backed region commits and brings up a
`dax_region` with no extents yet.

### t2 — eight DC partitions (~12 checks)

    rp0 -- mem0     same static capacity, 8 x 512M DC regions

The regression topology for *"validate only the DC partition Linux
configures"*. The device advertises eight partitions; the driver must
still issue **one** Get DC Configuration command, surface exactly one
`dynamic_ram_*` partition, size it at one region (512M) rather than the
whole 4G span, and never log anything about partitions 1–7.

Before the rework the driver looped until it had read every advertised
partition. On a small mailbox payload that took two commands — which is
why the "exactly once" assertion is the sharp one here. See the payload
note below to make this test maximally strong.

### t3 — volatile-only static capacity (~11 checks)

    rp0 -- mem0     2G ram, no pmem, 1 x 512M DC region

`cxl_configure_dcd()` compares the DC base against the end of *total
static capacity*, not the end of pmem. A device with no persistent
capacity is the case that tells those two apart: DC partition 0 must
land at `0x80000000`, and no static-capacity complaint may appear.

### t4 — no static capacity at all (~11 checks)

    rp0 -- mem0     no ram, no pmem, 1 x 512M DC region at DPA 0

The boundary case for the contiguity rule: with no static capacity, the
end of static capacity is DPA 0, so a DC partition based at 0 meets it
exactly — neither the overlap error nor the gap warning may fire. Also
the topology most likely to expose an ordering assumption in
`cxl_dpa_setup()`, since `part[0]` is dynamic rather than ram.

This is not a hypothetical shape: DCD-only devices exist.

### t5 — extent add/release lifecycle (~16 checks, 4 phases)

    rp0 -- mem0     2G ram + 512M pmem static, 1 x 2G DC region

Interleaved host/guest. The guest commits a DC region; the host adds two
16M extents over QMP; the guest asserts both surfaced under
`dax_regionX/extentX.Y` with `offset`, `length` and `uuid`, and that
lengths are 2M-block aligned. The host then releases one extent (one
must remain), then the other (none may remain, and the `dax_region` must
survive).

### t6 — tagged extent groups (~8 checks, 3 phases)

Same topology as t5. The host adds a two-extent group under one tag; the
guest asserts both surfaced and that they **share a uuid** — the group,
not the individual extent, is the unit the driver tracks. The host then
releases the whole group with a tag-based release and queries
`cxl-release-dynamic-capacity-status`; the guest asserts the group is
gone.

### t8 — release is all-or-nothing over tag groups (~30 checks, 10 phases)

Same topology as t5. The host adds a two-extent group under one tag and
then tries to take it apart the wrong ways: releasing one extent of the
two, releasing both with a null tag, and releasing the whole group in one
MORE-chained command with the extents named high DPA first. The guest
asserts the partial and untagged releases tear nothing down and are
refused in the log, and that the whole-group release succeeds regardless
of order. Two single-extent groups are then added under different tags
and released by one chain naming both.

The last three phases cover capacity in use. The host re-adds the group
and the guest builds a DAX device over it the way `daxctl create-device`
does: a write to the `dax_region`'s `create` adds a seed device, and
writing the tag to the seed's `uuid` claims the group. A tag-based
release must then tear nothing down: the DAX layer
is asked before any cache invalidation and refuses, the kernel logs the
deferral and sends no Release DC, so the device keeps the capacity for a
retry. The guest tears the DAX device down (`size` 0, then the region's
`delete`), which by itself returns nothing to the device; the host's
second tag-based release removes the group and is acked with exactly
one Release DC.

Needs the release semantics from the full DCD series ("Enforce tag-group
semantics" and the staged release chain); against the prep series alone
it fails from phase C onward by design.

### t9 — host-wide tag uniqueness across two devices (~24 checks, 5 phases)

    rp0 -- mem0     2G ram + 512M pmem static, 1 x 1G DC region  (sn 0x1)
    rp1 -- mem1     same, behind its own host bridge and window  (sn 0x2)

QEMU's root ports and host bridges expose a single HDM decoder, so two
regions on one memdev cannot both be routed; two devices, one region
each, still exercise the rule that a tag is unique across the host. The
host adds a one-extent group to region A and then offers the same tag
to region B. The guest asserts the second offer is refused with the
"already online on this host" message and, from the mailbox trace, that
both offers got an Add DC Response and no Release DC was sent: the
repeated tag is refused in the response itself, never accepted and
returned. The host confirms QEMU dropped the offer (a prescriptive
release of that range on mem1 must fail). A second tag is accepted in
region B, the first group is released from A by tag, and the first tag
is then offered to B again and must be accepted, since it left the
host-wide list with its group.

### t10 — responses split across the mailbox payload (~22 checks, 4 phases)

Same topology as t5. The `dcd-tests` QEMU branch drops the mailbox
payload to the spec minimum of 256 bytes, so an Add DC Response or
Release DC carries ten extents per payload and a Get DC Extent List read
returns six. The host adds a twelve-extent group under one tag; the guest
asserts the group surfaced whole and, from the mailbox trace, that the
Add DC Response went out as two payloads (the first with the More flag)
and nothing was released. The guest then reboots with the group still
accepted by the device, the way a host reboot leaves a real device,
creates the region again, and asserts the `cxl_dax_region` probe read
the list back in two payloads ("Got extent list 0-5 of 12" and "6-11 of
12"), recovered all twelve as one group under the same tag, and sent no
Add DC Response for them. Finally the host releases the group by tag and
the guest asserts the Release DC took two payloads.

Needs the `dcd-v2-tests` QEMU branch: two fixes, the Add DC Response
handler honouring the More flag (as fetched it drops the pending group
after the first payload and refuses the second) and the type3 reset
clearing the device DVSEC's Mem_Enable (as fetched a rebooted kernel
read the stale range registers and refused the endpoint); and one knob,
`CXL_TEST_EVENT_LOG_DEPTH`, which `run-all.sh` sets to 16 for this suite
because QEMU's event log overflows at eight records and a twelve-record
add chain would be aborted by the driver before any response went out.
The extent-list generation-number retry is not driven here: nothing
changes the list between the two reads.

### t7 — malformed Get DC Configuration payloads (16 cases, 54 checks)

    rp0 -- mem0     same static capacity, 8 x 512M DC regions, one field
                    of the Get DC Configuration reply corrupted per boot

The per-field validation matrix. Each case boots the t2 topology with one
`CXL_TEST_*` knob from the `dcd-tests` QEMU branch set in QEMU's
environment (see "Fault injection" below), so the device realizes
normally and only the outgoing payload is wrong. The guest asserts the
driver logged the message naming the bad field, whether `dynamic_ram_1`
configured, and that the memdev kept its static capacity either way.

Rejecting cases: block size not a power of two (including the 32-bit
truncation shape `0x100000040`) or not a multiple of 0x40; zero decode
length; decode length that overflows the 256M multiply, and one that
survives it but overflows the DPA total; base not 256M aligned; base
overlapping or leaving a gap above static capacity; a DSMAD handle wider
than 8 bits; zero available partitions; partition 0 reported unavailable.

Cases that must not reject: nine advertised partitions (clamped to eight),
partitions above 0 unavailable or malformed (only partition 0 is
validated).

`T7_CASES="numreg-zero dpa-overflow" ./dcd/run-all.sh t7` runs a subset;
the case names are the keys of `T7_ALL` in `dcd/run-all.sh`. Each case
is one guest boot, so the full matrix takes several minutes.

---

## The event suites

All four cover `cxl_event_thread()`, which drains every log named in the
Event Status register and repeats until that register reads zero. The
register is device-owned and read-only (CXL r3.2 8.2.9.3.1 Table 8-203),
so a device that mishandles it used to spin the thread forever.

The first three boot one misbehaving device, clear the guest log, inject
a single General Media event into the informational log over QMP, and then
assert what the driver did with that one interrupt. `irq-storm` is the
exception: it has no event to inject, and its evidence is boot-time dmesg,
so `run-all.sh` neither clears the log nor injects for it.

**They need QEMU fault-injection knobs** that are not upstream. They live
in `hw/cxl/cxl-events.c` on the `event-tests` branch, and are
read from the environment, so one build serves every suite:

    CXL_TEST_STICKY_EVENT_STATUS=1   cxl_event_delete_head() skips the
                                     cxl_event_set_status(..., false),
                                     so the bit survives a full drain
    CXL_TEST_EVENT_RETRY=1           cxl_event_get_records() and
                                     cxl_event_clear_records() return
                                     CXL_MBOX_RETRY_REQUIRED for every log
    CXL_TEST_BAD_RECORD_COUNT=1      cxl_event_get_records() reports 512
                                     records more than the payload it
                                     returned actually holds
    CXL_TEST_ENDLESS_RECORDS=1       cxl_event_clear_records() reports
                                     success without removing anything,
                                     so the log never drains
    CXL_TEST_EVENT_IRQ_STORM=1       a timer raises the informational
                                     log's MSI with every log empty, from
                                     shortly after the host sets the event
                                     interrupt policy until the host masks
                                     the vector

The topology scripts export the knob they need, so `run-all.sh` needs no
extra setup.

### sticky-status — status bit set with an empty log (3 checks)

The Montage c003 (FW 31.0001.04.600R) behaviour: records are retrieved,
cleared with RC 0, and a follow-up query reports an empty log, but the
status bit stays set. Asserts that the record is still reported and
cleared, that the driver names the stuck bit, and that the mailbox goes
quiet afterwards. Before the fix this ran at roughly 660k mailbox
commands per second on one pegged core.

### retry-required — Retry Required on every event command (4 checks)

The drain never completes because the device will not answer. Asserts
that Retry Required surfaces as `-EAGAIN` rather than the `-ENXIO` every
other return code collapses to, that the driver retries a bounded number
of times and then says so, and that it stops. The attempt count is
asserted exactly: one log bit set means one Get per attempt, so the
count is `CXL_EVENT_DRAIN_ATTEMPTS`.

### bad-record-count — more records claimed than returned (4 checks)

The device reports 512 records beyond the payload it just handed back.
The count indexes a flexible array in a buffer sized to the mailbox
payload, so an unvalidated count walks off the end of it, traces whatever
is there, and hands the same bytes back in Clear Event Records. Asserts
that the count is rejected before any record is read, that the driver
gives up on the log with `-EIO`, that nothing was cleared, and that it
stops.

### endless-records — a log that never drains (5 checks)

The device acknowledges Clear Event Records and removes nothing, so
every Get returns the same records. `cxl_mem_get_records_log()` loops
while the device keeps reporting them, and nothing bounded that: the
thread read, traced and re-cleared the same record forever.

Distinct from `sticky-status`, which lies about the Event Status
register and pins the *outer* loop. This one is honest about the
register and wrong about the log, so it pins the inner one.

The bound is asserted exactly — one Get and one Clear per pass, 128 of
each, `CXL_EVENT_LOG_MAX_PASSES` being the number the driver names when
it gives up. A bare failure here means the constant moved. Against a
kernel without the bound: 0/5, with the mailbox still busy.

### irq-storm — the event vector screams with every log empty (6 checks)

`cxl_event_thread()` is registered with no primary handler, so its
return is what feeds `threads_handled`, which is what `note_interrupt()`
uses to spot a screaming interrupt on a threaded handler. Returning
IRQ_HANDLED when the Event Status register named nothing to drain means
a device flooding its MSI vector is never detected, and the line is
shared.

QEMU raises the vector with every log empty until the kernel masks it,
or 400000 times if it never does. `note_interrupt()` wants 100000
interrupts before it will disable anything, so the suite asserts the
storm actually got that far, that the kernel reported `nobody cared`,
that the handler it named is `cxl_event_thread`, that the IRQ it
disabled is the memdev's, and that not one of those interrupts reached
the mailbox.

Nothing lighter discriminates: IRQ_NONE is otherwise invisible from the
guest. Against a kernel without the fix, checks 1-5 fail and the storm
runs to its ceiling with the vector still enabled.

---

## Fault injection

Stock QEMU builds every DC region from `num-dc-regions` and the backend
size, with a hardcoded 2 MiB block size, `decode_len == region_len`,
contiguous bases and equal sizes, and no way to emit a bad field. The
`dcd-tests` branch of `https://github.com/anisa-su993/qemu-anisa` adds a
test-only commit that reads these from QEMU's environment in
`cmd_dcd_get_dyn_cap_config()` and applies them to the outgoing payload
only:

    CXL_TEST_UNAVAIL=N    regions >= N report the all-zero (unavailable) record
    CXL_TEST_BASE=N:V     region N reports base V
    CXL_TEST_DECODE=N:V   region N reports decode length V, in 256M units
    CXL_TEST_LEN=N:V      region N reports length V
    CXL_TEST_BLKSIZE=N:V  region N reports block size V
    CXL_TEST_HANDLE=N:V   region N reports DSMAD handle V
    CXL_TEST_NUMREG=V     the reply advertises V available regions

The same commit drops `CXL_MAILBOX_PAYLOAD_SHIFT` to 8, the 256-byte spec
minimum. Eight partition records plus the trailing counts do not fit, so
the driver's multi-command read path is exercised: five records come back
in the first reply and three in the second, which is what t2's "only
partition 0 is validated" assertion runs against.

`CXL_TEST_NUMREG` only rewrites the count byte; the device still emits as
many records as it has regions, so "nine partitions" tests the driver's
clamp, not a device with a ninth record. QEMU caps `num-dc-regions` at
eight, so a real ninth record needs a further QEMU change.

## Running one suite by hand

`./<suite>/run-all.sh <name>` is the scripted path. For interactive work,
which leaves the guest running:

    ./dcd/topos/t5-dcd-extents.sh          # boots in background
    source topo-lib.sh
    wait_for_guest 180
    guest_scp dcd/guest/run-tests.sh root@localhost:/tmp/
    guest_ssh "bash /tmp/run-tests.sh t5"  # sets up the region
    dcd_add 0 0 $((16 * 1024 * 1024))      # add an extent from the host
    guest_ssh "bash /tmp/run-tests.sh t5b" # assert it surfaced
    # ... poke at the live guest here ...
    stop_qemu

Host-side extent helpers, all against `$DCD_PATH`
(`/machine/peripheral/mem0` by default):

    dcd_add     <region> <offset> <len> [tag]
    dcd_release <region> <offset> <len> [tag] [policy] [forced]
    dcd_status  <region> <tag>
    qmp_cmd     '<json>'

Offsets and lengths are bytes and must be 2M-block aligned. `policy` is
`prescriptive` (default) or `tag-based`; a tag-based release ignores the
offset/len and takes the tag.

---

## Debugging failures

| symptom | cause | fix |
|---|---|---|
| `launch failed`, QEMU printing `Property 'cxl-type3.num-dc-regions' not found` | QEMU lacks DCD support | build/point `QEMU` at the branch above |
| `launch failed`, `backend size is not multiple of region len` | `DC_SIZE` is not a multiple of `NUM_DC_REGIONS * 256M` | resize; QEMU requires each region 256M-aligned |
| `launch failed`, `DC region base not aligned` | static capacity does not end on a 256M boundary | fix `VMEM_SIZE + PMEM_SIZE` |
| `Bail out! no CXL memdev found` | CXL built as modules, or the device did not probe | rebuild `=y`; check `console.log` |
| `Bail out! no CXL memdev; kernel needs CONFIG_CXL_*=y` from an `events/` suite | same cause: the `bzImage` was built `=m`. The harness installs no modules, so there is no CXL bus at all in the guest | `grep -E '^CONFIG_CXL' .config`; rebuild `=y` |
| `irq-storm` fails with `peak vector saw 0 interrupts` | QEMU never fired: wrong branch, stale build, or the knob did not reach the process | `strings $QEMU \| grep CXL_TEST_EVENT_IRQ_STORM`; `tr '\0' '\n' < /proc/$(cat $RUNDIR/qemu.pid)/environ \| grep CXL_TEST` |
| `irq-storm` fails but the peak vector saw ~400000 interrupts | the storm worked; the kernel claimed every interrupt, so it lacks the IRQ_NONE fix | check the branch behind `KERNEL`, and that the `bzImage` postdates it |
| Kernel panic, `Unable to mount root fs on unknown-block(8,1)`, partition list shows `sda` but no `sda1` | `ROOTDEV` wrong for a whole-disk image | `export ROOTDEV=/dev/sda` **before** sourcing `topo-lib.sh` |
| "only partition 0 is validated" skips, or t7 skips its dev_dbg checks | dyndbg off | `CONFIG_DYNAMIC_DEBUG=y`; the cmdline already sets `cxl_core.dyndbg=+fplm` |
| t7 `launch failed`, or a case configures DCD that should not | QEMU lacks the `CXL_TEST_*` knobs | build the `dcd-tests` branch; `strings $QEMU \| grep CXL_TEST_NUMREG` |
| "begins at end of static capacity" skips | no DPA dyndbg lines | same as above, for `cxl_core` |
| extent counts are 0 in t5b | kernel has only the prep series | the extent suites need the full DCD series |
| `guest failed to come up`, console ends in `Unable to mount root fs` | wrong root device | set `ROOTDEV` |
| `guest failed to come up (or stale boot)` immediately | reused a running guest | `rm $RUNDIR/boot_id`, or `stop_qemu` first |

General:

- `$RUNDIR/results/<suite>.tap` and `<suite>.dmesg` per run.
- `$RUNDIR/console.log` — full serial console of the last boot.
- dyndbg is on for all cxl modules (see `BOOTARGS`), so every rejected
  partition and every DPA placement names itself in dmesg.

---

## Gotchas the harness already encodes

- **`memhp_default_state=online` is for the DCD suites only.** It is in the
  default `BOOTARGS` so dynamic capacity comes online without a manual
  step. Anything that creates regions repeatedly — ndctl's cxl suite
  against `cxl_test`, for instance — must override `BOOTARGS` to drop it:
  auto-onlining each region as System RAM consumes the root decoder's
  address window, and the next `cxl create-region` fails with
  `set_size failed: Numerical result out of range` (`-ERANGE` out of
  `alloc_free_mem_region()`). The failures land several tests later than
  the cause, so they look unrelated.
- **`cxl_test` needs a CXL host bridge to exist.** Booting `-machine
  q35,cxl=on` with no `pxb-cxl` and no `cxl-fmw` window page-faults in the
  page allocator when `cxl_test` loads. Give the guest a host bridge and a
  window even when the suite only uses mock devices.

- **Sysfs sizes are hex.** Partition `size`, extent `offset` and
  `length` are all `%#llx`. A raw `"0x0"` is not string-equal to `"0"`,
  so a naive non-zero check passes on a zero-sized partition. Everything
  numeric goes through `num()` in `guest/run-tests.sh`.
- **Enumeration assertions read probe-time dmesg.** The DPA layout lines
  and the Get DC Config commands are printed once, at probe. Clearing
  the log and then reading it finds nothing — so `run-all.sh` unbinds and
  rebinds `cxl_pci` to replay enumeration into a clean log.
- **The DC block size is 2 MiB on this QEMU**, not a device property.
  Extent offsets and lengths that are not multiples of it are rejected
  by the driver rather than surfaced.
- **`dax_region` survives extent release.** Only the `extentX.Y`
  children go away; asserting the region disappears is wrong.
- **Guest `memN` naming does not track QEMU device ids.** These
  topologies are single-device so it does not bite, but anything
  asymmetric must pin by BDF (`bdf_for_mem`).

## Emulation limits (can't be tested here)

- A device that actually returns more than eight partition records:
  QEMU caps `num-dc-regions` at eight, so only the advertised count can
  be pushed past it.
- Tag-based release needs the patched QEMU that carries extent tags
  through accept and release; the branch as fetched stores accepted
  extents with a null tag under `volatile-dc-memdev`, so a tag-based
  release matches nothing and t6's tag-based phases fail against it.
- Forced release: QEMU rejects `forced-removal`, so the kernel's forced
  release path (no refusal, no response) is covered only by the cxl_test
  ndctl suite.
- Recovery after a host crash (the `dax_region` driver reading extents
  the device still holds when it binds) needs the type3 reset fix on the
  `dcd-v2-tests` QEMU branch: as fetched, a reset leaves the device
  DVSEC's Mem_Enable set, the rebooted kernel reads the stale range
  registers ("Range register decodes outside platform defined CXL
  ranges", endpoint probe -6) and no region can be created. With the
  fix, t10 drives it through a guest reboot.
- No DCD event-interrupt coalescing behaviour: QEMU raises the event
  interrupt synchronously, so the driver's drain loop is exercised only
  in its trivial shape.

## Adding a suite

1. Copy a `dcd/topos/t*.sh`, adjust the backends and `num-dc-regions` (keep
   the e1000 first and the `-M cxl-fmw...` window last).
2. Add a `case` arm in that suite's `guest/run-tests.sh` using the `ok`/`fail`/
   `skip`/`check`/`expect_eq` helpers and the provisioning library
   (`create_dc_region`, `commit_region`, `destroy_region`,
   `dax_region_for`, `extents_in`).
3. Register it in that suite's `run-all.sh` `TOPO` map and `ORDER`.
4. For an interleaved host/guest suite, add phases (`tNb`, `tNc`) and
   drive the host half from `run_suite`'s `case`, as t5 and t6 do.

## Repository layout

    topo-lib.sh              QEMU launcher library, shared by both
                             suites: config knobs, boot args, ssh/scp/qmp
                             helpers, DCD extent helpers, event
                             injection, boot-id staleness guard
    dcd/topos/t*.sh          one topology per DCD suite (see The suites);
                             t7-dcd-fault.sh takes FAULT="CXL_TEST_X=V"
                             and boots one malformed reply
    dcd/guest/run-tests.sh   in-guest TAP driver; takes the suite/phase
    dcd/run-all.sh           orchestrator; also drives the host half of
                             the interleaved extent suites
    events/topos/*.sh        one topology per event suite
    events/guest/run-tests.sh
                             in-guest TAP driver for the event suites
    events/run-all.sh        orchestrator: boot, clear dmesg, inject one
                             event, assert what the driver did; irq-storm
                             skips the clear and the inject and waits for
                             the storm to resolve instead

## References

- **CXL r4.0** — §8.2.10.9.9 Dynamic Capacity commands (opcodes 48XXh);
  Table 8-345/8-346/8-347 (Get DC Configuration input, output, and the
  per-region record); §7.6.7.6.5/7.6.7.6.6 (Initiate Add/Release
  Dynamic Capacity, the FM-API operations QEMU's QMP commands model).
- **Linux** — `Documentation/driver-api/cxl/linux/cxl-driver.rst`, "DPA
  Partitions", for the layout rules t1–t4 assert and the split between
  what the spec mandates and what Linux chooses.
- `Documentation/ABI/testing/sysfs-bus-cxl` for
  `dax_regionX/extentX.Y/{offset,length,uuid}`.
