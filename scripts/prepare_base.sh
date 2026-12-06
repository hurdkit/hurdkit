#!/usr/bin/env bash
# Prepare the Hurd base image: copy the pristine raw disk image and apply
# offline changes to the copy (the downloaded image stays untouched).
#
# The root filesystem lives on partition 2 (ext2). debugfs edits it in place
# inside the disk image: e2fsprogs opens a filesystem that starts at a byte
# offset in a file ("IMAGE?offset=BYTES", see scripts/partition.sh), so no
# loop device, no FUSE mount and no root privileges are needed. fuse2fs
# cannot be used for writing because it enforces strict ownership, and
# root-owned files cannot be modified without root privileges.
#
# Changes applied offline (no VM boot required):
#   * /boot/grub/grub.cfg              - serial console + auto-boot
#   * /etc/default/grub                - same settings, for update-grub
#   * /etc/shadow                      - password hash for root
#   * /etc/ssh/sshd_config.d/10-local.conf - permit root password login
#
# The resulting image is expected to be converted to qcow2 by the caller
# (the Makefile does this, and records a SHA-256 fingerprint of the result
# next to the base image; see scripts/check_base.sh for verifying a qcow2).
#
# Usage:
#   prepare_base.sh <source.raw> <work.raw> [root_password]
#       Copy source to work and apply the changes to the copy. The source
#       is only ever read: source == work (by path, symlink or inode) is
#       refused, as is a symlinked work path, so a source image shared
#       between several checkouts through a symlink stays pristine and can
#       never be edited in place by accident. If the work image already
#       exists and passes the --check verification for the same root
#       password, it is kept as is, which makes re-running this script (or
#       "make base" after a rebuild was triggered by timestamps alone)
#       cheap; pass --force to rebuild it from the source regardless.
#   prepare_base.sh --check <image.raw> [root_password]
#       Read-only verification that an image carries every offline change
#       above and that the root password hash matches the given password
#       (the hash is recomputed from its stored salt, so a different
#       password is detected). Exits 0 when prepared, 1 otherwise. The
#       image is opened read-only by debugfs and is never modified; this
#       is the check to run before reusing or sharing a prepared image
#       that timestamps cannot vouch for.

set -euo pipefail

usage() {
    echo "Usage: $0 <source.raw> <work.raw> [root_password]" >&2
    echo "       $0 --check <image.raw> [root_password]" >&2
    echo "       $0 --force <source.raw> <work.raw> [root_password]  (rebuild the work image)" >&2
}

MODE="prepare"
FORCE=0
POSITIONAL=()
for arg in "$@"; do
    case "$arg" in
        --check) MODE="check" ;;
        --force) FORCE=1 ;;
        -h|--help) usage; exit 0 ;;
        --*) echo "Unknown option: $arg" >&2; usage; exit 2 ;;
        *) POSITIONAL+=("$arg") ;;
    esac
done

if [[ "$MODE" == "check" ]]; then
    if (( ${#POSITIONAL[@]} < 1 || ${#POSITIONAL[@]} > 2 )); then
        usage
        exit 2
    fi
    SRC_IMG=""
    WORK_IMG=""
    IMAGE="${POSITIONAL[0]}"
    ROOT_PASSWORD="${POSITIONAL[1]:-${ROOT_PASSWORD:-hurdkit}}"
else
    if (( ${#POSITIONAL[@]} < 2 || ${#POSITIONAL[@]} > 3 )); then
        usage
        exit 2
    fi
    SRC_IMG="${POSITIONAL[0]}"
    WORK_IMG="${POSITIONAL[1]}"
    IMAGE=""
    ROOT_PASSWORD="${POSITIONAL[2]:-${ROOT_PASSWORD:-hurdkit}}"
fi

# The root filesystem is this partition of the disk image.
ROOT_PARTITION=2
# Failure counter of check_prepared (a global because the check is a
# function called conditionally, and bash locals cannot be modified by a
# nested helper portably).
_check_failures=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/partition.sh
source "$SCRIPT_DIR/partition.sh"

if ! command -v debugfs >/dev/null 2>&1; then
    echo "debugfs is required for offline image preparation" >&2
    exit 1
fi

if ! command -v partx >/dev/null 2>&1; then
    echo "partx is required to read the partition table of the image" >&2
    exit 1
fi

if ! command -v openssl >/dev/null 2>&1; then
    echo "openssl is required to generate and verify the password hash" >&2
    exit 1
fi

if ! command -v cmp >/dev/null 2>&1; then
    echo "cmp is required to compare the prepared files with the expected contents" >&2
    exit 1
fi

# True when both paths name the same file, through different spellings,
# symlinks or hardlinks. The work-image copy truncates its destination
# before filling it, so aliasing source and work would destroy the
# pristine source; the explicit check gives a clear error instead.
same_path() {
    local a="$1" b="$2"
    if [[ -e "$a" && -e "$b" && "$a" -ef "$b" ]]; then
        return 0
    fi
    local ra rb
    ra="$(readlink -f "$a" 2>/dev/null || printf '%s' "$a")"
    rb="$(readlink -f "$b" 2>/dev/null || printf '%s' "$b")"
    [[ "$ra" == "$rb" ]]
}

if [[ "$MODE" == "check" ]]; then
    if [[ ! -f "$IMAGE" ]]; then
        echo "Image not found: $IMAGE" >&2
        exit 1
    fi
else
    if [[ ! -f "$SRC_IMG" ]]; then
        echo "Source image not found: $SRC_IMG" >&2
        exit 1
    fi
    if [[ -L "$WORK_IMG" ]]; then
        echo "Refusing to write through the symlinked work image $WORK_IMG: the work image must be a regular-file copy so that no shared file behind a link can be truncated or modified; point the work path at a fresh regular file" >&2
        exit 1
    fi
    if same_path "$SRC_IMG" "$WORK_IMG"; then
        echo "Source and work image are the same file ($SRC_IMG / $WORK_IMG): refusing, the source image is kept pristine and is never edited in place; choose a different work image path" >&2
        exit 1
    fi
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# The name under which debugfs opens the root partition inside an image:
# "<image>?offset=<byte offset of the partition>". Set by check_prepared
# for the image it verifies, and by the preparation flow for the copy.
PART_FILE=""

# Dump a file out of the image named by $PART_FILE. debugfs returns exit
# status 0 even when the dump fails, and its diagnostics go to stderr, so
# a failed dump used to surface much later as a cryptic awk error about
# the missing output file. The dump result is therefore verified here.
debugfs_dump() {
    local path="$1" out="$2"
    rm -f "$out"
    if ! debugfs -R "dump $path $out" "$PART_FILE" 2>/dev/null || [[ ! -s "$out" ]]; then
        echo "Failed to dump $path from the image (debugfs failed or produced an empty file)" >&2
        return 1
    fi
}

# --- New /etc/default/grub: persistent serial console ---
cat > "$TMP_DIR/default_grub" <<'GRUBDEF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=0
GRUB_DISTRIBUTOR=$( . /etc/os-release && echo ${NAME} )
GRUB_CMDLINE_LINUX_DEFAULT=""
GRUB_CMDLINE_LINUX="console=ttyS0"
GRUB_CMDLINE_GNUMACH="console=com0"
GRUB_TERMINAL=console
GRUB_DISABLE_OS_PROBER=true
GRUB_DISABLE_RECOVERY=true
GRUBDEF

# --- sshd drop-in: allow root to authenticate with a password ---
# OpenSSH refuses password logins for root unless this is set explicitly,
# and refuses empty passwords unless PermitEmptyPasswords is enabled.
cat > "$TMP_DIR/sshd_local.conf" <<'SSHDCONF'
# Permit root to log in with a password so the image can be provisioned
# over SSH without an interactive console.
PermitRootLogin yes
PasswordAuthentication yes
SSHDCONF

note_check_fail() {
    echo "  FAIL: $1" >&2
    _check_failures=$(( _check_failures + 1 ))
}

# Verify that the raw image $1 carries every offline change this script
# applies, and that the root password hash in it matches $ROOT_PASSWORD.
# Read-only: debugfs is used without -w, so the image is never modified
# and can safely be inspected while it is shared between checkouts.
# Prints one FAIL line per problem found and returns non-zero if there
# is at least one. This is the same verification the preparation flow
# applies to its result, so an image that passes here would not be
# changed by a rebuild either (except for the shadow salt, which is
# deliberately not compared: any hash of the right password passes).
check_prepared() {
    local img="$1"
    _check_failures=0

    if ! PART_FILE="$(partition_target "$img" "$ROOT_PARTITION")"; then
        note_check_fail "$img has no partition $ROOT_PARTITION"
        return 1
    fi
    if ! debugfs -R "stats" "$PART_FILE" >/dev/null 2>&1; then
        note_check_fail "no ext2 filesystem at $PART_FILE"
        return 1
    fi

    # GRUB configuration: serial console, no menu delay, serial Hurd
    # console, and the kernel it boots must be present in the image.
    # The timeout/cosmetic lines are matched the same way the patched
    # file is verified before writing (see the preparation flow).
    if debugfs_dump /boot/grub/grub.cfg "$TMP_DIR/check-grub.cfg"; then
        if ! grep -q '^terminal_output console$' "$TMP_DIR/check-grub.cfg"; then
            note_check_fail "/boot/grub/grub.cfg does not select the serial console (terminal_output console)"
        fi
        if ! grep -qE '^[[:space:]]*set timeout=0[[:space:]]*$' "$TMP_DIR/check-grub.cfg"; then
            note_check_fail "/boot/grub/grub.cfg does not have a zero menu timeout"
        fi
        if ! grep -E '^[[:space:]]*multiboot' "$TMP_DIR/check-grub.cfg" | grep -q 'console=com0'; then
            note_check_fail "/boot/grub/grub.cfg does not put the Hurd console on the serial line (console=com0)"
        fi
        local kpath
        kpath="$(awk '/^[[:space:]]*multiboot/ { for (i = 1; i < NF; i++) if ($i ~ /^\/boot\//) { print $i; exit } }' "$TMP_DIR/check-grub.cfg")"
        if [[ -z "$kpath" ]]; then
            note_check_fail "/boot/grub/grub.cfg names no kernel under /boot"
        elif ! debugfs -R "stat $kpath" "$PART_FILE" 2>/dev/null | grep -q "Inode:"; then
            note_check_fail "kernel $kpath named by /boot/grub/grub.cfg is not in the image"
        fi
    else
        note_check_fail "cannot read /boot/grub/grub.cfg"
    fi

    # /etc/default/grub and the sshd drop-in must match the generated
    # contents byte for byte: a partial or hand-edited variant would
    # either be overwritten by update-grub or fail to permit the login
    # the provisioning depends on, and either way this image is not the
    # one this script produces.
    if debugfs_dump /etc/default/grub "$TMP_DIR/check-default-grub"; then
        if ! cmp -s "$TMP_DIR/check-default-grub" "$TMP_DIR/default_grub"; then
            note_check_fail "/etc/default/grub differs from the prepared contents"
        fi
    else
        note_check_fail "cannot read /etc/default/grub"
    fi
    if debugfs_dump /etc/ssh/sshd_config.d/10-local.conf "$TMP_DIR/check-sshd-local.conf"; then
        if ! cmp -s "$TMP_DIR/check-sshd-local.conf" "$TMP_DIR/sshd_local.conf"; then
            note_check_fail "/etc/ssh/sshd_config.d/10-local.conf differs from the prepared contents"
        fi
    else
        note_check_fail "cannot read /etc/ssh/sshd_config.d/10-local.conf (root password login over SSH would be refused)"
    fi

    # /etc/shadow: every line must keep its nine fields (checked when
    # patching as well, because a malformed line breaks every login),
    # and the root hash must be a SHA-512 crypt hash of $ROOT_PASSWORD.
    # The hash is verified by recomputing it from the stored salt
    # (crypt hashes are salted by design, so the stored string itself
    # only matches for the salt it was generated with). A rounds=N
    # field, if present, is skipped; the recomputation then uses
    # openssl's default rounds, so such a hash reports a mismatch and
    # a rebuild converges to a verifiable hash.
    if debugfs_dump /etc/shadow "$TMP_DIR/check-shadow"; then
        local broken stored rest salt recomputed
        broken="$(awk -F: 'NF != 9 { count++ } END { print count + 0 }' "$TMP_DIR/check-shadow")"
        if [[ "$broken" != "0" ]]; then
            note_check_fail "/etc/shadow has $broken lines without nine fields"
        fi
        # index() over the whole line instead of -v: awk -v would
        # reinterpret backslash escapes in the value when passing it.
        stored="$(awk -F: '$1 == "root" { i = index($0, ":"); print substr($0, i + 1, index(substr($0, i + 1), ":") - 1); exit }' "$TMP_DIR/check-shadow")"
        if [[ -z "$stored" ]]; then
            note_check_fail "root in /etc/shadow has no password hash (empty password field)"
        elif [[ "$stored" != \$6\$* ]]; then
            note_check_fail "root password hash in /etc/shadow is not a SHA-512 crypt hash (locked or unset)"
        else
            rest="${stored#\$6\$}"
            salt="${rest%%\$*}"
            if [[ "$salt" == rounds=* ]]; then
                rest="${rest#*\$}"
                salt="${rest%%\$*}"
            fi
            recomputed="$(printf '%s' "$ROOT_PASSWORD" | openssl passwd -6 -salt "$salt" -stdin 2>/dev/null || true)"
            if [[ -z "$recomputed" || "$recomputed" != "$stored" ]]; then
                note_check_fail "root password hash in /etc/shadow does not match the given root password"
            fi
        fi
    else
        note_check_fail "cannot read /etc/shadow"
    fi

    [[ "$_check_failures" == "0" ]]
}

if [[ "$MODE" == "check" ]]; then
    if check_prepared "$IMAGE"; then
        echo "OK: $IMAGE is a prepared base image (offline changes present, root password matches)"
        exit 0
    fi
    echo "NOT prepared: $IMAGE (see the FAIL lines above)" >&2
    exit 1
fi

# Idempotent reuse: an existing work image that already passes the same
# verification is kept untouched. This matters when make rebuilds
# because a prerequisite script is newer than the base, or when the
# user re-runs the script manually: copying and re-patching megabytes
# for an identical result is wasted time, and a rebuilt image would
# silently invalidate every stage layered on the old one.
if [[ -f "$WORK_IMG" && "$FORCE" != "1" ]]; then
    echo "Checking existing work image $WORK_IMG ..."
    if check_prepared "$WORK_IMG"; then
        echo "Work image $WORK_IMG is already prepared (offline changes present, root password matches); skipping (use --force to rebuild it from $SRC_IMG)"
        exit 0
    fi
    echo "Work image $WORK_IMG is not (fully) prepared; rebuilding it from $SRC_IMG ..."
fi

# Work on a copy: the downloaded image must stay pristine so that the
# preparation can be repeated from a known state. The source is only
# read here (cp follows a source symlink and reads its target), and the
# same-file checks above guarantee the destination is never the source.
#
# --reflink=never makes cp write a real copy on filesystems that support
# clone requests (btrfs, XFS), where it defaults to --reflink=auto. A
# reflinked copy read back inconsistently when the partition was accessed
# with direct I/O (the partitionfs tool that this script used before did
# that) and made debugfs fail with a bogus "Ext2 inode is not a directory".
# The image is now accessed through ordinary buffered I/O, which is not
# known to have that problem, but a real copy is the tested configuration
# and costs only a few seconds.
#
# The copy is created writable (0600) before cp fills it: cp gives a new
# destination the source's mode, and the source may be read-only (0444,
# as extracted or symlinked here), which would leave debugfs -w unable
# to open the copy for writing. cp onto an existing file keeps the
# destination's mode.
: > "$WORK_IMG"
chmod 0600 "$WORK_IMG"
cp --reflink=never "$SRC_IMG" "$WORK_IMG"

# The name under which debugfs opens the root partition inside the image:
# "<work image>?offset=<byte offset of the partition>".
if ! PART_FILE="$(partition_target "$WORK_IMG" "$ROOT_PARTITION")"; then
    echo "The image $WORK_IMG has no partition $ROOT_PARTITION" >&2
    exit 1
fi

# The offset has to point at an ext2 filesystem; a wrong partition number or
# a damaged partition table would otherwise surface as a failed dump below.
if ! debugfs -R "stats" "$PART_FILE" >/dev/null 2>&1; then
    echo "No ext2 filesystem found at $PART_FILE" >&2
    exit 1
fi

# --- Patch the GRUB configuration of the image ---
# The shipped grub.cfg is patched instead of replaced: it knows the kernel
# file, the translator modules and the filesystem UUID of the image, and
# every symbol that the modules refer to has to be defined by exactly one
# of them. Replacing the file risks dropping one of those definitions,
# which makes the kernel panic with "bootstrap script missing symbol".
#
# Three things are changed:
#   * the menu timeout becomes 0, so that the guest boots unattended,
#   * the GRUB output goes to the console instead of the graphics console,
#   * the Hurd console is put on the serial line.
debugfs_dump /boot/grub/grub.cfg "$TMP_DIR/grub.cfg.orig"

awk '
    /^terminal_output gfxterm$/ { print "terminal_output console"; next }
    /^[[:space:]]*set timeout=[0-9]+[[:space:]]*$/ {
        match($0, /^[[:space:]]*/)
        print substr($0, 1, RLENGTH) "set timeout=0"
        next
    }
    /^[[:space:]]*multiboot/ && !/console=/ {
        sub(/[[:space:]]+$/, "")
        print $0 " console=com0"
        next
    }
    { print }
' "$TMP_DIR/grub.cfg.orig" > "$TMP_DIR/grub.cfg"

# The patched configuration has to contain the settings the unattended
# boot depends on; a configuration without them would boot into a menu or
# into a console that cannot be reached.
for pattern in '^[[:space:]]*set timeout=0$' '^terminal_output console$' 'console=com0'; do
    if ! grep -q "$pattern" "$TMP_DIR/grub.cfg"; then
        echo "Patched grub.cfg does not contain '$pattern'" >&2
        exit 1
    fi
done

# The kernel that the configuration refers to has to be in the image.
KERNEL_PATH="$(awk '/^[[:space:]]*multiboot/ { for (i = 1; i < NF; i++) if ($i ~ /^\/boot\//) { print $i; exit } }' "$TMP_DIR/grub.cfg")"
if [[ -z "$KERNEL_PATH" ]]; then
    echo "No kernel found in the patched grub.cfg" >&2
    exit 1
fi
if ! debugfs -R "stat $KERNEL_PATH" "$PART_FILE" 2>/dev/null | grep -q "Inode:"; then
    echo "The kernel $KERNEL_PATH is not in the image" >&2
    exit 1
fi

echo "Using kernel $KERNEL_PATH"

# The password hash must use a crypt(3) method supported by the Hurd libc.
# $6$ (SHA-512) is supported by glibc; yescrypt ($y$) is not, even though
# /etc/login.defs names it as the preferred method.
#
# The hash uses a random salt, and the password is passed through standard
# input, so that it does not show up in the process list.
password_hash() {
    printf '%s' "$ROOT_PASSWORD" | openssl passwd -6 -stdin
}

ROOT_HASH="$(password_hash)"

# --- Patch /etc/shadow in place ---
# The shipped file has one line per account and nine colon-separated
# fields. Rewriting it from scratch drops the accounts and produces
# malformed entries, which breaks logins for every user.
# Dump it, replace only the password field of root, and write it back
# with the original ownership and permissions.
#
# Only the root account gets its password here, because it is the account
# that the provisioning logs in with. The account of the image is renamed
# during the provisioning, and its password is set there, after the
# rename.
debugfs_dump /etc/shadow "$TMP_DIR/shadow.orig"

awk -F: -v OFS=: -v root_hash="$ROOT_HASH" '
    $1 == "root" { $2 = root_hash }
    { print }
' "$TMP_DIR/shadow.orig" > "$TMP_DIR/shadow.new"

# The rewritten file must keep every account and all nine fields. A file
# with fewer accounts or with malformed entries breaks the login of every
# user, so the result is checked before it is written into the image.
ORIG_ACCOUNTS="$(grep -c '' "$TMP_DIR/shadow.orig")"
NEW_ACCOUNTS="$(grep -c '' "$TMP_DIR/shadow.new")"
if [[ "$ORIG_ACCOUNTS" != "$NEW_ACCOUNTS" ]]; then
    echo "Account count changed while patching /etc/shadow ($ORIG_ACCOUNTS -> $NEW_ACCOUNTS)" >&2
    exit 1
fi

BROKEN_LINES="$(awk -F: 'NF != 9 { count++ } END { print count + 0 }' "$TMP_DIR/shadow.new")"
if [[ "$BROKEN_LINES" != "0" ]]; then
    echo "$BROKEN_LINES lines of /etc/shadow do not have nine fields" >&2
    exit 1
fi

if ! awk -F: -v root_hash="$ROOT_HASH" \
    '$1 == "root" && $2 == root_hash { found = 1 } END { exit !found }' "$TMP_DIR/shadow.new"; then
    echo "Password hash for root was not applied" >&2
    exit 1
fi

# Build debugfs command script (no shell syntax, no comments)
CMDS_FILE="$TMP_DIR/debugfs.cmds"

# debugfs cannot overwrite a file, so an existing file has to be removed
# first. The removal is only added for files that are really there, because
# debugfs complains about missing files.
remove_if_present() {
    local path="$1"
    if debugfs -R "stat $path" "$PART_FILE" 2>/dev/null | grep -q "Inode:"; then
        echo "rm $path"
    fi
}

{
    remove_if_present /boot/grub/grub.cfg
    echo "write $TMP_DIR/grub.cfg /boot/grub/grub.cfg"
    remove_if_present /etc/default/grub
    echo "write $TMP_DIR/default_grub /etc/default/grub"
    remove_if_present /etc/shadow
    echo "write $TMP_DIR/shadow.new /etc/shadow"
    echo "sif /etc/shadow mode 0100640"
    echo "sif /etc/shadow uid 0"
    echo "sif /etc/shadow gid 42"
    remove_if_present /etc/ssh/sshd_config.d/10-local.conf
    echo "write $TMP_DIR/sshd_local.conf /etc/ssh/sshd_config.d/10-local.conf"
    echo "sif /etc/ssh/sshd_config.d/10-local.conf mode 0100644"
    echo "sif /etc/ssh/sshd_config.d/10-local.conf uid 0"
    echo "sif /etc/ssh/sshd_config.d/10-local.conf gid 0"
    echo "quit"
} > "$CMDS_FILE"

# debugfs exits 0 even when a command fails: when it cannot open the
# filesystem every command reports "Filesystem not open", and a bad
# source path or a missing target file is likewise only a diagnostic
# on stderr (verified against debugfs 1.47.4). Its exit status is
# therefore useless here (and set -e cannot help), so the write is
# checked by scanning its combined output for those diagnostics.
# "Allocated inode" lines and the per-command prompts are success
# noise. A failure must stop the base build here; otherwise the
# pristine copy is converted anyway and the failure only surfaces
# later as a misleading SSH login rejection in the accounts stage.
DEBUGFS_LOG="$(debugfs -w -f "$CMDS_FILE" "$PART_FILE" 2>&1)"
if [[ "$DEBUGFS_LOG" == *"Filesystem not open"* || \
      "$DEBUGFS_LOG" == *"while trying to open"* || \
      "$DEBUGFS_LOG" == *"No such file or directory"* || \
      "$DEBUGFS_LOG" == *"File not found"* ]]; then
    echo "debugfs failed while writing the prepared files into $WORK_IMG:" >&2
    echo "$DEBUGFS_LOG" >&2
    exit 1
fi

# Verify what was written, as a backstop against a silent no-op write:
# the output scan above catches the known diagnostics, this catches
# anything that still left the old contents in place.
debugfs_dump /etc/shadow "$TMP_DIR/shadow.check"
if ! awk -F: -v root_hash="$ROOT_HASH" \
    '$1 == "root" && $2 == root_hash { found = 1 } END { exit !found }' "$TMP_DIR/shadow.check"; then
    echo "Root password hash was not written to /etc/shadow in $WORK_IMG" >&2
    exit 1
fi
debugfs_dump /etc/ssh/sshd_config.d/10-local.conf "$TMP_DIR/sshd_local.check"
if ! grep -q '^PermitRootLogin yes$' "$TMP_DIR/sshd_local.check"; then
    echo "sshd drop-in was not written to $WORK_IMG" >&2
    exit 1
fi
debugfs_dump /boot/grub/grub.cfg "$TMP_DIR/grub.cfg.check"
if ! grep -q '^terminal_output console$' "$TMP_DIR/grub.cfg.check"; then
    echo "Patched grub.cfg was not written to $WORK_IMG" >&2
    exit 1
fi

echo "Base image prepared offline: $WORK_IMG"
