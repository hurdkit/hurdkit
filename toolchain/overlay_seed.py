#!/usr/bin/env python3
"""Seed the per-checkout header overlay from the shared prefix.

A manifest of seeded file hashes lets re-seeding refuse to clobber
locally edited overlay files: files whose overlay content no longer
matches the manifest are kept and reported (exit 1); OVERLAY_FORCE=1
overwrites them anyway.  Files deleted upstream since seeding are
dropped too, unless locally edited.
"""
import hashlib
import os
import sys


def digest(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    src = sys.argv[1]
    dst = sys.argv[2]
    manifest = os.path.join(dst, ".seed-manifest")
    force = os.environ.get("OVERLAY_FORCE") == "1"
    old = {}
    if os.path.exists(manifest):
        for line in open(manifest):
            parts = line.rstrip("\n").split("  ", 1)
            if len(parts) == 2:
                old[parts[1]] = parts[0]
    kept, new = [], {}
    # Preserve symlinks (e.g. mach/machine -> x86_64): os.walk follows
    # dir symlinks by default and would duplicate the target tree
    # while losing the link itself, breaking <mach/machine/...> paths.
    for root, dirs, files in os.walk(src, followlinks=False):
        for name in list(dirs):
            sp = os.path.join(root, name)
            if os.path.islink(sp):
                rel = os.path.relpath(sp, src)
                dp = os.path.join(dst, rel)
                target = os.readlink(sp)
                os.makedirs(os.path.dirname(dp), exist_ok=True)
                if os.path.lexists(dp):
                    os.remove(dp)
                os.symlink(target, dp)
                dirs.remove(name)
        for name in files:
            rel = os.path.relpath(os.path.join(root, name), src)
            sp = os.path.join(src, rel)
            dp = os.path.join(dst, rel)
            osh = old.get(rel)
            if osh and os.path.exists(dp) and digest(dp) != osh and not force:
                kept.append(rel)
                new[rel] = osh
                continue
            os.makedirs(os.path.dirname(dp), exist_ok=True)
            with open(sp, "rb") as fsrc, open(dp, "wb") as fdst:
                fdst.write(fsrc.read())
            new[rel] = digest(dp)
    for rel, osh in old.items():
        if rel not in new and not os.path.exists(os.path.join(src, rel)):
            dp = os.path.join(dst, rel)
            if os.path.exists(dp) and digest(dp) == osh:
                os.remove(dp)
    with open(manifest, "w") as f:
        for rel in sorted(new):
            f.write("%s  %s\n" % (new[rel], rel))
    if kept:
        print("overlay-headers: kept %d locally edited file(s) "
              "(OVERLAY_FORCE=1 to overwrite):" % len(kept))
        for rel in kept:
            print("  %s" % rel)
        return 1
    print("overlay-headers: seeded %s from %s" % (dst, src))
    return 0


if __name__ == "__main__":
    sys.exit(main())
