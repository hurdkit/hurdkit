#!/usr/bin/env bash
# Zero the free blocks of an ext2 root filesystem on a copy of an image, so
# that the copy compresses well when it is published.
#
#   zero_free_space.sh <input-image> <output-image> [partition-number]
#
# The input image is never written to. The output is built in a temporary
# file next to it and moved into place only when every step succeeded, so
# a failure leaves no half-written output behind and a pre-existing output
# file is untouched. The output is a standalone image of the same format
# as the input: for a qcow2 input with a backing chain the chain is read
# through and flattened by qemu-img convert, and the output has no backing
# file. The output must therefore not be the input's backing file (that
# case is refused), and the input's chain must be intact to be read.
#
# Free ext2 blocks keep the bytes of deleted files. Publishing such an
# image verbatim (or converting it with cluster compression) carries that
# incompressible junk into every copy, which is what makes the published
# xz/qcow2 large. zerofree (from the zerofree package) overwrites every
# unallocated block with zeroes; the filesystem itself is unchanged, only
# the slack bytes of free blocks are cleared.
#
# Safety gates, in order:
#   1. the input must be a clean filesystem. e2fsck -fn
#      runs on the working copy before zerofree touches it, and the run
#      is refused unless it reports no errors (exit status 0). zerofree
#      itself does not check consistency: on a filesystem whose bitmaps
#      disagree with the inode table it happily zeroes blocks it was told
#      are free, including blocks that are in fact still in use. There is
#      no attempt to repair anything here; a dirty input is refused so
#      the caller can repair it first (scripts/fsck_qcow2.sh --repair).
#   2. zerofree runs on the working copy only.
#   3. e2fsck -fn runs again on the result and must be clean before the
#      output is published.
#
# Working copy: a raw input is copied. A qcow2 (or other) input is
# converted to raw with qemu-img convert -- that is also what flattens a
# backing chain -- zerofreed as raw, then converted back to the input's
# format. No FUSE mount and no loop device are needed, and no conversion
# to a persistent raw file happens elsewhere. With ZERO_QCOW2_COMPRESS=1
# a qcow2 output is written with compressed clusters (qemu-img -c).
#
# Usage: zero_free_space.sh <input-image> <output-image> [partition-number]
#
#   partition-number  partition holding the ext2 root filesystem
#                     (default 2, as in scripts/fsck_qcow2.sh)
#
# With ALL_DISK=1 in the environment the image is treated as one
# unpartitioned filesystem (as in scripts/fsck_qcow2.sh), and the
# partition number is ignored.
#
# Tools required on PATH: zerofree, e2fsck, qemu-img and, unless
# ALL_DISK=1, partx (util-linux). The hurdkit devShell provides all of
# them; see nix/flake.nix.

set -euo pipefail

IN_IMG="${1:?Usage: $0 <input-image> <output-image> [partition-number]}"
OUT_IMG="${2:?Usage: $0 <input-image> <output-image> [partition-number]}"
PART_NUM="${3:-2}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/partition.sh
source "$SCRIPT_DIR/partition.sh"

for tool in zerofree e2fsck qemu-img; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        case "$tool" in
            zerofree)
                echo "zerofree is required to zero free blocks (package: zerofree; the hurdkit devShell provides it)" >&2
                ;;
            *)
                echo "$tool is required to zero free blocks" >&2
                ;;
        esac
        exit 1
    fi
done
if [[ "${ALL_DISK:-0}" != "1" ]]; then
    if ! command -v partx >/dev/null 2>&1; then
        echo "partx is required to locate partition $PART_NUM (or set ALL_DISK=1 for an unpartitioned image)" >&2
        exit 1
    fi
fi

# The output lives next to the input only in the sense that both are
# resolved to absolute paths first; the temporary working files sit next
# to the output so that publishing is a rename within one filesystem.
IN_ABS="$(readlink -f "$IN_IMG")"
if [[ ! -f "$IN_ABS" ]]; then
    echo "Input image not found: $IN_IMG" >&2
    exit 1
fi
OUT_DIR="$(cd "$(dirname "$OUT_IMG")" && pwd)"
OUT_ABS="$OUT_DIR/$(basename "$OUT_IMG")"

# Writing the output over the input (or over a file the input is layered
# on) would destroy the image being read. The same file is caught by
# path and by inode; a backing file is caught by qemu-img info.
if [[ "$IN_ABS" == "$OUT_ABS" ]]; then
    echo "The input and output images must differ: $IN_IMG" >&2
    exit 2
fi
if [[ "$(stat -Lc '%d:%i' "$IN_ABS")" == "$(stat -Lc '%d:%i' "$OUT_ABS" 2>/dev/null || echo none)" ]]; then
    echo "The input and output images are the same file: $IN_IMG" >&2
    exit 2
fi

IMAGE_FORMAT="$(qemu-img info "$IN_ABS" | sed -n 's/^file format: \(.*\)$/\1/p')"
if [[ -z "$IMAGE_FORMAT" ]]; then
    echo "Could not determine the format of $IN_IMG" >&2
    exit 1
fi

BACKING_FILE="$(qemu-img info "$IN_ABS" | sed -n 's/^backing file: \(.*\)$/\1/p')"
if [[ -n "$BACKING_FILE" ]]; then
    # qemu-img prints the backing path as stored in the image, which may
    # be relative to the image's directory. Resolve it the same way.
    if [[ "$BACKING_FILE" != /* ]]; then
        BACKING_FILE="$(dirname "$IN_ABS")/$BACKING_FILE"
    fi
    if BACKING_ABS="$(readlink -f "$BACKING_FILE" 2>/dev/null)"; then
        if [[ "$BACKING_ABS" == "$OUT_ABS" ]] || \
           [[ "$(stat -Lc '%d:%i' "$BACKING_ABS" 2>/dev/null || echo none)" == "$(stat -Lc '%d:%i' "$OUT_ABS" 2>/dev/null || echo other)" ]]; then
            echo "The output $OUT_IMG is the backing file of $IN_IMG; refusing to overwrite it" >&2
            exit 2
        fi
    fi
fi

TMP_RAW=""
TMP_OUT=""
cleanup() {
    [[ -n "$TMP_RAW" ]] && rm -f "$TMP_RAW"
    [[ -n "$TMP_OUT" ]] && rm -f "$TMP_OUT"
    return 0
}
trap cleanup EXIT

# The raw working copy: the zerofree and e2fsck target. A raw input is
# copied; anything else is converted (which also flattens a chain).
TMP_RAW="$(mktemp -p "$OUT_DIR" .zero-free.XXXXXX.raw)"
if [[ "$IMAGE_FORMAT" == "raw" ]]; then
    cp "$IN_ABS" "$TMP_RAW"
else
    rm -f "$TMP_RAW"
    qemu-img convert -f "$IMAGE_FORMAT" -O raw "$IN_ABS" "$TMP_RAW"
fi

# Address the filesystem inside the raw working copy.
if [[ "${ALL_DISK:-0}" == "1" ]]; then
    FS_FILE="$TMP_RAW"
    TARGET_DESC="whole disk"
elif ! FS_FILE="$(partition_target "$TMP_RAW" "$PART_NUM")"; then
    echo "Partition $PART_NUM not found in $IN_IMG" >&2
    exit 1
else
    TARGET_DESC="partition $PART_NUM"
fi

# Gate 1: refuse a dirty filesystem. -fn changes nothing; the exit
# status is 0 only when the filesystem is clean. (scripts/fsck_qcow2.sh
# --check additionally tolerates status 1; here the stricter reading is
# taken on purpose, because zerofree trusts the bitmaps.)
set +e
e2fsck -fn "$FS_FILE"
FSCK_RC=$?
set -e
if [[ "$FSCK_RC" != "0" ]]; then
    echo "Refusing to zero free blocks: the filesystem in $TARGET_DESC of $IN_IMG is not clean (e2fsck status $FSCK_RC)" >&2
    echo "Repair it first, for example with: scripts/fsck_qcow2.sh --repair $IN_IMG $PART_NUM" >&2
    exit 1
fi

# Gate 2: zero the free blocks of the working copy.
zerofree "$FS_FILE"

# Gate 3: the result must still be clean.
set +e
e2fsck -fn "$FS_FILE"
FSCK_RC=$?
set -e
if [[ "$FSCK_RC" != "0" ]]; then
    echo "e2fsck failed on the zeroed filesystem (status $FSCK_RC); not publishing $OUT_ABS" >&2
    exit 1
fi

# Publish: convert back to the input's format when needed, then rename
# into place. The rename happens only after every step above succeeded.
if [[ "$IMAGE_FORMAT" == "raw" ]]; then
    mv -f "$TMP_RAW" "$OUT_ABS"
    TMP_RAW=""
else
    TMP_OUT="$(mktemp -p "$OUT_DIR" .zero-free.XXXXXX.out)"
    rm -f "$TMP_OUT"
    CONVERT_ARGS=()
    if [[ "$IMAGE_FORMAT" == "qcow2" && "${ZERO_QCOW2_COMPRESS:-0}" == "1" ]]; then
        CONVERT_ARGS=(-c)
    fi
    qemu-img convert -f raw -O "$IMAGE_FORMAT" "${CONVERT_ARGS[@]}" "$TMP_RAW" "$TMP_OUT"
    mv -f "$TMP_OUT" "$OUT_ABS"
    TMP_OUT=""
fi

trap - EXIT
cleanup
echo "Zeroed free blocks of $TARGET_DESC: $IN_ABS -> $OUT_ABS"
