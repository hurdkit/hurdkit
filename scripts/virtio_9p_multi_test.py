#!/usr/bin/env python3
"""Drive the two-share virtio-9p matrix in the guest.

A guest can hold several virtio-9p devices, one per shared host
directory, each with its own mount tag.  The translator picks the device
that carries the tag it was asked for, so two translators serve two
different shares.  This matrix proves that: each share shows its own
content, each guest write lands in the right host directory, and a
translator asked for a tag nobody carries (or for a device another
translator already owns) fails cleanly instead of taking the device away
from its owner.

The driver and the unmodified 9pfs front end are the same binaries the
single-share matrix uses; only the device layout differs.
"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import virtio_harness as vh

TAG0 = os.environ.get("TAG0", "share0")
TAG1 = os.environ.get("TAG1", "share1")
SHARE0 = os.environ.get("SHARE0", "img/share0")
SHARE1 = os.environ.get("SHARE1", "img/share1")
VIRTIO_9P_BIN = os.environ.get("VIRTIO_9P_BIN", "")
P9FS_BIN = os.environ.get("P9FS_BIN", "")

TRANSLATOR_PS = r"hurd\/virtio-9p"

# The translator nodes and the mount points of the two shares.
NODES = (("/dev/virtio-9p0", "/host0"), ("/dev/virtio-9p1", "/host1"))
TAGS = (TAG0, TAG1)


def remove_translators(session):
    """Detach the translators and reap the orphaned daemons.

    `settrans -c NODE ''` removes the node registration (and goaways the
    active translator) but does not kill the standalone daemon process,
    so the leftovers are killed explicitly.
    """
    for _, mount in NODES:
        session.run(f"settrans -c {mount} '' || true")
    for node, _ in NODES:
        session.run(f"settrans -c {node} '' || true")
    for pid in vh.guest_pids(session, TRANSLATOR_PS):
        session.run(f"kill -TERM {pid}")


def phase1(session):
    """Both translators come up, each on the device with its own tag."""
    session.run("mkdir -p /host0 /host1")
    for (node, _), tag in zip(NODES, TAGS):
        status, out = session.run(
            f"settrans -c {node} /hurd/virtio-9p --mount-tag={tag}")
        vh.record(f"phase1 translator {node} (tag {tag})", status == 0,
                  f"rc={status}, {out.strip()[-500:]}")


def phase2(session):
    """Both shares mount and show their own content."""
    for node, mount in NODES:
        status, out = session.run(f"settrans -c {mount} /hurd/9pfs {node}")
        vh.record(f"phase2 mount {mount}", status == 0,
                  f"rc={status}, {out.strip()[-500:]}")

    status, out = session.run("cat /host0/seed0.txt")
    vh.record("phase2 share0 content",
              status == 0 and out.strip() == "share zero", out.strip())

    status, out = session.run("cat /host1/seed1.txt")
    vh.record("phase2 share1 content",
              status == 0 and out.strip() == "share one", out.strip())

    # The two mounts are two different devices: neither share may show
    # the other one's files.
    status, _ = session.run("cat /host0/seed1.txt")
    vh.record("phase2 share0 does not show share1's file", status != 0,
              f"rc={status}")

    status, _ = session.run("cat /host1/seed0.txt")
    vh.record("phase2 share1 does not show share0's file", status != 0,
              f"rc={status}")


def phase3(session):
    """A guest write lands in the matching host directory only."""
    for index, (share, mount) in enumerate(((SHARE0, "/host0"),
                                            (SHARE1, "/host1"))):
        marker = f"from-guest-{index}"
        name = f"from-guest{index}.txt"
        session.run(f"echo {marker} > {mount}/{name}")
        status, out = session.run(f"cat {mount}/{name}")
        vh.record(f"phase3 {mount} write read back",
                  status == 0 and out.strip() == marker, out.strip())
        try:
            with open(os.path.join(share, name), encoding="utf-8") as f:
                content = f.read()
        except OSError as exc:
            content = f"<{exc}>"
        vh.record(f"phase3 {mount} write visible on host",
                  content.strip() == marker, content)

    # The other share must not have seen it.
    vh.record("phase3 share0 write absent from share1",
              not os.path.exists(os.path.join(SHARE1, "from-guest0.txt")))
    vh.record("phase3 share1 write absent from share0",
              not os.path.exists(os.path.join(SHARE0, "from-guest1.txt")))


def phase4(session):
    """A translator for an unknown tag, and a second one for a device
    that is already owned, both fail cleanly and leave the running
    translators alone."""
    status, out = session.run("/hurd/virtio-9p --mount-tag=nosuchtag")
    vh.record("phase4 unknown tag refused", status != 0,
              f"rc={status}, {out.strip()[-300:]}")
    vh.record("phase4 unknown tag named in the error", "nosuchtag" in out,
              out.strip()[-300:])

    # The device of the first share is owned by its translator: a second
    # driver must be refused, not allowed to reset the device under the
    # first one.
    status, out = session.run(f"/hurd/virtio-9p --mount-tag={TAG0}")
    vh.record("phase4 device already in use refused", status != 0,
              f"rc={status}, {out.strip()[-300:]}")
    vh.record("phase4 busy device named in the error", "in use" in out,
              out.strip()[-300:])

    # Both running translators must still serve their share: the refused
    # runs must not have taken a device away from them.
    status, out = session.run("cat /host0/seed0.txt")
    vh.record("phase4 share0 still serving",
              status == 0 and out.strip() == "share zero", out.strip())
    status, out = session.run("cat /host1/seed1.txt")
    vh.record("phase4 share1 still serving",
              status == 0 and out.strip() == "share one", out.strip())

    pids = vh.guest_pids(session, TRANSLATOR_PS)
    vh.record("phase4 both translators alive", len(pids) >= 2, f"pids: {pids}")


def phase5(session):
    """The mount points behave like ordinary directories: listing them
    works and the filesystem answers.

    These are the symptoms of the broken case: the root listing failed
    with "Invalid argument" and df hung, because the translator had lost
    the device and never answered.  9pfs implements no statfs, so df on
    a 9p mount answers "Operation not supported" -- but it must answer
    at all, and quickly.
    """
    status, out = session.run("ls -l /")
    vh.record("phase5 root listing",
              status == 0 and "host0" in out and "host1" in out,
              f"rc={status}, {out.strip()[-500:]}")

    for mount, seed in (("/host0", "seed0.txt"), ("/host1", "seed1.txt")):
        status, out = session.run(f"ls -l {mount}")
        vh.record(f"phase5 listing {mount}",
                  status == 0 and seed in out, f"rc={status}, {out.strip()[-300:]}")

    for mount in ("/host0", "/host1"):
        status, out = session.run(f"df {mount}")
        vh.record(f"phase5 df {mount} answers",
                  status != 0 and "Operation not supported" in out,
                  f"rc={status}, {out.strip()[-300:]}")


def main():
    session = None
    failed_early = False
    try:
        session = vh.GuestSession()
        vh.install(VIRTIO_9P_BIN, "/tmp/virtio-9p")
        vh.install(P9FS_BIN, "/tmp/9pfs")
        session.run("install -m 755 /tmp/virtio-9p /hurd/virtio-9p && "
                    "install -m 755 /tmp/9pfs /hurd/9pfs")
        remove_translators(session)
        phase1(session)
        phase2(session)
        phase3(session)
        phase4(session)
        phase5(session)
    except vh.GuestError as exc:
        vh.record("harness", False, str(exc))
        failed_early = True
    if failed_early:
        try:
            vh.dump_commands(session, (
                ("translators", "ps -ef | grep virtio-9p"),
                ("nodes", "settrans -g /dev/virtio-9p0 || true"),
                ("mounts", "settrans -g /host0 || true"),
            ))
        except Exception as exc:  # noqa: BLE001 - the dump must not mask the
            print(f"--- guest state dump failed: {exc} ---", flush=True)
        print("--- QEMU serial log tail ---", flush=True)
        print(vh.qemu_log_tail(), flush=True)

    return vh.finish(session)


if __name__ == "__main__":
    sys.exit(main())
