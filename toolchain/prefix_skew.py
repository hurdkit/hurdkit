#!/usr/bin/env python3
"""Audit or repair prefix library age skew.

Every Hurd-lib stage in toolchain/Makefile skips when its artifact
merely exists, so a glibc pin bump (or prefix libc reinstall) leaves
libs linked against the old libc in place; the next server link then
records version refs the guest libc lacks. This script compares each
prefix DSO's needed GLIBC_* ceiling against the max version the
prefix libc itself defines (@@GLIBC_* in its dynsyms, which is also
the largest GLIBC_PRIVATE-free ceiling by construction of a single
glibc build). A needed version above that ceiling can never resolve
against the current prefix libc, so the DSO is stale by definition.
Files needing only versions at/below the ceiling are fine even if
linked long ago: version refs are additive.

Usage: prefix_skew.py audit|repair|list [PREFIX]
"""

import glob
import os
import re
import shutil
import subprocess
import sys
import time

# Prefix DSOs whose install gates are skip-if-exists and which the
# image/server builds link against. Keep in sync with the stages in
# toolchain/Makefile (hurd, libtrivfs, libirqhelp, libmachdev,
# libpciaccess, hurd-libstore, libuuid, parted, gpg-error, gcrypt).
LIBS = (
    "libshouldbeinlibc libihash libiohelp libports libpager libfshelp "
    "libtrivfs libnetfs libdiskfs libstore libpipe libbpf libcons "
    "libftpconn libhurdbugaddr libhurd-slab libmachdev libirqhelp libps "
    "libhurduser libmachuser libpciaccess libparted libuuid libgcrypt "
    "libgpg-error"
).split()

VER = re.compile(r"GLIBC_(\d+)\.(\d+)")
DEFVER = re.compile(r"@@GLIBC_(\d+)\.(\d+)")


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("audit", "repair", "list"):
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    mode = sys.argv[1]
    prefix = sys.argv[2] if len(sys.argv) > 2 else os.path.expanduser(
        os.environ.get("PREFIX", "~/opt/x86_64-gnu"))
    rea = os.path.join(prefix, "bin", "x86_64-gnu-readelf")
    lib = os.path.join(prefix, "lib")
    libc = os.path.join(lib, "libc.so.0.3")
    if not os.path.exists(libc):
        print(f"prefix-skew: no libc at {libc}", file=sys.stderr)
        return 2

    def needed(path):
        out = subprocess.run([rea, "-V", path],
                             capture_output=True, text=True).stdout
        return [(int(a), int(b)) for a, b in VER.findall(out)]

    def defined(path):
        out = subprocess.run([rea, "--dyn-syms", path],
                             capture_output=True, text=True).stdout
        return [(int(a), int(b)) for a, b in DEFVER.findall(out)]

    ceil = max(defined(libc))
    skewed = {}
    for name in LIBS:
        for path in sorted(glob.glob(os.path.join(lib, name + ".so.*"))):
            if os.path.islink(path) or not os.path.isfile(path):
                continue
            over = [v for v in needed(path) if v > ceil]
            if over:
                skewed[name] = (path, max(over))

    if mode == "list":
        for name in sorted(skewed):
            print(os.path.basename(skewed[name][0]))
        return 0

    print(f"prefix libc ceiling: GLIBC_{ceil[0]}.{ceil[1]}")
    for name in sorted(skewed):
        path, mx = skewed[name]
        print(f"SKEW {os.path.basename(path)}: needs GLIBC_{mx[0]}.{mx[1]}"
              f" > ceiling GLIBC_{ceil[0]}.{ceil[1]}")

    if mode == "audit":
        if skewed:
            print(f"prefix-audit: {len(skewed)} skewed DSO(s); "
                  "run 'make prefix-repair'", file=sys.stderr)
            return 1
        print("prefix-audit: clean")
        return 0

    # repair: salvage skewed DSOs and their .a siblings (same stale
    # objects for static links), then let make rebuild the stages.
    if not skewed:
        print("prefix-repair: nothing skewed")
        return 0
    salvage = os.path.join(lib, ".skew-salvage-" +
                           time.strftime("%Y%m%d-%H%M%S"))
    os.makedirs(salvage)
    for name in LIBS:
        if name not in skewed:
            continue
        for pat in (name + ".so", name + ".so.*", name + ".a",
                    name + "_pic.a"):
            for path in glob.glob(os.path.join(lib, pat)):
                dest = os.path.join(salvage, os.path.basename(path))
                if os.path.islink(path):
                    tgt = os.readlink(path)
                    if os.path.exists(path):
                        os.symlink(tgt, dest)
                        os.unlink(path)
                else:
                    shutil.move(path, dest)
        print(f"salvaged {name}")
    print(f"salvage dir: {salvage}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
