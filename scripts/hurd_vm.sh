#!/usr/bin/env bash
# Boot the Hurd VM from a throwaway qcow2 overlay of img/hurd.vm.qcow2.
#
# Two boot modes:
#   MODE=virtio    (default)  root disk on virtio-blk, network on
#                  virtio-net.  Boots the 'Debian GNU/Hurd virtio' grub
#                  entry (the image's default), exercising the
#                  virtio-blk bootstrap chain.
#   MODE=rumpdisk  root disk on IDE, network on e1000.  The stock
#                  Debian RumpDisk chain, used as the control boot.
#
# The boot entry is selected per mode by rewriting `set default' in the
# throwaway overlay's /boot/grub/grub.cfg: the shipped grub.cfg has
# timeout=0, so GRUB always boots the first entry and the menu cannot be
# used.  MODE=virtio needs no rewrite on a fresh overlay (the shipped
# default already boots the virtio entry); a reused overlay that a
# previous rumpdisk run mutated is rewritten back to entry 0.  The base
# image keeps timeout=0 and the virtio entry first.
#
# The overlay keeps the base image pristine.  SSH is forwarded through
# the guest's network device on a user-net backend in both modes.
#
# PCI slots (virtio mode) are pinned so the INTx lines stay stable:
# slots ≡ 1 (mod 4) route through PIRQ A, which gnumach assigns to
# IRQ 10 -- boot logs show virtio-blk at 0x5 landing on IRQ 10.
# virtio-net sits at 0x6, the balloon at 0x7.
#
# Environment:
#   NAME          guest name prefix for derived paths (default unset).
#                 When set, TMPIMG/MONITOR/PIDFILE/SERIAL_LOG default to
#                 img/tmp/<NAME>.{snapshot.qcow2,monitor.sock,pid,serial.log}
#                 so several guests can run side by side.
#   SSH_PORT      forwarded guest SSH port (default 3333)
#   SSH_HOST      ssh bind host (default 127.0.0.1)
#   BASE_IMG      base image for the overlay (default img/hurd.vm.qcow2)
#   TMPIMG        overlay path (default img/tmp/hurd.vm.snapshot.qcow2,
#                 or img/tmp/<NAME>.snapshot.qcow2 when NAME is set)
#   RAM_MB        guest memory in MiB (default 2048)
#   MODE          boot mode: virtio or rumpdisk (default virtio);
#                 may also be given as the first argument
#   REUSE         "1" boot against an existing overlay instead of recreating it
#   QEMU_EXTRA    extra QEMU arguments
#   HOSTFWDS      space-separated extra slirp forwards on net0, each
#                 "hostport:guestport" (tcp, bound to SSH_HOST), e.g.
#                 HOSTFWDS="17001:7000 17002:7001".  Appended to the
#                 SSH forward on the same -netdev, never a second slirp.
#   DAEMONIZE     "1" run QEMU detached (-daemonize -pidfile) with the
#                 serial console logged to SERIAL_LOG instead of the
#                 terminal; the script then returns after the optional
#                 WAIT_SSH probe.  (default off: foreground -nographic)
#   PIDFILE       qemu pidfile path (daemonized mode; default derived
#                 from NAME, else img/tmp/hurd-vm.pid)
#   SERIAL_LOG    serial log path (daemonized mode; default derived
#                 from NAME, else img/tmp/hurd-vm-serial.log)
#   MONITOR       QEMU monitor socket path (default derived from NAME,
#                 else img/tmp/hurd-vm-monitor.sock)
#   WAIT_SSH      when set, poll SSH (real login, retries) until the
#                 guest answers or the timeout expires, then print the
#                 ssh command.  Accepts "<n>s" (e.g. "15s"), "<n>m",
#                 or a bare number of seconds; "0"/empty disables.
#   AUX_DISK_SIZE_GB  when set, create a fresh qcow2 aux disk of this size
#                 in GiB next to the root snapshot, format it ext2 (no
#                 partition table) offline through qemu-nbd + nbdfuse, and
#                 attach it as a second virtio-blk device (virtio mode only).
#   AUX_REUSE     "1" keep the existing aux image instead of wiping it:
#                 it is fsck-repaired through the same path as the root
#                 snapshot, so content survives across boots
#   AUX_IMG       aux disk path (default img/tmp/hurd.vm.aux.qcow2)
#   AUX_SLOT      PCI slot of the aux virtio-blk device (default 0x9;
#                 keep it ≡ 1 mod 4 so it routes through PIRQ A / IRQ 10
#                 like the root disk at 0x5)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")"/.. && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && pwd)"

NAME="${NAME:-}"
SSH_PORT="${SSH_PORT:-3333}"
SSH_HOST="${SSH_HOST:-127.0.0.1}"
BASE_IMG="${BASE_IMG:-${REPO_ROOT}/img/hurd.vm.qcow2}"
TMP_DIR_EARLY="${REPO_ROOT}/img/tmp"
if [[ -n "$NAME" ]]; then
    TMPIMG="${TMPIMG:-${TMP_DIR_EARLY}/${NAME}.snapshot.qcow2}"
    MONITOR="${MONITOR:-${TMP_DIR_EARLY}/${NAME}-monitor.sock}"
    PIDFILE="${PIDFILE:-${TMP_DIR_EARLY}/${NAME}.pid}"
    SERIAL_LOG="${SERIAL_LOG:-${TMP_DIR_EARLY}/${NAME}-serial.log}"
else
    TMPIMG="${TMPIMG:-${TMP_DIR_EARLY}/hurd.vm.snapshot.qcow2}"
    MONITOR="${MONITOR:-${TMP_DIR_EARLY}/hurd-vm-monitor.sock}"
    PIDFILE="${PIDFILE:-${TMP_DIR_EARLY}/hurd-vm.pid}"
    SERIAL_LOG="${SERIAL_LOG:-${TMP_DIR_EARLY}/hurd-vm-serial.log}"
fi
RAM_MB="${RAM_MB:-2048}"
MODE="${1:-${MODE:-virtio}}"
REUSE="${REUSE:-0}"
QEMU_EXTRA="${QEMU_EXTRA:-}"
HOSTFWDS="${HOSTFWDS:-}"
DAEMONIZE="${DAEMONIZE:-0}"
WAIT_SSH="${WAIT_SSH:-}"
AUX_DISK_SIZE_GB="${AUX_DISK_SIZE_GB:-}"
AUX_REUSE="${AUX_REUSE:-0}"
AUX_IMG="${AUX_IMG:-${REPO_ROOT}/img/tmp/hurd.vm.aux.qcow2}"
AUX_SLOT="${AUX_SLOT:-0x9}"
CPU_NUM=1

SSH_KEY_DIR="${SSH_KEY_DIR:-${REPO_ROOT}/img/keys}"
SSH_KEY="${SSH_KEY_DIR}/root_p384"

TMP_DIR="${REPO_ROOT}/img/tmp"
mkdir -p "$TMP_DIR"

# Parse WAIT_SSH ("15s", "2m", bare seconds) into WAIT_SSH_SECS.
# Empty/"0" disables the probe.
WAIT_SSH_SECS=0
if [[ -n "$WAIT_SSH" && "$WAIT_SSH" != "0" ]]; then
    case "$WAIT_SSH" in
        *s) WAIT_SSH_SECS="${WAIT_SSH%s}" ;;
        *m) WAIT_SSH_SECS=$(( ${WAIT_SSH%m} * 60 )) ;;
        *)  WAIT_SSH_SECS="$WAIT_SSH" ;;
    esac
    if ! [[ "$WAIT_SSH_SECS" =~ ^[0-9]+$ ]]; then
        echo "hurd_vm: WAIT_SSH='$WAIT_SSH' is not a duration like 15s, 2m, or seconds" >&2
        exit 2
    fi
fi

# Build the hostfwd suffix for net0 from HOSTFWDS ("17001:7000 ...").
HOSTFWD_SUFFIX=""
for hf in $HOSTFWDS; do
    if ! [[ "$hf" =~ ^[0-9]+:[0-9]+$ ]]; then
        echo "hurd_vm: HOSTFWDS entry '$hf' is not hostport:guestport" >&2
        exit 2
    fi
    HOSTFWD_SUFFIX="${HOSTFWD_SUFFIX},hostfwd=tcp:${SSH_HOST}:${hf%%:*}:-:${hf##*:}"
done

# Daemonized runs detach QEMU (-daemonize) and log the serial console
# to a file; foreground runs keep -nographic on the terminal.
QEMU_CONSOLE_ARGS=(-nographic)
if [[ "$DAEMONIZE" == "1" ]]; then
    QEMU_CONSOLE_ARGS=(-daemonize -pidfile "$PIDFILE"
                       -serial "file:${SERIAL_LOG}"
                       -display none)
fi

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------
for f in "$BASE_IMG" "$SSH_KEY"; do
    if [[ ! -f "$f" ]]; then
        echo "hurd_vm: missing $f" >&2
        echo "  (build the image with: make img/hurd.vm.qcow2)" >&2
        exit 1
    fi
done

# ---------------------------------------------------------------------------
# Overlay: throwaway qcow2 backing on the base image
# ---------------------------------------------------------------------------
if [[ "$REUSE" != "1" ]]; then
    rm -f "$TMPIMG"
    qemu-img create -f qcow2 -b "$(readlink -f "$BASE_IMG")" -F qcow2 \
        "$TMPIMG" >/dev/null
    echo "hurd_vm: created temp image $TMPIMG -> $BASE_IMG"
    # The snapshot is throwaway, so repair it before boot instead of
    # letting the guest trip over the stale bitmaps of a previous run.
    bash "$SCRIPT_DIR/scripts/fsck_qcow2.sh" --repair "$TMPIMG"
fi

# ---------------------------------------------------------------------------
# Aux disk: a fresh ext2 disk attached as a second virtio-blk device.
# Only prepared when AUX_DISK_SIZE_GB is set; without it the VM boots with
# the root disk alone, exactly as before.
# ---------------------------------------------------------------------------
# mkfs.ext2 cannot write into a qcow2 file, so the same trick as
# fsck_qcow2.sh applies: qemu-nbd serves the image on a Unix socket and
# nbdfuse exposes the served content as a plain file; mkfs then writes
# through that file and every write lands in the qcow2.  The filesystem
# spans the whole disk without a partition table, which matches how the
# guest attaches a translator to the raw device node.
# Teardown for prepare_aux_disk (also its EXIT trap): unmount the nbdfuse
# view, stop its daemons, and remove the temp dir.  nbdfuse 1.x registers
# the mount at the PARENT directory of the virtual file, so the parent is
# the real mount point; the file path and the lazy unmount stay as
# fallbacks.  Killing the nbdfuse daemon also detaches the mount.
cleanup_aux() {
    if [[ -n "${AUX_DISK:-}" ]]; then
        fusermount3 -u "$(dirname "$AUX_DISK")" 2>/dev/null \
            || fusermount3 -u "$AUX_DISK" 2>/dev/null \
            || fusermount3 -uz "$(dirname "$AUX_DISK")" 2>/dev/null \
            || true
        [[ -n "${AUX_NFUSE_PID:-}" ]] && kill "$AUX_NFUSE_PID" 2>/dev/null || true
    fi
    [[ -n "${AUX_QNBD_PID:-}" ]] && kill "$AUX_QNBD_PID" 2>/dev/null || true
    rm -rf "${AUX_TMP:-}" 2>/dev/null || true
}

prepare_aux_disk() {
    if ! [[ "$AUX_DISK_SIZE_GB" =~ ^[1-9][0-9]*$ ]]; then
        echo "hurd_vm: AUX_DISK_SIZE_GB must be a positive integer, got '$AUX_DISK_SIZE_GB'" >&2
        exit 2
    fi
    for tool in qemu-img qemu-nbd nbdfuse mkfs.ext2; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "hurd_vm: $tool is required to prepare the aux disk" >&2
            exit 1
        fi
    done

    if [[ "$AUX_REUSE" == "1" && -f "$AUX_IMG" ]]; then
        echo "hurd_vm: reusing aux disk $AUX_IMG"
    else
        rm -f "$AUX_IMG"
        qemu-img create -f qcow2 "$AUX_IMG" "${AUX_DISK_SIZE_GB}G" >/dev/null
        echo "hurd_vm: created aux disk $AUX_IMG (${AUX_DISK_SIZE_GB} GiB), formatting ext2..."

        # State is global on purpose: the EXIT trap may fire after this
        # function returned, when its locals are gone.
        AUX_TMP="$(mktemp -d)"
        AUX_SOCK="$AUX_TMP/nbd.sock"
        AUX_DISK="$AUX_TMP/disk.raw"
        AUX_QNBD_PID=""
        AUX_NFUSE_PID=""
        trap cleanup_aux EXIT

        qemu-nbd -k "$AUX_SOCK" -f qcow2 "$AUX_IMG" > "$AUX_TMP/qemu-nbd.log" 2>&1 &
        AUX_QNBD_PID=$!
        for i in $(seq 1 50); do
            [[ -S "$AUX_SOCK" ]] && break
            sleep 0.2
        done
        if [[ ! -S "$AUX_SOCK" ]]; then
            echo "hurd_vm: qemu-nbd did not create its socket" >&2
            cat "$AUX_TMP/qemu-nbd.log" >&2
            exit 1
        fi

        nbdfuse "$AUX_DISK" --unix "$AUX_SOCK" > "$AUX_TMP/nbdfuse.log" 2>&1 &
        AUX_NFUSE_PID=$!
        for i in $(seq 1 50); do
            [[ -f "$AUX_DISK" ]] && break
            sleep 0.2
        done
        if [[ ! -f "$AUX_DISK" ]]; then
            echo "hurd_vm: nbdfuse did not create its file" >&2
            cat "$AUX_TMP/nbdfuse.log" >&2
            exit 1
        fi

        # -F: format a regular file; -O ^has_journal: match the Hurd root
        # image, whose ext2 has no journal (Hurd's ext2fs ignores it).
        mkfs.ext2 -q -F -O ^has_journal -L aux "$AUX_DISK"
        # Push the writes through nbdfuse and qemu-nbd into the qcow2 before
        # the daemons are stopped.
        sync "$AUX_DISK"

        cleanup_aux
        trap - EXIT
        echo "hurd_vm: aux disk formatted: $AUX_IMG"
    fi

    # The same fsck path as the root snapshot, over the whole
    # partition-less disk.  Two dirty states need it: an image left by a
    # hard VM kill, and a fresh mkfs whose final superblock write (the
    # one marking the fs clean) was lost when the qemu-nbd teardown
    # raced its writeback cache — the guest then refuses a writable
    # mount.  e2fsck -fn does not see the state flag, so only --repair
    # clears it; --repair also verifies the result.
    ALL_DISK=1 bash "$SCRIPT_DIR/scripts/fsck_qcow2.sh" --repair "$AUX_IMG"
}

if [[ -n "$AUX_DISK_SIZE_GB" ]]; then
    if [[ "$MODE" != "virtio" ]]; then
        echo "hurd_vm: AUX_DISK_SIZE_GB is only supported in virtio mode" >&2
        exit 2
    fi
    prepare_aux_disk
fi

# ---------------------------------------------------------------------------
# Inject the correct /etc/network/interfaces for the boot mode.
# The overlay image is shared between virtio and rumpdisk modes, but each
# mode needs a different primary network interface:
#   - virtio: /dev/vnet0 (served by /hurd/virtio-net --serve)
#   - rumpdisk: /dev/eth0 (served by devnode via gnumach device master)
# Configuring both causes ifup to bring up the first one successfully, then
# crash pfinet when trying to add the second one via fsysopts
# ("(ipc/mig) server died"), breaking SSH.
# ---------------------------------------------------------------------------
inject_interfaces() {
    local rmnt part_file tmpf dbgfs
    case "$MODE" in
        virtio)
            # cfg/network/interfaces already ships only /dev/vnet0; nothing to do.
            return 0
            ;;
        rumpdisk)
            echo "hurd_vm: injecting /etc/network/interfaces for rumpdisk mode (/dev/eth0)..."
            # Edit the filesystem offline with debugfs over the qemu-nbd +
            # nbdfuse raw view.  The fuse2fs mount is not used for writes:
            # fuse2fs buffers data in its own process (and daemonizes, so
            # its recorded PID is not the daemon), which silently loses
            # injected files when the teardown stops the daemons.
            rmnt="$(mktemp -d)"
            part_file="$(bash "$SCRIPT_DIR/scripts/mount_image.sh" --raw "$TMPIMG" "$rmnt")"
            tmpf="$(mktemp)"
            cat > "$tmpf" <<'EOF'
# This file describes the network interfaces available on your system
# and how to activate them. For more information, see interfaces(5).

# The loopback network interface
auto lo
iface lo inet loopback

# Primary interface for e1000/rumpdisk (MODE=rumpdisk).  /dev/eth0 is served
# by devnode -M /dev/net eth0 backed by gnumach's device master via netdde
# or a kernel e1000 driver.  QEMU exposes e1000 in scripts/hurd_vm.sh:boot_rumpdisk.
auto /dev/eth0
iface /dev/eth0 inet dhcp
EOF
            dbgfs="$(mktemp)"
            cat > "$dbgfs" <<DEBUGFS
rm /etc/network/interfaces
cd /etc/network
write $tmpf interfaces
sif interfaces mode 0100644
sif interfaces uid 0
sif interfaces gid 0
quit
DEBUGFS
            debugfs -w -f "$dbgfs" "$part_file" >/dev/null 2>&1 || true
            rm -f "$tmpf" "$dbgfs"
            if ! debugfs -R "cat /etc/network/interfaces" "$part_file" 2>/dev/null | grep -q '^auto /dev/eth0$'; then
                echo "hurd_vm: interfaces injection failed" >&2
                bash "$SCRIPT_DIR/scripts/unmount_image.sh" "$rmnt"
                rmdir "$rmnt" 2>/dev/null || true
                exit 1
            fi
            bash "$SCRIPT_DIR/scripts/unmount_image.sh" "$rmnt"
            rmdir "$rmnt" 2>/dev/null || true
            ;;
    esac
}

inject_interfaces

select_grub_entry() {
    # Point GRUB's default entry at the boot mode.  cfg/grub.cfg hardcodes
    # `set default="0"' and timeout=0, so the first entry always boots; the
    # overlay is the right place to override that for MODE=rumpdisk, whose
    # RumpDisk entry is second.  Entry order in cfg/grub.cfg:
    #   0 = Debian GNU/Hurd virtio, 1 = RumpDisk, 2 = recovery.
    # A fresh overlay inherits the shipped virtio default, so virtio mode
    # only rewrites a reused overlay that a previous rumpdisk run left at
    # entry 1.  Editing the base image would desync it from cfg/grub.cfg,
    # so only the throwaway overlay is touched.
    local rmnt part_file tmpf dbgfs want
    if [[ "$MODE" == rumpdisk ]]; then
        want=1
    elif [[ "$REUSE" == 1 ]]; then
        want=0
    else
        # Fresh overlay: the shipped default already selects virtio.
        return 0
    fi
    echo "hurd_vm: selecting grub entry $want ($MODE) on the overlay..."
    rmnt="$(mktemp -d)"
    part_file="$(bash "$SCRIPT_DIR/scripts/mount_image.sh" --raw "$TMPIMG" "$rmnt")"
    tmpf="$(mktemp)"
    if ! debugfs -R "dump /boot/grub/grub.cfg $tmpf" "$part_file" >/dev/null 2>&1 \
        || [[ ! -s "$tmpf" ]]; then
        echo "hurd_vm: cannot read /boot/grub/grub.cfg from the overlay" >&2
        bash "$SCRIPT_DIR/scripts/unmount_image.sh" "$rmnt"
        rmdir "$rmnt" 2>/dev/null || true
        exit 1
    fi
    sed -i -e "s/^\([[:space:]]*\)set default=\"[0-9]\+\"$/\1set default=\"$want\"/" "$tmpf"
    dbgfs="$(mktemp)"
    cat > "$dbgfs" <<DEBUGFS
rm /boot/grub/grub.cfg
cd /boot/grub
write $tmpf grub.cfg
sif grub.cfg mode 0100644
quit
DEBUGFS
    debugfs -w -f "$dbgfs" "$part_file" >/dev/null 2>&1 || true
    rm -f "$tmpf" "$dbgfs"
    if ! debugfs -R "cat /boot/grub/grub.cfg" "$part_file" 2>/dev/null \
        | grep -q "^[[:space:]]*set default=\"$want\"$"; then
        echo "hurd_vm: grub entry selection failed" >&2
        bash "$SCRIPT_DIR/scripts/unmount_image.sh" "$rmnt"
        rmdir "$rmnt" 2>/dev/null || true
        exit 1
    fi
    bash "$SCRIPT_DIR/scripts/unmount_image.sh" "$rmnt"
    rmdir "$rmnt" 2>/dev/null || true
}

select_grub_entry

boot_virtio() {
    echo "hurd_vm: virtio mode: virtio-blk root + virtio-net (SSH on $SSH_HOST:$SSH_PORT)..."
    local aux_args=( )
    if [[ -n "$AUX_DISK_SIZE_GB" ]]; then
        echo "hurd_vm: aux disk $AUX_IMG on virtio-blk slot $AUX_SLOT"
        aux_args=(
            -drive "if=none,id=vd1,file=$AUX_IMG,format=qcow2,cache=writeback"
            -device "virtio-blk-pci,drive=vd1,disable-legacy=off,addr=$AUX_SLOT"
        )
    fi
    qemu-system-x86_64 \
        -enable-kvm -cpu host \
        -smp $CPU_NUM -m "${RAM_MB}M" \
        -netdev "user,id=net0,hostfwd=tcp:${SSH_HOST}:${SSH_PORT}-:22${HOSTFWD_SUFFIX}" \
        -device "virtio-net-pci,netdev=net0,disable-legacy=off,addr=0x6" \
        -drive "if=none,id=vd0,file=$TMPIMG,format=qcow2,cache=writeback" \
        -device "virtio-blk-pci,drive=vd0,disable-legacy=off,addr=0x5" \
        -device "virtio-balloon-pci,disable-legacy=off,addr=0x7" \
        "${aux_args[@]}" \
        -monitor unix:"${MONITOR}",server,nowait \
        ${QEMU_EXTRA:+$QEMU_EXTRA} \
        "${QEMU_CONSOLE_ARGS[@]}"
}

boot_rumpdisk() {
    echo "hurd_vm: rumpdisk mode: IDE root + e1000 (SSH on $SSH_HOST:$SSH_PORT)..."
    qemu-system-x86_64 \
        -enable-kvm -cpu host \
        -smp $CPU_NUM -m "${RAM_MB}M" \
        -drive "file=$TMPIMG,if=ide,cache=writeback" \
        -netdev "user,id=net0,hostfwd=tcp:${SSH_HOST}:${SSH_PORT}-:22${HOSTFWD_SUFFIX}" \
        -device "e1000,netdev=net0" \
        -monitor unix:"${MONITOR}",server,nowait \
        ${QEMU_EXTRA:+$QEMU_EXTRA} \
        "${QEMU_CONSOLE_ARGS[@]}"
}

# Poll until a real SSH login succeeds or WAIT_SSH_SECS expires.
# A bare TCP connect succeeds as soon as QEMU binds the hostfwd port,
# long before sshd answers, so each attempt is a full ssh with a short
# budget (same discipline as scripts/virtio_boot_lib.sh vt_ssh_alive).
wait_ssh() {
    local deadline=$(( SECONDS + WAIT_SSH_SECS ))
    local attempt=0
    echo "hurd_vm: waiting up to ${WAIT_SSH_SECS}s for SSH on ${SSH_HOST}:${SSH_PORT}..."
    while (( SECONDS < deadline )); do
        attempt=$(( attempt + 1 ))
        if ssh -i "$SSH_KEY" -p "$SSH_PORT" \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -o BatchMode=yes -o LogLevel=ERROR -o IdentitiesOnly=yes \
            -o PasswordAuthentication=no -o ConnectTimeout=3 \
            root@"$SSH_HOST" true 2>/dev/null; then
            echo "hurd_vm: SSH ready: ssh -i ${SSH_KEY} -p ${SSH_PORT} root@${SSH_HOST}"
            return 0
        fi
        sleep 2
    done
    echo "hurd_vm: timed out after ${WAIT_SSH_SECS}s waiting for SSH on ${SSH_HOST}:${SSH_PORT}" >&2
    if [[ "$DAEMONIZE" == "1" ]]; then
        echo "hurd_vm: serial log: ${SERIAL_LOG} (pidfile: ${PIDFILE})" >&2
    fi
    return 1
}

case "$MODE" in
    virtio)   boot_virtio ;;
    rumpdisk) boot_rumpdisk ;;
    *)
        echo "hurd_vm: unknown mode '$MODE' (use virtio or rumpdisk)" >&2
        exit 2
        ;;
esac

if [[ "$WAIT_SSH_SECS" -gt 0 ]]; then
    wait_ssh
fi
