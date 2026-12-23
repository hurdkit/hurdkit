#!/bin/sh
# The exit status of a command run with remap is the command's own.
#
# Usage: sh remap-status.sh
#
# remap is a script around "settrans --chroot": settrans starts the
# translator, runs the command with the translator as its root, asks the
# translator to go away when the command has ended, and ends with the
# command's status.  The goaway routine of /hurd/remap calls exit () and
# so never replies.  A settrans which takes that for a failure ends with
# status 9, whatever the command returned.
#
# Hurd only.  The output is TAP.  REMAP names the remap to test; the
# default is the one in PATH.

remap=${REMAP:-remap}
dir=$(mktemp -d) || exit 2
trap 'rm -rf "$dir"' EXIT
echo original >"$dir/from"
echo remapped >"$dir/to"

number=0
failed=0

# result STATUS DESCRIPTION: STATUS 0 is a pass
result() {
    number=$((number + 1))
    if [ "$1" -eq 0 ]; then
        echo "ok $number - $2"
    else
        echo "not ok $number - $2"
        failed=1
    fi
}

# status EXPECTED DESCRIPTION SCRIPT: run SCRIPT with sh under remap
status() {
    "$remap" "$dir/from" "$dir/to" -- sh -c "$3"
    got=$?
    [ "$got" -eq "$1" ]
    result $? "$2: status $got, expected $1"
}

echo 1..5
out=$("$remap" "$dir/from" "$dir/to" -- cat "$dir/from")
[ "$out" = remapped ]
result $? "the command sees the remapped file"
status 0 "a command which succeeds" 'exit 0'
status 1 "a command which fails" 'exit 1'
status 42 "a command with another status" 'exit 42'
# the shells' way to report a death by signal: 128 + 15
status 143 "a command killed by SIGTERM" 'kill -TERM $$'

exit $failed
