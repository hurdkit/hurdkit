#!/usr/bin/env bash
# Boot the Hurd guest with two virtio-9p shares and run the two-share
# matrix (scripts/virtio_9p_multi_test.py).
#
# The guest gets two virtio-9p devices, one per shared host directory,
# each with its own mount tag.  The translator picks the device carrying
# the tag it was asked for, so the two shares stay separate; a driver
# that claimed the first matching device instead would put both
# translators on one device and kill the first one.
#
# The boot scaffolding (overlay, pidfile discipline, SSH probe, monitor
# socket, poweroff wait) lives in scripts/virtio_boot_lib.sh, shared with
# the other virtio harnesses.
#
# On failure QEMU is left running and the serial log is kept, so the
# guest can be inspected by hand.
#
# Environment:
#   SHARE0    first host directory to share (default img/share0)
#   SHARE1    second host directory to share (default img/share1)
#   TAG0      mount tag of the first fsdev (default share0)
#   TAG1      mount tag of the second fsdev (default share1)
#   SSH_HOST  address QEMU forwards the guest SSH port to (default 127.0.0.1)
#   SSH_PORT  forwarded SSH port (default 2222; "0" lets QEMU pick a free
#             port, which the script then discovers from the QEMU process)
#   REUSE     "1" run the matrix against the guest already listening on
#             SSH_PORT instead of booting a fresh overlay
#   VIRTIO_ADDR0 / VIRTIO_ADDR1
#             PCI slots of the two virtio-9p devices (defaults 0x5 and
#             0x7).  The slots sit on different interrupt lines, so the
#             two devices do not share one; slots ≡ 1 (mod 4) route
#             through PIRQ A, which this guest assigns to IRQ 10.
#   QEMU_EXTRA
#             Extra command-line arguments passed to QEMU.
#   BASE_IMG  Base image for the overlay (default img/hurd.packages.qcow2).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BASE_IMG="${BASE_IMG:-${REPO_ROOT}/img/hurd.packages.qcow2}"
SHARE0="${SHARE0:-${REPO_ROOT}/img/share0}"
SHARE1="${SHARE1:-${REPO_ROOT}/img/share1}"
TAG0="${TAG0:-share0}"
TAG1="${TAG1:-share1}"
SSH_PORT="${SSH_PORT:-2222}"
SSH_HOST="${SSH_HOST:-127.0.0.1}"
VIRTIO_ADDR0="${VIRTIO_ADDR0-0x5}"
VIRTIO_ADDR1="${VIRTIO_ADDR1-0x6}"
SSH_KEY_DIR="${SSH_KEY_DIR:-${REPO_ROOT}/img/keys}"
SSH_KEY="${SSH_KEY_DIR}/root_ed25519"
VIRTIO_DIR="${VIRTIO_DIR:-${HOME}/src/virtio}"
VIRTIO_9P_BIN="${VIRTIO_9P_BIN:-${VIRTIO_DIR}/virtio-9p}"
P9FS_BIN="${P9FS_BIN:-${REPO_ROOT}/3p/9pfs/9pfs}"

for f in "$BASE_IMG" "$SSH_KEY" "$VIRTIO_9P_BIN" "$P9FS_BIN"; do
    if [[ ! -f "$f" ]]; then
        echo "virtio-9p-multi-test: missing $f" >&2
        echo "  (for $BASE_IMG: make stage STAGE=packages VARIANT=img/hurd.packages.qcow2)" >&2
        exit 1
    fi
done

mkdir -p "$SHARE0" "$SHARE1"
printf 'share zero\n' > "$SHARE0/seed0.txt"
printf 'share one\n' > "$SHARE1/seed1.txt"
# A stale file from an earlier run would make the "the other share does
# not show it" assertions pass for the wrong reason.
rm -f "$SHARE0/from-guest0.txt" "$SHARE0/from-guest1.txt" \
      "$SHARE1/from-guest0.txt" "$SHARE1/from-guest1.txt"

TMP_DIR="${REPO_ROOT}/img/tmp"
mkdir -p "$TMP_DIR"
FAILED=0
REUSE="${REUSE:-0}"

VT_NAME="virtio-9p-multi-test"
VT_TMP_DIR="$TMP_DIR"
VT_QEMU_LOG="${TMP_DIR}/virtio-9p-multi-test-qemu.log"
VT_PIDFILE="${TMP_DIR}/virtio-9p-multi-test-qemu.pid"
VT_SSH_HOST="$SSH_HOST"
VT_SSH_PORT="$SSH_PORT"
VT_SSH_KEY="$SSH_KEY"
VT_BASE_IMG="$BASE_IMG"
VT_TRACE="v9fs_*"
VT_QEMU_EXTRA="${QEMU_EXTRA:-}"
VT_RERUN_HINT="rerun the matrix against it with: REUSE=1 make virtio-9p-multi-test"
source "$SCRIPT_DIR/virtio_boot_lib.sh"

vt_check_pidfile "$REUSE"
trap 'vt_cleanup "$FAILED" "$REUSE"' EXIT

echo "virtio-9p-multi-test: booting with two virtio-9p shares (tags $TAG0, $TAG1)..."
if [[ "$REUSE" == "1" ]]; then
    if ! vt_ssh_alive; then
        echo "virtio-9p-multi-test: REUSE=1 but no guest answers on port $VT_SSH_PORT" >&2
        exit 1
    fi
    echo "virtio-9p-multi-test: reusing the guest already running on port $VT_SSH_PORT"
else
    vt_make_overlay
    # Two fsdev/device pairs, one per share; the mount tag is what tells
    # the two devices apart in the guest.
    vt_boot \
        -fsdev local,id=virtfs0,path="$SHARE0",security_model=none \
        -device "virtio-9p-pci,fsdev=virtfs0,mount_tag=$TAG0,disable-legacy=off${VIRTIO_ADDR0:+,addr=$VIRTIO_ADDR0}" \
        -fsdev local,id=virtfs1,path="$SHARE1",security_model=none \
        -device "virtio-9p-pci,fsdev=virtfs1,mount_tag=$TAG1,disable-legacy=off${VIRTIO_ADDR1:+,addr=$VIRTIO_ADDR1}"
fi
SSH_PORT="$VT_SSH_PORT"

export SSH_HOST SSH_PORT SSH_KEY VIRTIO_9P_BIN P9FS_BIN SHARE0 SHARE1
export TAG0 TAG1 REUSE QEMU_LOG="$VT_QEMU_LOG" GDB="${GDB:-0}"

python3 "$SCRIPT_DIR/virtio_9p_multi_test.py" || FAILED=1

vt_wait_poweroff
echo "virtio-9p-multi-test: done."
