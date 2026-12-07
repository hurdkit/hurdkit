# x86_64-gnu cross toolchain for GNU/Hurd

Builds a cross toolchain (binutils, gcc, glibc, MIG, Hurd libs) for
`x86_64-gnu` on a Linux host, plus the `9pfs` translator used to verify the
toolchain under the Hurd VM. Full recipe: `stuff/crosscompile_plan.md`.

## Committed files

| File | Purpose |
|---|---|
| `Dockerfile.hurd-x86_64-gnu` | Single-stage Docker builder (debian:trixie) |
| `Makefile` | Orchestrates both backends behind one UX |
| `cross-gnu.ini.in` | Meson cross-file template for the GNU/Hurd target (`@PREFIX@` substituted at build time) |
| `9p-server.py` | Optional python 9P2000.L server for the V5 mount test |
| `overlay_seed.py` | Seeds the per-checkout header overlay (`build/overlay-include`) from the shared prefix |
| `.dockerignore` | Keeps the Docker build context to this directory only |

## Backends

Host-local (default):

```sh
make -C toolchain toolchain          # stages 0–8: fetch … 9pfs
make -C toolchain 9pfs               # build just the verification ELF
make -C toolchain libpciaccess       # cross-build libpciaccess (GNU/Hurd target)
make -C toolchain verify-vm          # V2–V4 against the Hurd VM
```

Fresh checkout: the top-level `make toolchain` first runs `fetch-3p`,
which clones any missing 3p repos into `3p/` (never rewrites an existing
repo; a non-git directory at a target path is an error) and then pins
them to the verified commits. `make -C toolchain ...` (this directory)
assumes `3p/` is present.

The 3p sources the toolchain builds against (`mig`, `glibc`, `gnumach`,
`hurd`, `9pfs`, `libpciaccess`) are pinned to the exact commits that were
verified for this build; `3p/9pfs` is pristine upstream master (the extra link
libraries it needs are passed from the wrapper, not patched in).
`make -C toolchain 3p-pin` checks them out — it runs automatically
before any build, refuses to proceed when a repo has uncommitted changes,
and mounts the pinned tree read-only for Docker.

End-to-end mount test (V5), with the Hurd VM running and SSH on 2222:

```sh
python3 toolchain/9p-server.py ~/work/9p-root 127.0.0.1:1564 &
scp -P 2222 -i img/keys/root_p384 3p/9pfs/9pfs root@127.0.0.1:/tmp/9pfs
ssh -i img/keys/root_p384 -p 2222 root@127.0.0.1 \
    'settrans -c /host /tmp/9pfs 10.0.2.2:1564'
ssh -i img/keys/root_p384 -p 2222 root@127.0.0.1 'ls /host; cat /host/canary.txt'
```

`ssh -p 2222` needs `-i img/keys/root_p384` (the provisioned key). The
server uses unprivileged port 1564 (564 requires root). Verified outputs:
`stuff/crosscompile_verification.md`.

Docker (secondary; verified working; the container runs as the host user,
so artifacts land at host paths, not root-owned):

```sh
make -C toolchain toolchain BACKEND=docker
```

All artifacts land at host paths (`$HOME/opt/x86_64-gnu` for the installed
pipeline and the installed toolchain, and `build/` in the checkout for
out-of-tree build trees); nothing is copied into or out of containers. See the plan §4 for the layout.

## Per-checkout header overlay

The installed prefix is shared by every checkout, so its `include/` tree is
one mutable copy: concurrent header installs can replace files underneath
another checkout's build. Consumer targets can instead build against a
per-checkout copy at `build/overlay-include`:

```sh
make -C toolchain overlay-headers
# edit headers/MIG .defs under build/overlay-include/<...> in this checkout
make -C toolchain hurd-servers OVERLAY_INCLUDE=$PWD/build/overlay-include
make virtio-9p VIRTIO_DIR=$HOME/src/virtio-2 OVERLAY_INCLUDE=$PWD/build/overlay-include
```

From the top-level Makefile, `OVERLAY_INCLUDE` is forwarded to toolchain
sub-makes. When unset, it defaults to `$(PREFIX)/include`, so existing
builds are unchanged. The seeder is manifest-checked: locally edited
overlay files are kept on re-seed (exit 1; use `OVERLAY_FORCE=1` to
overwrite), upstream-deleted files are dropped only when unedited, and
symlinks such as `mach/machine -> x86_64` are preserved.

Consumers covered today:

- `hurd-servers`: configure receives `-isystem $(OVERLAY_INCLUDE)` before
  `-I$(PREFIX)/include`. The system-include form matters: parted headers
  contain legacy non-prototype declarations that GCC only tolerates in
  system headers, while the overlay still wins for `<device/device.defs>`,
  `<device/device.h>`, and other headers present in both trees.
- `9pfs`: receives the overlay through `CPATH` (overlay first, prefix
  second).
- Virtio drivers: `CPATH` gets the overlay first, and MIG stub generation
  uses `HURD_INCLUDE=$(OVERLAY_INCLUDE)` for both `-I` and `.defs`
  prerequisites. `HURD_PREFIX` remains the real install prefix; never point
  it at an include directory.

Known limits (by design — the overlay is opt-in):

- Seeding copies the *current* shared prefix. Seed after the prefix stages
  you depend on exist; if the prefix is rebuilt or reinstalled, re-seed.
  Untracked locally edited overlay files are preserved, but the manifest
  inside `build/` is also disposable: `rm -rf build` discards local edits.
- Editing an overlay header does not by itself invalidate every top-level
  stamp. In particular, `$(BUILD)/hurd-servers/.stamp` depends on the Hurd
  sources and `toolchain/Makefile`, not on overlay contents, so a VM-image
  build can reuse an older `hurd-servers` tree. Touch a Hurd source or
  remove the stamp/tree when testing header-only changes through image
  targets. Direct `make -C toolchain hurd-servers` always rebuilds its
  copied tree.
- Header/library pairs are not made atomic. If an overlay header declares
  an API whose library in the shared prefix is stale, the build can fail
  at link time (or, worse, link successfully against the wrong ABI). Keep
  overlay-only header edits compatible with the installed libraries, or
  rebuild/install the matching library first and re-seed.
- The Docker backend does not implement overlay seeding or the later
  host-local consumer stages (`hurd`, `libpciaccess`, `9pfs`, virtio,
  `hurd-servers`); use the host-local backend for overlay builds.
- `storeio` and the prefix-installing library targets (`hurd`, `libtrivfs`,
  `libirqhelp`, `libmachdev`, `hurd-libstore`, `glibc`, `mig`) deliberately
  keep using `$(PREFIX)/include`: they *produce* the shared prefix headers
  and libraries, so overlay-first include order there could create a
  self-referential install. The content-aware gates on those targets detect
  and repair a clobbered prefix instead.
