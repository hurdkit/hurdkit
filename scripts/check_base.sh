#!/usr/bin/env bash
# Verify that a qcow2 base image is a prepared offline base, without
# modifying it and without copying it.
#
#   check_base.sh <base.qcow2> [root_password]
#
# debugfs needs a raw disk image, so (like fsck_qcow2.sh) the image is
# served by qemu-nbd and exposed as a raw file by nbdfuse: debugfs then
# reads the partition through that file and no full-image conversion to
# a temporary raw copy is needed. The whole check is read-only:
# qemu-nbd is started with --read-only (it takes no write lock on the
# image, so a base image shared between checkouts can be verified while
# another checkout boots from it), nbdfuse only serves reads, and
# debugfs is used without -w. The verification itself is
# prepare_base.sh --check: it checks the GRUB serial-console settings,
# /etc/default/grub, the sshd drop-in and the root password hash in
# /etc/shadow.
#
# A raw image is checked directly, without the nbd detour.
#
# Exits 0 when the image is prepared, 1 otherwise. Use this before
# reusing a base image that the Makefile timestamps cannot vouch for,
# for example one copied or linked in from another checkout or machine.

set -euo pipefail

BASE_IMG="${1:?Usage: $0 <base.qcow2> [root_password]}"
ROOT_PASSWORD="${2:-${ROOT_PASSWORD:-hurdkit}}"
# The root filesystem is this partition of the disk image.
ROOT_PARTITION=2

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ ! -f "$BASE_IMG" ]]; then
    echo "Base image not found: $BASE_IMG" >&2
    exit 1
fi

for tool in qemu-img; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "$tool is required to verify a base image" >&2
        exit 1
    fi
done

# The image format is needed for qemu-nbd; the file name gives no hint.
# The format is parsed from the plain output instead of the JSON output,
# so that the script does not need jq. The qemu-img info call proves the
# image is readable; it does not modify it.
IMAGE_FORMAT="$(qemu-img info "$BASE_IMG" | sed -n 's/^file format: \(.*\)$/\1/p')"
if [[ -z "$IMAGE_FORMAT" ]]; then
    echo "Could not determine the format of $BASE_IMG" >&2
    exit 1
fi

if [[ "$IMAGE_FORMAT" == "raw" ]]; then
    # A raw image is the disk content already: check it in place.
    exec bash "$SCRIPT_DIR/prepare_base.sh" --check "$BASE_IMG" "$ROOT_PASSWORD"
fi

for tool in qemu-nbd nbdfuse; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "$tool is required to verify a $IMAGE_FORMAT base image without copying it" >&2
        exit 1
    fi
done

TMP_DIR="$(mktemp -d)"
MNT_DIR="$TMP_DIR/mnt"
SOCKET="$TMP_DIR/nbd.sock"
QEMU_NBD_PID=""
NBDFUSE_PID=""

# Stop a helper daemon without letting cleanup hang forever: SIGTERM
# first, then SIGKILL when the daemon ignores it (qemu-nbd can sit in a
# shutdown path as long as a client connection is still open).
stop_daemon() {
    local pid="$1"

    [[ -n "$pid" ]] || return 0
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 10); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.1
    done
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

# The FUSE daemon has to be stopped before its mount point can be
# removed. nbdfuse mounts a file, so the mount point is the file, not
# its directory. A lazy unmount is the fallback when the file is still
# open.
cleanup() {
    if [[ -n "$NBDFUSE_PID" ]]; then
        fusermount3 -u "$MNT_DIR/disk.raw" 2>/dev/null \
            || fusermount -u "$MNT_DIR/disk.raw" 2>/dev/null \
            || fusermount3 -uz "$MNT_DIR/disk.raw" 2>/dev/null \
            || fusermount -uz "$MNT_DIR/disk.raw" 2>/dev/null \
            || true
        stop_daemon "$NBDFUSE_PID"
    fi

    stop_daemon "$QEMU_NBD_PID"
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "$MNT_DIR"
DISK_FILE="$MNT_DIR/disk.raw"

# Serve the image read-only on a Unix socket. --read-only makes QEMU
# open it without a write lock and refuse writes at the NBD layer, so a
# shared base cannot be modified through this check even by accident.
qemu-nbd -k "$SOCKET" -r -f "$IMAGE_FORMAT" "$BASE_IMG" > "$TMP_DIR/qemu-nbd.log" 2>&1 &
QEMU_NBD_PID=$!

for _ in $(seq 1 50); do
    [[ -S "$SOCKET" ]] && break
    sleep 0.2
done

if [[ ! -S "$SOCKET" ]]; then
    echo "qemu-nbd did not create its socket" >&2
    cat "$TMP_DIR/qemu-nbd.log" >&2
    exit 1
fi

# Expose the served image as a file.
nbdfuse "$DISK_FILE" --unix "$SOCKET" > "$TMP_DIR/nbdfuse.log" 2>&1 &
NBDFUSE_PID=$!

for _ in $(seq 1 50); do
    [[ -f "$DISK_FILE" ]] && break
    sleep 0.2
done

if [[ ! -f "$DISK_FILE" ]]; then
    echo "nbdfuse did not create its file" >&2
    cat "$TMP_DIR/nbdfuse.log" >&2
    exit 1
fi

# The verification reads the root partition through the exposed raw
# file; prepare_base.sh --check itself scripts/partition.sh-based and
# read-only, so nothing writes to the image here. The failures it
# prints name the temporary disk file, so report the real image name.
if bash "$SCRIPT_DIR/prepare_base.sh" --check "$DISK_FILE" "$ROOT_PASSWORD"; then
    echo "OK: $BASE_IMG is a prepared base image (offline changes present, root password matches)"
    exit 0
fi
echo "NOT prepared: $BASE_IMG (see the FAIL lines above)" >&2
exit 1
