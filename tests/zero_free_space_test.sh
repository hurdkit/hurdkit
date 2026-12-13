#!/usr/bin/env bash
# Fixture test for scripts/zero_free_space.sh.
#
# Builds tiny self-generated ext2 images (whole-disk and partitioned) in a
# scratch directory with mke2fs/debugfs only: no mounts, no root, no real
# images. Each fixture carries a kept sentinel file and a victim file that is
# written and then deleted, so the deleted bytes sit in free blocks until the
# script under test zeroes them on a copy.
#
# Needs the hurdkit devShell host tools on PATH: bash, coreutils, mke2fs,
# debugfs, e2fsck, dumpe2fs (unused), partx, sfdisk, qemu-img, xz, zerofree,
# python3 (block scan only).
#
# Usage: bash tests/zero_free_space_test.sh
# Exit status is 0 only when every check passes.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ZERO="$REPO_ROOT/scripts/zero_free_space.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAILURES=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }
expect_rc0() {
    local desc="$1" rc="$2"
    if [[ "$rc" == "0" ]]; then pass "$desc"; else fail "$desc (rc=$rc)"; fi
}
expect_rcnz() {
    local desc="$1" rc="$2"
    if [[ "$rc" != "0" ]]; then pass "$desc"; else fail "$desc (rc=0, wanted failure)"; fi
}
expect_eq() {
    local desc="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then pass "$desc"; else fail "$desc (got '$got', want '$want')"; fi
}
expect_lt() {
    local desc="$1" got="$2" want="$3"
    if [[ "$got" -lt "$want" ]]; then pass "$desc"; else fail "$desc (got $got, want < $want)"; fi
}
expect_le() {
    local desc="$1" got="$2" want="$3"
    if [[ "$got" -le "$want" ]]; then pass "$desc"; else fail "$desc (got $got, want <= $want)"; fi
}

# Count how many of the victim file's 1 KiB blocks appear verbatim in $1.
# A whole-file substring search is not enough: the victim's blocks need not
# stay contiguous, so blocks are compared by hash.
victim_blocks_present() {
    python3 - "$1" "$2" <<'PY'
import hashlib, sys
img = open(sys.argv[1], "rb").read()
victim = open(sys.argv[2], "rb").read()
present = {hashlib.sha256(img[i:i + 1024]).digest()
           for i in range(0, len(img) - 1023, 1024)}
print(sum(1 for i in range(0, len(victim) - 1023, 1024)
          if hashlib.sha256(victim[i:i + 1024]).digest() in present))
PY
}

sha256_of() { sha256sum "$1" | cut -d' ' -f1; }

xz_size() { xz -9 -c "$1" | wc -c; }

# Extract /sentinel.bin from the filesystem addressed by $1 (a file, or
# file?offset=N) to $2 and print its sha256.
sentinel_sha() {
    debugfs -R "dump /sentinel.bin $2" "$1" >/dev/null 2>&1
    sha256_of "$2"
}

HOST="$TMP/host"
mkdir -p "$HOST"
head -c 1048576 /dev/urandom > "$HOST/sentinel.bin"
head -c 16777216 /dev/urandom > "$HOST/victim.bin"
SENTINEL_SHA="$(sha256_of "$HOST/sentinel.bin")"

# Whole-disk ext2 fixture (no partition table) with the victim deleted.
build_whole_disk() {
    local img="$1"
    dd if=/dev/zero of="$img" bs=1M count=64 status=none
    mke2fs -q -t ext2 -F "$img"
    debugfs -w "$img" >/dev/null 2>&1 <<EOF
write $HOST/sentinel.bin /sentinel.bin
write $HOST/victim.bin /victim.bin
EOF
    debugfs -w -R "rm /victim.bin" "$img" >/dev/null 2>&1
}

# Partitioned raw disk: partition 2 (the root filesystem) holds the
# sentinel, and the victim was written there and deleted.
P2_START=34816
P2_SECTORS=163328
P2_OFFSET=$((P2_START * 512))
build_partitioned() {
    local disk="$1" cut="$2"
    dd if=/dev/zero of="$disk" bs=1M count=128 status=none
    printf 'label: dos\nstart=2048, size=32768, type=83\nstart=%s, size=%s, type=83\n' \
        "$P2_START" "$P2_SECTORS" > "$TMP/sfdisk.script"
    sfdisk "$disk" < "$TMP/sfdisk.script" >/dev/null 2>&1
    dd if=/dev/zero of="$cut" bs=512 count="$P2_SECTORS" status=none
    mke2fs -q -t ext2 -F "$cut"
    debugfs -w "$cut" >/dev/null 2>&1 <<EOF
write $HOST/sentinel.bin /sentinel.bin
write $HOST/victim.bin /victim.bin
EOF
    debugfs -w -R "rm /victim.bin" "$cut" >/dev/null 2>&1
    dd if="$cut" of="$disk" bs=512 seek="$P2_START" conv=notrunc status=none
}

echo "== clean whole-disk raw image (ALL_DISK=1) =="
SRC="$TMP/whole.img"
build_whole_disk "$SRC"
SRC_SHA="$(sha256_of "$SRC")"
expect_eq "fixture sanity: victim still in free blocks" \
    "$([[ $(victim_blocks_present "$SRC" "$HOST/victim.bin") -gt 0 ]] && echo yes)" "yes"

ALL_DISK=1 bash "$ZERO" "$SRC" "$TMP/whole.out.img"
expect_rc0 "whole-disk: script succeeds" "$?"
expect_eq "whole-disk: source untouched" "$(sha256_of "$SRC")" "$SRC_SHA"
e2fsck -fn "$TMP/whole.out.img" >/dev/null 2>&1
expect_rc0 "whole-disk: output fsck clean" "$?"
expect_eq "whole-disk: sentinel preserved" \
    "$(sentinel_sha "$TMP/whole.out.img" "$TMP/got-sentinel")" "$SENTINEL_SHA"
expect_eq "whole-disk: victim zeroed" \
    "$(victim_blocks_present "$TMP/whole.out.img" "$HOST/victim.bin")" "0"
expect_lt "whole-disk: xz smaller at same settings" \
    "$(xz_size "$TMP/whole.out.img")" "$(xz_size "$SRC")"

echo "== whole-disk raw image without ALL_DISK=1 is refused =="
bash "$ZERO" "$SRC" "$TMP/whole-refused.img" >/dev/null 2>&1
expect_rcnz "partition lookup failure refused" "$?"
if [[ ! -e "$TMP/whole-refused.img" ]]; then
    pass "partition lookup failure: no output created"
else
    fail "partition lookup failure: no output created"
fi

echo "== clean partitioned raw image =="
DISK="$TMP/part.img"
build_partitioned "$DISK" "$TMP/part.cut.img"
DISK_SHA="$(sha256_of "$DISK")"
XZ_BEFORE="$(xz_size "$DISK")"
bash "$ZERO" "$DISK" "$TMP/part.out.img" 2
expect_rc0 "partitioned: script succeeds" "$?"
expect_eq "partitioned: source untouched" "$(sha256_of "$DISK")" "$DISK_SHA"
expect_eq "partitioned: sentinel preserved" \
    "$(sentinel_sha "$TMP/part.out.img?offset=$P2_OFFSET" "$TMP/got-sentinel2")" "$SENTINEL_SHA"
dd if="$TMP/part.out.img" of="$TMP/part.out.cut.img" bs=512 \
    skip="$P2_START" count="$P2_SECTORS" status=none
expect_eq "partitioned: victim zeroed" \
    "$(victim_blocks_present "$TMP/part.out.cut.img" "$HOST/victim.bin")" "0"
e2fsck -fn "$TMP/part.out.cut.img" >/dev/null 2>&1
expect_rc0 "partitioned: output fsck clean" "$?"
expect_lt "partitioned: xz smaller at same settings" \
    "$(xz_size "$TMP/part.out.img")" "$XZ_BEFORE"

echo "== dirty input is refused and nothing is overwritten =="
DIRTY="$TMP/dirty.img"
build_whole_disk "$DIRTY"
debugfs -w -R "freeb 100" "$DIRTY" >/dev/null 2>&1
e2fsck -fn "$DIRTY" >/dev/null 2>&1
DIRTY_FSCK_RC=$?
if [[ "$DIRTY_FSCK_RC" != "0" ]]; then
    pass "dirty fixture sanity: e2fsck reports errors"
else
    fail "dirty fixture sanity: e2fsck reports errors (rc=0, fixture is clean)"
fi
DIRTY_SHA="$(sha256_of "$DIRTY")"
printf 'pre-existing output\n' > "$TMP/dirty.out.img"
OUT_SHA="$(sha256_of "$TMP/dirty.out.img")"
ALL_DISK=1 bash "$ZERO" "$DIRTY" "$TMP/dirty.out.img" >/dev/null 2>&1
expect_rcnz "dirty: script refuses" "$?"
expect_eq "dirty: source untouched" "$(sha256_of "$DIRTY")" "$DIRTY_SHA"
expect_eq "dirty: pre-existing output untouched" \
    "$(sha256_of "$TMP/dirty.out.img")" "$OUT_SHA"

echo "== same input and output is refused =="
SAME="$TMP/same.img"
build_whole_disk "$SAME"
SAME_SHA="$(sha256_of "$SAME")"
ALL_DISK=1 bash "$ZERO" "$SAME" "$SAME" >/dev/null 2>&1
expect_rcnz "same file: refused" "$?"
expect_eq "same file: content untouched" "$(sha256_of "$SAME")" "$SAME_SHA"

echo "== missing input is refused =="
bash "$ZERO" "$TMP/no-such.img" "$TMP/no-such.out.img" >/dev/null 2>&1
expect_rcnz "missing input: refused" "$?"
if [[ ! -e "$TMP/no-such.out.img" ]]; then
    pass "missing input: no output created"
else
    fail "missing input: no output created"
fi

echo "== clean qcow2 image =="
qemu-img convert -f raw -O qcow2 "$DISK" "$TMP/part.qcow2"
QCow_SHA="$(sha256_of "$TMP/part.qcow2")"
bash "$ZERO" "$TMP/part.qcow2" "$TMP/part.out.qcow2" 2
expect_rc0 "qcow2: script succeeds" "$?"
expect_eq "qcow2: source untouched" "$(sha256_of "$TMP/part.qcow2")" "$QCow_SHA"
expect_eq "qcow2: output format is qcow2" \
    "$(qemu-img info "$TMP/part.out.qcow2" | sed -n 's/^file format: \(.*\)$/\1/p')" "qcow2"
qemu-img convert -f qcow2 -O raw "$TMP/part.out.qcow2" "$TMP/part.from-qcow2.img"
expect_eq "qcow2: sentinel preserved" \
    "$(sentinel_sha "$TMP/part.from-qcow2.img?offset=$P2_OFFSET" "$TMP/got-sentinel3")" "$SENTINEL_SHA"
dd if="$TMP/part.from-qcow2.img" of="$TMP/part.from-qcow2.cut.img" bs=512 \
    skip="$P2_START" count="$P2_SECTORS" status=none
expect_eq "qcow2: victim zeroed" \
    "$(victim_blocks_present "$TMP/part.from-qcow2.cut.img" "$HOST/victim.bin")" "0"
e2fsck -fn "$TMP/part.from-qcow2.cut.img" >/dev/null 2>&1
expect_rc0 "qcow2: output fsck clean" "$?"
expect_lt "qcow2: xz smaller at same settings" \
    "$(xz_size "$TMP/part.out.qcow2")" "$(xz_size "$TMP/part.qcow2")"

echo "== clean qcow2 image with cluster compression =="
ZERO_QCOW2_COMPRESS=1 bash "$ZERO" "$TMP/part.qcow2" "$TMP/part.out-comp.qcow2" 2
expect_rc0 "qcow2 -c: script succeeds" "$?"
qemu-img convert -f qcow2 -O raw "$TMP/part.out-comp.qcow2" "$TMP/part.comp.img"
e2fsck -fn "$TMP/part.comp.img?offset=$P2_OFFSET" >/dev/null 2>&1
expect_rc0 "qcow2 -c: output fsck clean" "$?"
expect_le "qcow2 -c: no larger than uncompressed output" \
    "$(stat -c %s "$TMP/part.out-comp.qcow2")" "$(stat -c %s "$TMP/part.out.qcow2")"

echo "== output that is the input's backing file is refused =="
qemu-img create -f qcow2 -b "$TMP/part.qcow2" -F qcow2 "$TMP/overlay.qcow2" >/dev/null
BACKING_SHA="$(sha256_of "$TMP/part.qcow2")"
bash "$ZERO" "$TMP/overlay.qcow2" "$TMP/part.qcow2" 2 >/dev/null 2>&1
expect_rcnz "backing file as output: refused" "$?"
expect_eq "backing file as output: backing untouched" \
    "$(sha256_of "$TMP/part.qcow2")" "$BACKING_SHA"

echo "== missing zerofree is refused =="
FAKEBIN="$TMP/fakebin"
mkdir -p "$FAKEBIN"
for tool in bash env cat cp mv rm mkdir dirname basename readlink sed head \
        tail mktemp stat wc seq sync; do
    ln -s "$(command -v "$tool")" "$FAKEBIN/$tool"
done
for tool in e2fsck qemu-img partx; do
    ln -s "$(command -v "$tool")" "$FAKEBIN/$tool"
done
env PATH="$FAKEBIN" "$(command -v bash)" "$ZERO" "$SRC" "$TMP/nopath.out.img" \
    >"$TMP/nopath.log" 2>&1
expect_rcnz "missing zerofree: refused" "$?"
if grep -q "zerofree" "$TMP/nopath.log"; then
    pass "missing zerofree: named in the error"
else
    fail "missing zerofree: named in the error"
fi
if [[ ! -e "$TMP/nopath.out.img" ]]; then
    pass "missing zerofree: no output created"
else
    fail "missing zerofree: no output created"
fi

echo
if [[ "$FAILURES" == "0" ]]; then
    echo "zero_free_space_test: all checks passed"
else
    echo "zero_free_space_test: $FAILURES check(s) failed"
fi
exit "$FAILURES"
