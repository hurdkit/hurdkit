# Toolchain orchestration for x86_64-gnu cross build.
# Backends: hostlocal (default, runs on this host) | docker (bind-mounts host dirs).
#
# Stages: fetch -> binutils -> gcc1 -> gnumach-headers -> mig -> gnumach -> glibc -> gcc2 -> hurd -> 9pfs
# Each stage skips when its artifact is already installed in the prefix, so an
# interrupted build is resumed by re-running the same target.
# MIG is a host tool built from the 3P/mig checkout (MIG 1.8+): the released
# 1.3.1 tarball does not register the basic C types the Hurd .defs files use.

REPO_ROOT := $(abspath ..)
# Install prefix for the cross toolchain.  A per-checkout prefix is
# selected via the environment (`PREFIX=... make ...`); `?=` honors
# both the environment and the command line.  The docker backend
# below ignores this and always uses ~/opt/x86_64-gnu.
PREFIX    ?= $(HOME)/opt/x86_64-gnu
# Runtime libexec directory inside the guest root filesystem.  The cross
# prefix is a host install path; programs such as startup and init embed
# configure's libexecdir (console-run, runsystem), so configure must use
# the guest path.
HURD_LIBEXECDIR ?= /usr/libexec
# The slave node of a pseudo terminal is a file of the guest filesystem, so
# only root may give it to another user: without a setuid root helper,
# grantpt and openpty fail for ordinary users.  The guest has the helper of
# Debian's libc-bin, /usr/lib/pt_chown.  libc.so carries that path, so
# configure gets the guest directory; make install gets the prefix's own,
# where the helper of this build lands unused.
GLIBC_PT_CHOWN_FLAGS = --enable-pt_chown --libexecdir=/usr/lib
GLIBC_INSTALL_DIRS = inst_libexecdir=$(PREFIX)/libexec
# Per-checkout build/output dirs under the repo root (see the top-level
# Makefile): a shared ~/work dir lets concurrent checkouts rm -rf each
# other's trees mid-build. PREFIX stays shared on purpose: it holds the
# installed cross toolchain, gated per stage, so rebuilding it per checkout
# would redo the gcc/glibc stages for every checkout.
BUILD     ?= $(REPO_ROOT)/build
SRC       ?= $(REPO_ROOT)/build/src
# Per-checkout shadow prefix for the MSI-sensitive artifacts (see the
# isolation note at the libpciaccess target): gnumach device headers install
# here in both modes; libirqhelp and libpciaccess install here under the
# opt-in MSI_X build, while the default INTx build installs and links them in
# the shared PREFIX so one checkout's MSI work cannot contaminate another's
# libraries.  The slow stages (binutils/gcc/glibc/mig) and libmachuser
# (generated MIG stubs, additive weak symbols) stay shared.
MSI_PREFIX ?= $(BUILD)/msi-prefix
NPROC     := $(shell nproc)
BACKEND   ?= hostlocal
# Build the kernel from a separate worktree when GNUMACH_DIR is overridden.
GNUMACH_DIR ?= $(REPO_ROOT)/3p/gnumach
# Keep the stable uniprocessor build as the default until SMP is verified.
GNUMACH_NCPUS ?= 1
GNUMACH_NCPUS_IS_SMP := $(shell test "$(GNUMACH_NCPUS)" -gt 1 2>/dev/null && echo yes)
GNUMACH_NCPUS_OPTION := $(if $(GNUMACH_NCPUS_IS_SMP),--enable-ncpus=$(GNUMACH_NCPUS))
GNUMACH_TICKLESS ?= no
GNUMACH_TICKLESS_OPTION := $(if $(filter yes,$(GNUMACH_TICKLESS)),--enable-tickless)
GNUMACH_DEVICE_DRIVERS ?=
GNUMACH_DEVICE_DRIVERS_OPTION := $(if $(GNUMACH_DEVICE_DRIVERS),--enable-device-drivers=$(GNUMACH_DEVICE_DRIVERS))
GNUMACH_COUNTERS ?= no
GNUMACH_COUNTERS_OPTION := $(if $(filter yes,$(GNUMACH_COUNTERS)),--enable-counters)
CFLAGS ?= -O2 -g -Wall

SSH_PORT ?= 2222

# Dynamic-symbol test for a library's exported symbol, used by the
# skip checks and gates below: a header/existence-only skip misses
# .c-only changes, and a stale prefix library wedges virtio drivers at
# lazy PLT resolution instead of failing the link.
lib_has_symbol = $(PREFIX)/bin/x86_64-gnu-nm -D $(1) 2>/dev/null | grep -qE ' [TW] $(2)$$'
# Archive variant (no -D): symbol exported by any object in the .a.
lib_has_archive_symbol = $(PREFIX)/bin/x86_64-gnu-nm $(1) 2>/dev/null | grep -qE ' T $(2)$$'

# libpciaccess install prefix follows the build mode: the default INTx
# build links the shared PREFIX (as do pci-arbiter and the default virtio
# drivers), while the opt-in MSI-X build uses the per-checkout shadow
# MSI_PREFIX. Keeping this in one variable means `make libpciaccess`
# refreshes the archive the default build actually links.
LIBPCIACCESS_PREFIX = $(if $(filter 1,$(VIRTIO_MSIX)),$(MSI_PREFIX),$(PREFIX))
LIBPCIACCESS_FP_FILE = $(LIBPCIACCESS_PREFIX)/lib/libpciaccess.fp
# libirqhelp uses the same mode boundary: INTx virtio drivers link -lirqhelp
# from the shared PREFIX, while MSI-X drivers and the shipped image use the
# shadow MSI_PREFIX copy.
LIBIRQHELP_PREFIX = $(if $(filter 1,$(VIRTIO_MSIX)),$(MSI_PREFIX),$(PREFIX))
# Fingerprint of the pinned source tree (HEAD plus file contents) so
# .c-only changes and pin moves invalidate the installed library even when
# the public header is unchanged. FORCE_LIBPCIACCESS=1 skips the reuse check.
LIBPCIACCESS_SRC_FP := $(shell { cd $(REPO_ROOT)/3p/libpciaccess 2>/dev/null && git rev-parse HEAD 2>/dev/null; find $(REPO_ROOT)/3p/libpciaccess/src $(REPO_ROOT)/3p/libpciaccess/include $(REPO_ROOT)/3p/libpciaccess/meson.build -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 sha256sum 2>/dev/null; } | sha256sum | cut -d' ' -f1)
FORCE_LIBPCIACCESS ?= 0

BINUTILS_VER := 2.46.1
GCC_VER      := 15.3.0

.PHONY: all toolchain toolchain-clean fetch \
	binutils gcc1 gnumach-headers gnumach gnumach-kernel glibc gcc2 \
	mig hurd hurd-headers libpciaccess libpciaccess-clean libtrivfs libmachdev libirqhelp libuuid \
	gpg-error gcrypt \
	hurd-libstore parted storeio hurd-servers \
	virtio-9p virtio-balloon virtio-blk virtio-net virtio-gpu virtio-input virtio-serial virtio-vsock virtio-msix-tree 9pfs verify-vm \
	clean tooldir 3p-pin glibc-rebuild glibc-build glibc-configure glibc-clean overlay-headers \
	prefix-audit prefix-repair \
	virtio-clean

FORCE:

# The verified 3p checkouts, pinned to exact SHAs (see
# stuff/crosscompile_plan.md, "3p source pins"). The shared 3p checkout is
# mounted read-only by the docker backend, so the pin is applied on the host
# before either backend builds. The 9pfs pin is pristine upstream master.
# The 3p source URLs and verified pins live in toolchain/pins.mk, shared
# with the top-level Makefile, whose fetch-3p target clones the checkouts.
include pins.mk

# Pin the 3p repos to their pins.mk refs: an exact SHA (detached HEAD) or,
# with an "@branch" pin, the named branch checked out with tracking, so an
# upstream push moves the pin forward on the next 3p-pin run. No-op when
# already pinned. Refuses to proceed if a repo has uncommitted changes (it
# may be shared with other work) or if the pinned commit is unavailable
# (network or wrong checkout; restore the pinned 3p tree).
3p-pin:
	@set -e; \
	for spec in $(3P_PINS); do \
	    repo=$${spec%%:*}; sha=$${spec#*:}; dir=$(REPO_ROOT)/3p/$$repo; \
	    remote=origin; \
	    for rs in $(3P_PIN_REMOTES); do \
	        if [ "$${rs%%:*}" = "$$repo" ]; then remote=$${rs#*:}; fi; \
	    done; \
	    git -C $$dir rev-parse --git-dir >/dev/null 2>&1 || { \
	        echo "3p-pin: $$dir is not a git repo"; exit 1; \
	    }; \
	    if [ "$${sha#@}" != "$$sha" ]; then \
	        branch=$${sha#@}; \
	        if ! git -C $$dir rev-parse -q --verify "refs/heads/$$branch" >/dev/null; then \
	            echo "3p-pin: $$repo: branch $$branch not present locally; fetching from $$remote"; \
	            git -C $$dir fetch $$remote "$$branch:$$branch" || { \
	                echo "3p-pin: fetch failed for $$repo; restore the pinned 3p checkout"; \
	                exit 1; \
	            }; \
	        fi; \
	        if ! git -C $$dir diff --quiet || ! git -C $$dir diff --cached --quiet; then \
	            echo "3p-pin: $$repo has uncommitted changes; commit or stash them before pinning"; \
	            exit 1; \
	        fi; \
	        cur=$$(git -C $$dir rev-parse --abbrev-ref HEAD); \
	        if [ "$$cur" = "$$branch" ]; then \
	            echo "3p-pin: $$repo already on branch $$branch"; \
	            git -C $$dir fetch $$remote "$$branch" || true; \
	            git -C $$dir merge --ff-only "$$remote/$$branch" >/dev/null 2>&1 || true; \
	        else \
	            echo "3p-pin: $$repo $$cur -> branch $$branch"; \
	            git -C $$dir checkout "$$branch" --; \
	        fi; \
	        git -C $$dir fetch $$remote >/dev/null 2>&1 || true; \
	        git -C $$dir branch --set-upstream-to=$$remote/$$branch "$$branch" >/dev/null 2>&1 || true; \
	    else \
	        if ! git -C $$dir cat-file -e $$sha^{commit} 2>/dev/null; then \
	            echo "3p-pin: $$repo: pinned commit $$sha not present locally; fetching from $$remote"; \
	            git -C $$dir fetch $$remote $$sha || { \
	                echo "3p-pin: fetch failed for $$repo; restore the pinned 3p checkout"; \
	                exit 1; \
	            }; \
	        fi; \
	        if ! git -C $$dir diff --quiet || ! git -C $$dir diff --cached --quiet; then \
	            echo "3p-pin: $$repo has uncommitted changes; commit or stash them before pinning"; \
	            exit 1; \
	        fi; \
	        cur=$$(git -C $$dir rev-parse HEAD); \
	        if [ "$$cur" = "$$sha" ]; then \
	            echo "3p-pin: $$repo already at pinned commit $$sha"; \
	        else \
	            echo "3p-pin: $$repo $$cur -> $$sha (detached HEAD)"; \
	            echo "3p-pin: ('git -C 3p/$$repo checkout <branch>' to move back)"; \
	            git -C $$dir checkout --detach $$sha; \
	        fi; \
	    fi; \
	done

all: toolchain

# --- host-local backend ------------------------------------------------------

ifeq ($(BACKEND),hostlocal)

toolchain: 3p-pin fetch binutils gcc1 gnumach mig glibc gcc2 gpg-error gcrypt hurd libpciaccess libtrivfs libirqhelp libmachdev hurd-libstore libuuid parted 9pfs virtio-9p

fetch: 3p-pin | $(SRC) $(BUILD)
	cd $(SRC) && \
	    test -f binutils-$(BINUTILS_VER).tar.xz || wget -q https://ftp.gnu.org/gnu/binutils/binutils-$(BINUTILS_VER).tar.xz && \
	    test -f gcc-$(GCC_VER).tar.xz || wget -q https://ftp.gnu.org/gnu/gcc/gcc-$(GCC_VER)/gcc-$(GCC_VER).tar.xz && \
	    test -d binutils-$(BINUTILS_VER) || tar xf binutils-$(BINUTILS_VER).tar.xz && \
	    test -d gcc-$(GCC_VER) || tar xf gcc-$(GCC_VER).tar.xz

$(SRC) $(BUILD):
	mkdir -p $@

binutils: fetch
	@if [ -x "$(PREFIX)/bin/x86_64-gnu-as" ]; then \
	    echo "(skipping: x86_64-gnu-as already installed)"; \
	else \
	    rm -rf $(BUILD)/binutils && mkdir -p $(BUILD)/binutils && cd $(BUILD)/binutils && \
	    $(SRC)/binutils-$(BINUTILS_VER)/configure --target=x86_64-gnu \
	        --prefix=$(PREFIX) --disable-werror --disable-nls && \
	    make -j$(NPROC) && \
	    make install && \
	    rm -rf $(BUILD)/binutils; \
	fi
	@echo "=== gate: binutils ==="
	$(PREFIX)/bin/x86_64-gnu-as --version | head -1

gcc1: binutils
	@if [ -x "$(PREFIX)/bin/x86_64-gnu-gcc" ] && ls $(PREFIX)/lib/gcc/x86_64-gnu/*/libgcc.a >/dev/null 2>&1; then \
	    echo "(skipping: x86_64-gnu-gcc already installed)"; \
	else \
	    rm -rf $(BUILD)/gcc-1 && mkdir -p $(BUILD)/gcc-1 && cd $(BUILD)/gcc-1 && \
	    PATH=$(PREFIX)/bin:$$PATH \
	    $(SRC)/gcc-$(GCC_VER)/configure --target=x86_64-gnu \
	        --prefix=$(PREFIX) --enable-languages=c --without-headers \
	        --disable-shared --disable-multilib --disable-nls --disable-threads && \
	    PATH=$(PREFIX)/bin:$$PATH make all-gcc -j$(NPROC) && \
	    make install-gcc && \
	    PATH=$(PREFIX)/bin:$$PATH make all-target-libgcc -j$(NPROC) && \
	    make install-target-libgcc && \
	    rm -rf $(BUILD)/gcc-1; \
	fi
	@echo "=== gate: gcc stage 1 ==="
	printf 'int x;\n' > $(BUILD)/t.c
	$(PREFIX)/bin/x86_64-gnu-gcc -c $(BUILD)/t.c -o $(BUILD)/t.o && file $(BUILD)/t.o
	ls $(PREFIX)/lib/gcc/x86_64-gnu/*/libgcc.a

# Install gnumach headers from a fresh copy of the pin into prefix $(1).
# The PREFIX install and the independent MSI_PREFIX shadow copy below
# run the same configure+install-data recipe; keep it in one place so a
# configure-flag change cannot land in only one of them.  Shadow-only
# means: consumers prepend $(MSI_PREFIX)/include, so this checkout's
# device.defs (with its MSI routines) wins over the shared prefix copy.
define install_gnumach_headers
	rm -rf $(BUILD)/gnumach-src $(BUILD)/gnumach && \
	cp -a $(REPO_ROOT)/3p/gnumach $(BUILD)/gnumach-src && \
	cd $(BUILD)/gnumach-src && autoreconf -i && \
	mkdir -p $(BUILD)/gnumach && cd $(BUILD)/gnumach && \
	$(BUILD)/gnumach-src/configure --prefix=$(1) --host=x86_64-gnu && \
	make install-data && \
	rm -rf $(BUILD)/gnumach-src $(BUILD)/gnumach
endef

# Install the gnumach headers only.  The generated MIG headers belong to the
# gnumach target below, which needs mig; mig in turn is built against these
# headers, so a fresh host has to run gnumach-headers -> mig -> gnumach.
gnumach-headers: gcc1
	@if cmp -s $(REPO_ROOT)/3p/gnumach/include/device/device.defs \
	            $(PREFIX)/include/device/device.defs 2>/dev/null \
	    && cmp -s $(REPO_ROOT)/3p/gnumach/include/mach/message.h \
	            $(PREFIX)/include/mach/message.h 2>/dev/null; then \
	    echo "(skipping: gnumach headers already installed)"; \
	else \
	    echo "gnumach: (re)installing headers (installed copies differ from 3p/gnumach)"; \
	    $(call install_gnumach_headers,$(PREFIX)) && \
	    $(call install_gnumach_headers,$(MSI_PREFIX)); \
	fi
	# Shadow-prefix header copy, independent of the PREFIX skip above:
	# keeps this checkout's device.defs (with its MSI routines) the
	# source consumers prepend, instead of the shared prefix copy.
	@if ! cmp -s $(REPO_ROOT)/3p/gnumach/include/device/device.defs \
	            $(MSI_PREFIX)/include/device/device.defs 2>/dev/null; then \
	    echo "gnumach: (re)installing shadow headers into $(MSI_PREFIX)"; \
	    $(call install_gnumach_headers,$(MSI_PREFIX)); \
	fi

# Generate the shadow MIG headers.  mig is a prerequisite: on a fresh host it
# does not exist yet when the headers above are installed.
gnumach: gnumach-headers mig
	# Generated MIG headers (device.h, device_request.h) are not part
	# of install-data; generate them from the shadow defs so consumers
	# prepending MSI_PREFIX see this checkout's device subsystem.
	@if ! grep -q "device_intr_alloc_msi" $(MSI_PREFIX)/include/device/device.h 2>/dev/null; then \
	    echo "gnumach: (re)generating shadow device MIG headers"; \
	    mkdir -p $(MSI_PREFIX)/include/device && \
	    PATH=$(PREFIX)/bin:$$PATH $(PREFIX)/bin/mig -header $(MSI_PREFIX)/include/device/device.h \
	        -user /dev/null -server /dev/null \
	        $(MSI_PREFIX)/include/device/device.defs && \
	    PATH=$(PREFIX)/bin:$$PATH $(PREFIX)/bin/mig -header $(MSI_PREFIX)/include/device/device_request.h \
	        -user /dev/null -server /dev/null \
	        $(MSI_PREFIX)/include/device/device_request.defs; \
	fi
	@echo "=== gate: gnumach headers ==="
	ls -l $(PREFIX)/include/mach/machine
	ls $(PREFIX)/include/mach/machine/vm_types.h >/dev/null
	ls $(PREFIX)/include/mach/message.h >/dev/null
	ls $(PREFIX)/include/mach/exc.defs >/dev/null
	@cmp -s $(REPO_ROOT)/3p/gnumach/include/device/device.defs \
	        $(PREFIX)/include/device/device.defs || { \
	    echo "gate: installed device.defs differs from 3p/gnumach (concurrent checkout clobbered the shared prefix?)" >&2; exit 1; }

# Build the gnumach kernel binary itself (the gnumach target above does
# not build one), from the pinned 3p/gnumach checkout, for use as
# CUSTOM_KERNEL in a kernel-stage image (see the top-level Makefile).  The
# kernel needs -mcmodel=kernel, which only the cross gcc accepts; configure
# run without the cross tools in PATH silently records the host "CC = gcc"
# and only the build fails later (with broken objects, e.g. an empty symbol
# table).  So CC and MIG are passed to configure -- AC_ARG_VAR(MIG) and the
# standard CC override put them into the generated Makefile -- and the
# plain make afterwards needs no overrides.  A build dir configured
# without them must be reconfigured, never built in place by hand.
gnumach-kernel: gnumach mig
	@case "$(GNUMACH_NCPUS)" in \
	    ''|*[!0-9]*) echo "gnumach-kernel: GNUMACH_NCPUS must be a positive integer" >&2; exit 1 ;; \
	esac; \
	test "$(GNUMACH_NCPUS)" -ge 1 || { echo "gnumach-kernel: GNUMACH_NCPUS must be at least 1" >&2; exit 1; }
	rm -rf $(BUILD)/gnumach-kernel-src $(BUILD)/gnumach-kernel
	cp -a $(GNUMACH_DIR) $(BUILD)/gnumach-kernel-src
	cd $(BUILD)/gnumach-kernel-src && autoreconf -i
	mkdir -p $(BUILD)/gnumach-kernel && cd $(BUILD)/gnumach-kernel && \
	    PATH=$(PREFIX)/bin:$$PATH \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc MIG=$(PREFIX)/bin/mig \
	    $(BUILD)/gnumach-kernel-src/configure --prefix=$(PREFIX) \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu \
	        $(GNUMACH_NCPUS_OPTION) $(GNUMACH_TICKLESS_OPTION) $(GNUMACH_DEVICE_DRIVERS_OPTION) $(GNUMACH_COUNTERS_OPTION) && \
	    PATH=$(PREFIX)/bin:$$PATH make -j$(NPROC)
	@echo "=== gate: gnumach kernel ==="
	grep -q '^CC = $(PREFIX)/bin/x86_64-gnu-gcc$$' $(BUILD)/gnumach-kernel/Makefile || { echo "gnumach-kernel: Makefile did not record the cross compiler" >&2; exit 1; }
	file $(BUILD)/gnumach-kernel/gnumach
	file $(BUILD)/gnumach-kernel/gnumach | grep -q 'ELF 64-bit.*statically linked' || { echo "gnumach-kernel: kernel binary is not a static x86-64 ELF" >&2; exit 1; }
	$(PREFIX)/bin/x86_64-gnu-nm $(BUILD)/gnumach-kernel/gnumach | \
	    grep -q irq_disable_count_held && \
	    echo "gate: kernel carries the shared-IRQ fixes (irq_disable_count_held)"
ifeq ($(GNUMACH_NCPUS_IS_SMP),yes)
	grep -q '^#define NCPUS $(GNUMACH_NCPUS)$$' $(BUILD)/gnumach-kernel/config.h || { echo "gnumach-kernel: config.h has the wrong NCPUS" >&2; exit 1; }
	grep -q '^#define MULTIPROCESSOR 1$$' $(BUILD)/gnumach-kernel/config.h || { echo "gnumach-kernel: config.h does not enable MULTIPROCESSOR" >&2; exit 1; }
	$(PREFIX)/bin/x86_64-gnu-nm $(BUILD)/gnumach-kernel/gnumach | grep -q ' smp_init$$' || { echo "gnumach-kernel: smp_init is missing" >&2; exit 1; }
	$(PREFIX)/bin/x86_64-gnu-nm $(BUILD)/gnumach-kernel/gnumach | grep -q ' smp_startup_cpus$$' || { echo "gnumach-kernel: smp_startup_cpus is missing" >&2; exit 1; }
endif

# Hurd's interface definitions (.defs) are compiled by glibc's MIG rules
# before the Hurd libraries themselves are built, so install the public
# headers and .defs into the prefix first.
hurd-headers: gcc1
	@if cmp -s $(REPO_ROOT)/3p/hurd/hurd/io.defs $(PREFIX)/include/hurd/io.defs 2>/dev/null \
	    && cmp -s $(REPO_ROOT)/3p/hurd/libirqhelp/irqhelp.h $(PREFIX)/include/hurd/irqhelp.h 2>/dev/null; then \
	    echo "(skipping: hurd headers already installed)"; \
	else \
	    echo "hurd-headers: (re)installing (installed copies differ from 3p/hurd)"; \
	    mkdir -p $(PREFIX)/include/hurd && \
	    cp -f $(REPO_ROOT)/3p/hurd/hurd/*.defs $(REPO_ROOT)/3p/hurd/hurd/*.h $(PREFIX)/include/hurd/ && \
	    cp -f $(REPO_ROOT)/3p/hurd/libirqhelp/irqhelp.h $(PREFIX)/include/hurd/irqhelp.h; \
	fi
	@echo "=== gate: hurd headers ==="
	ls $(PREFIX)/include/hurd/io.defs $(PREFIX)/include/hurd/hurd_types.h >/dev/null
	@cmp -s $(REPO_ROOT)/3p/hurd/libirqhelp/irqhelp.h $(PREFIX)/include/hurd/irqhelp.h || { \
	    echo "gate: installed hurd/irqhelp.h differs from 3p/hurd (concurrent checkout clobbered the shared prefix?)" >&2; exit 1; }

# Libraries this stage installs that consumers require (libpciaccess links
# machuser/hurduser; the image ships them all).  The skip predicate checks
# every one so a partial prefix cleanup rebuilds glibc instead of skipping
# on libc alone.
GLIBC_REQUIRED_LIBS := \
	libc.so.* libc_malloc_debug.so.* libpthread.so.* \
	libhurduser.so.* libmachuser.so.* libm.so.* libdl.so.* \
	librt.so.* libanl.so.* libresolv.so.* libBrokenLocale.so.*
glibc: gnumach mig hurd-headers
	@if ls $(addprefix $(PREFIX)/lib/,$(GLIBC_REQUIRED_LIBS)) >/dev/null 2>&1; then \
	    echo "(skipping: libc already installed)"; \
	else \
	    rm -rf $(BUILD)/glibc && mkdir -p $(BUILD)/glibc && cd $(BUILD)/glibc && \
	    PATH=$(PREFIX)/bin:$$PATH \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc \
	    CXX=false \
	    CPPFLAGS="-idirafter $(REPO_ROOT)/3p/hurd -idirafter $(PREFIX)/include -DUNIXOID_TRAPS=0" \
	    CPATH=$(PREFIX)/include \
	    $(REPO_ROOT)/3p/glibc/configure --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --enable-obsolete-rpc --disable-multilib $(GLIBC_PT_CHOWN_FLAGS) && \
	    PATH=$(PREFIX)/bin:$$PATH make -j$(NPROC) MIG="$(PREFIX)/bin/mig -I$(PREFIX)/include" && \
	    PATH=$(PREFIX)/bin:$$PATH make install MIG="$(PREFIX)/bin/mig -I$(PREFIX)/include" $(GLIBC_INSTALL_DIRS) && \
	    rm -rf $(BUILD)/glibc; \
	fi
	@echo "=== gate: glibc ==="
	ls $(addprefix $(PREFIX)/lib/,$(GLIBC_REQUIRED_LIBS)) >/dev/null

# Stage 2 builds without --with-sysroot (see the stage 6 note in
# stuff/crosscompile_plan.md), so the target tools, libraries and headers
# resolve through the $(PREFIX)/x86_64-gnu tooldir. Because that tooldir
# include dir is on the compiler's default system include path, the Hurd
# configures below must not pass "-I$(PREFIX)/include" or CPATH for it:
# GCC demotes a duplicate system directory to its system position anyway,
# and a plain -I copy would shadow in-tree headers that must win (for
# example pfinet's bundled Linux <net/route.h> and its #include_next chain
# into glibc). The prefix headers are found with no flags at all. binutils populates
# tooldir/bin itself; include and lib have no flat equivalent after the
# prefix install and are created here as symlinks. The binutils install
# already creates a real tooldir/lib (for lib/ldscripts), so a real
# directory is merged into the prefix directory before it is replaced by
# the symlink; leaving it in place hides glibc from gcc stage 2
# ("cannot find crti.o", "cannot find -lc"). Idempotent.
tooldir:
	@mkdir -p $(PREFIX)/x86_64-gnu
	@for d in include lib; do \
	    t=$(PREFIX)/x86_64-gnu/$$d; \
	    if [ -d $$t ] && [ ! -L $$t ]; then \
	        echo "tooldir: merging $$t into $(PREFIX)/$$d"; \
	        mkdir -p $(PREFIX)/$$d && cp -a $$t/. $(PREFIX)/$$d/ && rm -rf $$t || exit 1; \
	    fi; \
	    ln -sfnT $(PREFIX)/$$d $$t || exit 1; \
	done


# Canonical cross-gnu step: rebuild and reinstall glibc once the full
# compiler (C and C++) exists, so glibc configures against it instead of
# falling back to the C variant for its C++ support bits. Mirrors the
# manual rebuild done on 2026-11-13 (see stuff/crosscompile_plan.md,
# Stage 6). Not part of the default `toolchain` chain: the C-fallback
# initial glibc is what the verification matrix ran against first, and
# re-running it from scratch is occasionally desirable but never required.
# Incremental glibc rebuilds (split from glibc-rebuild): the build
# tree at $(BUILD)/glibc is kept between runs.  glibc-configure does
# a clean configure (use after changing PREFIX/configure flags, or
# when the tree is stale); glibc-build just runs make+install in the
# existing tree, so touching one 3p/glibc source file rebuilds only
# what changed (seconds) instead of a full reconfigure+rebuild.
# glibc-clean removes the build tree.  glibc-rebuild is the original
# clean+configure+build+remove-tree behaviour, kept for from-scratch
# rebuilds; note it discards the incremental tree.
GLIBC_BUILD_DIR := $(BUILD)/glibc
GLIBC_CONFIGURE_ENV = PATH=$(PREFIX)/bin:$$PATH \
	CXX=$(PREFIX)/bin/x86_64-gnu-g++ \
	CPPFLAGS="-idirafter $(REPO_ROOT)/3p/hurd -idirafter $(PREFIX)/include -DUNIXOID_TRAPS=0" \
	CPATH=$(PREFIX)/include

glibc-clean:
	rm -rf $(GLIBC_BUILD_DIR)

glibc-configure: gcc2
	rm -rf $(GLIBC_BUILD_DIR) && mkdir -p $(GLIBC_BUILD_DIR) && cd $(GLIBC_BUILD_DIR) && \
	$(GLIBC_CONFIGURE_ENV) \
	$(REPO_ROOT)/3p/glibc/configure --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	    --enable-obsolete-rpc --disable-multilib $(GLIBC_PT_CHOWN_FLAGS)
	@echo "=== gate: glibc configured in $(GLIBC_BUILD_DIR) ==="

glibc-build: gcc2
	@test -f $(GLIBC_BUILD_DIR)/config.h || { \
	    echo "glibc-build: no configured tree at $(GLIBC_BUILD_DIR); run 'make glibc-configure' first" >&2; \
	    exit 1; }
	cd $(GLIBC_BUILD_DIR) && \
	PATH=$(PREFIX)/bin:$$PATH make -j$(NPROC) MIG="$(PREFIX)/bin/mig -I$(PREFIX)/include" && \
	PATH=$(PREFIX)/bin:$$PATH make install MIG="$(PREFIX)/bin/mig -I$(PREFIX)/include" $(GLIBC_INSTALL_DIRS)
	@echo "=== gate: glibc (incremental) rebuilt against x86_64-gnu-g++ ==="
	ls $(PREFIX)/lib/libc.so.* >/dev/null

glibc-rebuild: gcc2
	rm -rf $(BUILD)/glibc && mkdir -p $(BUILD)/glibc && cd $(BUILD)/glibc && \
	$(GLIBC_CONFIGURE_ENV) \
	$(REPO_ROOT)/3p/glibc/configure --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	    --enable-obsolete-rpc --disable-multilib $(GLIBC_PT_CHOWN_FLAGS) && \
	PATH=$(PREFIX)/bin:$$PATH make -j$(NPROC) MIG="$(PREFIX)/bin/mig -I$(PREFIX)/include" && \
	PATH=$(PREFIX)/bin:$$PATH make install MIG="$(PREFIX)/bin/mig -I$(PREFIX)/include" $(GLIBC_INSTALL_DIRS) && \
	rm -rf $(BUILD)/glibc
	@echo "=== gate: glibc rebuilt against x86_64-gnu-g++ ==="
	ls $(PREFIX)/lib/libc.so.* >/dev/null

gcc2: glibc tooldir
	@if [ -x "$(PREFIX)/bin/x86_64-gnu-g++" ]; then \
	    echo "(skipping: gcc stage 2 already installed)"; \
	else \
	    rm -rf $(BUILD)/gcc-2 && mkdir -p $(BUILD)/gcc-2 && cd $(BUILD)/gcc-2 && \
	    PATH=$(PREFIX)/bin:$$PATH \
	    $(SRC)/gcc-$(GCC_VER)/configure --target=x86_64-gnu \
	        --prefix=$(PREFIX) --enable-languages=c,c++ \
	        --enable-threads=posix --disable-multilib && \
	    PATH=$(PREFIX)/bin:$$PATH make -j$(NPROC) && \
	    make install && \
	    rm -rf $(BUILD)/gcc-2; \
	fi
	@echo "=== gate: gcc stage 2 ==="
	$(PREFIX)/bin/x86_64-gnu-g++ --version | head -1
	ls $(PREFIX)/lib/gcc/x86_64-gnu/*/libgcc.a

# MIG is a host tool: it runs on the build machine and emits target-independent
# C. The 3P checkout is newer than the released 1.3.1 tarball and registers the
# basic C types (int, char, short) that the Hurd .defs files refer to, which
# the released tarball rejects. The checkout ships no generated configure
# script and autoreconf writes into the source tree, so build from a copy.
# Depends on the installed gnumach headers (TARGET_CPPFLAGS below), not on the
# gnumach target: that one needs mig to generate its shadow headers.
mig: gnumach-headers
	@if [ -x "$(PREFIX)/bin/mig" ]; then \
	    echo "(skipping: mig already installed)"; \
	else \
	    rm -rf $(BUILD)/mig-src $(BUILD)/mig && \
	    cp -a $(REPO_ROOT)/3p/mig $(BUILD)/mig-src && \
	    cd $(BUILD)/mig-src && autoreconf -i && \
	    mkdir -p $(BUILD)/mig && cd $(BUILD)/mig && \
	    PATH=$(PREFIX)/bin:$$PATH $(BUILD)/mig-src/configure --prefix=$(PREFIX) \
	        --target=x86_64-gnu --host=x86_64-pc-linux-gnu --build=x86_64-pc-linux-gnu \
	        --program-prefix= TARGET_CPPFLAGS="-I$(PREFIX)/include" && \
	    PATH=$(PREFIX)/bin:$$PATH make -j$(NPROC) && \
	    make install && \
	    rm -rf $(BUILD)/mig-src $(BUILD)/mig; \
	fi
	@echo "=== gate: mig ==="
	$(PREFIX)/bin/mig --help | head -1

# Libraries installed into the shared prefix by the hurd stage.  Keep in
# sync with HURD_PREFIX_LIBS in the top-level Makefile: clean-shared
# deletes them, so `make toolchain` must rebuild and reinstall them.
HURD_STAGE_LIBS := libshouldbeinlibc libihash libps libiohelp \
	libports libcons libpipe libpager libfshelp libftpconn \
	libhurd-slab libbpf libhurdbugaddr
HURD_STAGE_ARTIFACTS = $(addprefix $(PREFIX)/lib/,$(foreach lib,$(HURD_STAGE_LIBS),$(lib).a $(lib)_pic.a $(lib).so))

hurd: mig glibc
	@if ls $(HURD_STAGE_ARTIFACTS) >/dev/null 2>&1; then \
	    echo "(skipping: hurd libraries already installed)"; \
	else \
	    rm -rf $(BUILD)/hurd-src $(BUILD)/hurd && \
	    cp -a $(REPO_ROOT)/3p/hurd $(BUILD)/hurd-src && \
	    cd $(BUILD)/hurd-src && \
	    sed -i -e '/^if test "x$$cross_compiling" = "xyes"; then$$/,/^fi$$/d' configure.ac && \
	    autoreconf -i && \
	    export PATH=$(PREFIX)/bin:$$PATH && \
	    mkdir -p $(BUILD)/hurd && cd $(BUILD)/hurd && \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc MIG=$(PREFIX)/bin/mig \
	    CPPFLAGS="" LDFLAGS="-L$(PREFIX)/lib" \
	    $(BUILD)/hurd-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --without-parted --without-libtirpc --without-libdaemon \
	        --without-rump --without-acpica --without-libcrypt --disable-profile && \
	    hurd_version=$$(sed -n 's/^package-version := //p' config.make); \
	    sed -e "s/MASTER_HURD_VERSION/\"$$hurd_version\"/" \
	        < $(BUILD)/hurd-src/version.h.in > $(BUILD)/hurd/version.h && \
	    for d in $(HURD_STAGE_LIBS); do \
	        make -C $$d || exit 1; \
	    done && \
	    for d in $(HURD_STAGE_LIBS); do \
	        make -C $$d install || exit 1; \
	    done && \
	    make -C hurd install-headers && \
	    rm -rf $(BUILD)/hurd-src $(BUILD)/hurd; \
	fi
	@echo "=== gate: hurd libraries ==="
	ls $(HURD_STAGE_ARTIFACTS) $(PREFIX)/include/hurd/io.h >/dev/null

# libpciaccess is built with meson, not autotools. The GNU/Hurd backend is
# selected by the cross file's system = 'gnu'; the pinned upstream commit
# (e33aa5fd) adds the machuser/hurduser libraries that backend needs.
# zlib is disabled: the translator does not read compressed pci.ids, and the
# host's zlib is a Linux build that must not end up in a Hurd binary.
# Depends on glibc because the GNU/Hurd backend links machuser/hurduser:
# after clean-shared/clean-artifacts a direct image-build invocation of this
# target must reinstall glibc instead of failing Meson's find_library.
libpciaccess: glibc
	@command -v meson >/dev/null 2>&1 || { \
	    echo "libpciaccess: meson is required on the host"; exit 1; \
	}
	@command -v ninja >/dev/null 2>&1 || { \
	    echo "libpciaccess: ninja is required on the host"; exit 1; \
	}
	@set -e; \
	fp='$(LIBPCIACCESS_SRC_FP)'; \
	fpfile='$(LIBPCIACCESS_FP_FILE)'; \
	libdir='$(LIBPCIACCESS_PREFIX)/lib'; \
	incdir='$(LIBPCIACCESS_PREFIX)/include'; \
	inst_fp=$$(cat "$$fpfile" 2>/dev/null || true); \
	need_shared=no; need_static=no; \
	if [ "$(FORCE_LIBPCIACCESS)" = 1 ] \
	    || [ ! -f "$$libdir/libpciaccess.so" ] \
	    || ! cmp -s $(REPO_ROOT)/3p/libpciaccess/include/pciaccess.h \
	                 "$$incdir/pciaccess.h" 2>/dev/null \
	    || [ "$$inst_fp" != "$$fp" ] \
	    || { [ "$(VIRTIO_MSIX)" = 1 ] \
	         && ! $(PREFIX)/bin/x86_64-gnu-nm -D "$$libdir/libpciaccess.so" 2>/dev/null \
	              | grep -qE ' [TW] pci_device_get_msix_info$$'; }; then \
	    need_shared=yes; \
	fi; \
	if [ "$(FORCE_LIBPCIACCESS)" = 1 ] \
	    || [ ! -f "$$libdir/libpciaccess.a" ] \
	    || [ "$$inst_fp" != "$$fp" ]; then \
	    need_static=yes; \
	fi; \
	if [ "$$need_shared" = no ] && [ "$$need_static" = no ]; then \
	    echo "(skipping: libpciaccess already installed)"; \
	else \
	    echo "libpciaccess: (re)building (source fingerprint, header, or MSI-X gate changed)"; \
	    if [ "$$need_shared" = yes ]; then \
	        test -f $(PREFIX)/include/hurd/pci.h || \
	            cp -f $(REPO_ROOT)/3p/hurd/hurd/pci.h $(PREFIX)/include/hurd/; \
	        rm -rf $(BUILD)/libpciaccess && mkdir -p $(BUILD)/libpciaccess/build && \
	        sed -e "s|@PREFIX@|$(PREFIX)|g" $(REPO_ROOT)/toolchain/cross-gnu.ini.in \
	            > $(BUILD)/libpciaccess/cross.ini && \
	        meson setup $(BUILD)/libpciaccess/build $(REPO_ROOT)/3p/libpciaccess \
	            --cross-file $(BUILD)/libpciaccess/cross.ini \
	            -Dzlib=disabled -Dprefix=$(LIBPCIACCESS_PREFIX) -Dlibdir=lib && \
	        meson compile -C $(BUILD)/libpciaccess/build && \
	        meson install -C $(BUILD)/libpciaccess/build && \
	        rm -rf $(BUILD)/libpciaccess || exit 1; \
	    fi; \
	    if [ "$$need_static" = yes ]; then \
	        rm -rf $(BUILD)/libpciaccess-static && \
	        mkdir -p $(BUILD)/libpciaccess-static/build && \
	        sed -e "s|@PREFIX@|$(PREFIX)|g" $(REPO_ROOT)/toolchain/cross-gnu.ini.in \
	            > $(BUILD)/libpciaccess-static/cross.ini && \
	        meson setup $(BUILD)/libpciaccess-static/build $(REPO_ROOT)/3p/libpciaccess \
	            --cross-file $(BUILD)/libpciaccess-static/cross.ini \
	            -Dzlib=disabled -Dprefix=$(LIBPCIACCESS_PREFIX) -Dlibdir=lib \
	            -Ddefault_library=static && \
	        meson compile -C $(BUILD)/libpciaccess-static/build && \
	        mkdir -p "$$libdir" && \
	        cp $(BUILD)/libpciaccess-static/build/src/libpciaccess.a \
	            "$$libdir/libpciaccess.a" && \
	        rm -rf $(BUILD)/libpciaccess-static || exit 1; \
	    fi; \
	    mkdir -p "$$libdir" && printf '%s\n' "$$fp" > "$$fpfile" || exit 1; \
	fi
	@echo "=== gate: libpciaccess ==="
	ls $(LIBPCIACCESS_PREFIX)/lib/libpciaccess.so \
	    $(LIBPCIACCESS_PREFIX)/include/pciaccess.h \
	    $(LIBPCIACCESS_PREFIX)/lib/pkgconfig/pciaccess.pc >/dev/null
	@cmp -s $(REPO_ROOT)/3p/libpciaccess/include/pciaccess.h \
	        $(LIBPCIACCESS_PREFIX)/include/pciaccess.h || { \
	    echo "gate: installed pciaccess.h differs from 3p/libpciaccess" >&2; exit 1; }
	@if [ "$(VIRTIO_MSIX)" = 1 ]; then \
	    $(call lib_has_symbol,$(LIBPCIACCESS_PREFIX)/lib/libpciaccess.so,pci_device_get_msix_info) || { \
	        echo "gate: libpciaccess.so lacks pci_device_get_msix_info (.c-only change not rebuilt?)" >&2; exit 1; }; \
	fi
	$(PREFIX)/bin/x86_64-gnu-readelf -d $(LIBPCIACCESS_PREFIX)/lib/libpciaccess.so.0 \
	    | grep -E "NEEDED.*(machuser|hurduser)"

# Remove the installed libpciaccess and build stamps from the active
# prefix so the next libpciaccess or consumer build starts from scratch.
libpciaccess-clean:
	rm -rf $(BUILD)/libpciaccess $(BUILD)/libpciaccess-static
	rm -f $(LIBPCIACCESS_PREFIX)/lib/libpciaccess.so \
	      $(LIBPCIACCESS_PREFIX)/lib/libpciaccess.so.* \
	      $(LIBPCIACCESS_PREFIX)/lib/libpciaccess.a \
	      $(LIBPCIACCESS_PREFIX)/lib/libpciaccess.fp \
	      $(LIBPCIACCESS_PREFIX)/include/pciaccess.h \
	      $(LIBPCIACCESS_PREFIX)/lib/pkgconfig/pciaccess.pc

libtrivfs: hurd mig
	@if ls $(PREFIX)/lib/libtrivfs.so >/dev/null 2>&1; then \
	    echo "(skipping: libtrivfs already installed)"; \
	else \
	    rm -rf $(BUILD)/hurd-src $(BUILD)/hurd && \
	    cp -a $(REPO_ROOT)/3p/hurd $(BUILD)/hurd-src && \
	    cd $(BUILD)/hurd-src && \
	    sed -i -e '/^if test "x$$cross_compiling" = "xyes"; then$$/,/^fi$$/d' configure.ac && \
	    autoreconf -i && \
	    export PATH=$(PREFIX)/bin:$$PATH && \
	    mkdir -p $(BUILD)/hurd && cd $(BUILD)/hurd && \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc MIG=$(PREFIX)/bin/mig \
	    CPPFLAGS="" LDFLAGS="-L$(PREFIX)/lib" \
	    $(BUILD)/hurd-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --without-parted --without-libtirpc --without-libdaemon \
	        --without-rump --without-acpica --without-libcrypt --disable-profile && \
	    for d in libshouldbeinlibc libihash libiohelp libports libpager libfshelp; do \
	        make -C $$d; \
	    done && \
	    make -C libtrivfs && \
	    make -C libtrivfs install && \
	    make -C hurd install-headers; \
	fi
	@echo "=== gate: libtrivfs ==="
	ls $(PREFIX)/lib/libtrivfs.so $(PREFIX)/include/hurd/trivfs.h >/dev/null

# NOTE: libirqhelp's source calls device_intr_alloc_msi/release_msi
# unconditionally, so it must compile against the shadow
# $(MSI_PREFIX)/include/device/device.h (with MSI prototypes) in both
# modes; mode selects the install prefix (shared PREFIX for INTx, shadow
# MSI_PREFIX for MSI-X) and the extra gate checks.
# -isystem keeps in-tree headers winning over the shadow copy.
libirqhelp: hurd mig
	@if ls $(LIBIRQHELP_PREFIX)/lib/libirqhelp.a $(LIBIRQHELP_PREFIX)/lib/libirqhelp.so >/dev/null 2>&1 \
	    && { [ "$(VIRTIO_MSIX)" != 1 ] \
	         || { grep -q "irqhelp_install_msix_handler" $(MSI_PREFIX)/include/hurd/irqhelp.h 2>/dev/null \
	              && grep -q "device_intr_alloc_msi" $(MSI_PREFIX)/include/device/device.h 2>/dev/null \
	              && $(call lib_has_symbol,$(MSI_PREFIX)/lib/libirqhelp.so,irqhelp_install_msix_handler); }; }; then \
	    echo "(skipping: libirqhelp already installed)"; \
	else \
	    echo "libirqhelp: (re)building$$( [ "$(VIRTIO_MSIX)" = 1 ] && echo ' (installed library/header lacks the MSI-X helper or device RPCs)' )"; \
	    rm -rf $(BUILD)/hurd-src $(BUILD)/hurd && \
	    cp -a $(REPO_ROOT)/3p/hurd $(BUILD)/hurd-src && \
	    cd $(BUILD)/hurd-src && \
	    sed -i -e '/^if test "x$$cross_compiling" = "xyes"; then$$/,/^fi$$/d' configure.ac && \
	    autoreconf -i && \
	    export PATH=$(PREFIX)/bin:$$PATH && \
	    mkdir -p $(BUILD)/hurd && cd $(BUILD)/hurd && \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc MIG=$(PREFIX)/bin/mig \
	    CPPFLAGS="-isystem $(MSI_PREFIX)/include" LDFLAGS="-L$(PREFIX)/lib" \
	    $(BUILD)/hurd-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --without-parted --without-libtirpc --without-libdaemon \
	        --without-rump --without-acpica --without-libcrypt --disable-profile && \
	    make -C libirqhelp && \
	    make -C libirqhelp install prefix=$(LIBIRQHELP_PREFIX); \
	fi
	@echo "=== gate: libirqhelp ==="
	ls $(LIBIRQHELP_PREFIX)/lib/libirqhelp.a $(LIBIRQHELP_PREFIX)/lib/libirqhelp.so $(LIBIRQHELP_PREFIX)/include/hurd/irqhelp.h >/dev/null
	@if [ "$(VIRTIO_MSIX)" = 1 ]; then \
	    grep -q "irqhelp_install_msix_handler" $(MSI_PREFIX)/include/hurd/irqhelp.h || { \
	        echo "gate: shadow hurd/irqhelp.h lacks irqhelp_install_msix_handler" >&2; exit 1; }; \
	    grep -q "device_intr_alloc_msi" $(MSI_PREFIX)/include/device/device.h || { \
	        echo "gate: shadow device/device.h lacks device_intr_alloc_msi (gnumach shadow headers stale?)" >&2; exit 1; }; \
	    $(call lib_has_symbol,$(MSI_PREFIX)/lib/libirqhelp.so,irqhelp_install_msix_handler) || { \
	        echo "gate: shadow libirqhelp.so lacks irqhelp_install_msix_handler (.c-only change not rebuilt?)" >&2; exit 1; }; \
	fi
	# NOTE: no gate on the shared libmachuser.so here.  It is built from the
	# shared prefix device.defs (no MSI routines), so asserting
	# device_intr_alloc_msi in it can never pass; MSI-X drivers link the
	# shadow device headers via CPATH instead (see VIRTIO_COMMON_FLAGS).

# libmachdev is the Mach device emulation library behind the bootstrap
# servers (rumpdisk, pci-arbiter, acpi) and now virtio-blk.static: it
# implements the bootstrap protocol (machdev_trivfs_init resumes the
# next task, fsys_getpriv fetches the privileged ports, the translator
# devnode install) and the device_open demux over emulation ops.  The
# virtio repo's static link needs libmachdev.a plus its headers
# (libmachdev/machdev.h et al) installed in the prefix, so this follows
# the libtrivfs recipe: configure the 3p/hurd copy out-of-tree, build
# the dependency libs, then build and install libmachdev.
libmachdev: hurd libtrivfs
	@if ls $(PREFIX)/lib/libmachdev.a >/dev/null 2>&1 \
	    && { [ "$(VIRTIO_MSIX)" != 1 ] \
	         || $(call lib_has_archive_symbol,$(PREFIX)/lib/libmachdev.a,ds_device_intr_alloc_msi); }; then \
	    echo "(skipping: libmachdev already installed)"; \
	else \
	    echo "libmachdev: (re)building$$( [ "$(VIRTIO_MSIX)" = 1 ] && echo ' (installed library lacks the MSI device stubs)' )"; \
	    rm -rf $(BUILD)/machdev-src $(BUILD)/machdev && \
	    cp -a $(REPO_ROOT)/3p/hurd $(BUILD)/machdev-src && \
	    cd $(BUILD)/machdev-src && \
	    sed -i -e '/^if test "x$$cross_compiling" = "xyes"; then$$/,/^fi$$/d' configure.ac && \
	    autoreconf -i && \
	    export PATH=$(PREFIX)/bin:$$PATH && \
	    mkdir -p $(BUILD)/machdev && cd $(BUILD)/machdev && \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc MIG=$(PREFIX)/bin/mig \
	    CPPFLAGS="" LDFLAGS="-L$(PREFIX)/lib" \
	    $(BUILD)/machdev-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --without-parted --without-libtirpc --without-libdaemon \
	        --without-rump --without-acpica --without-libcrypt --disable-profile && \
	    for d in libshouldbeinlibc libihash libiohelp libports libpager libfshelp libtrivfs; do \
	        make -C $$d; \
	    done && \
	    make -C libmachdev && \
	    make -C libmachdev install; \
	fi
	@echo "=== gate: libmachdev ==="
	ls $(PREFIX)/lib/libmachdev.a $(PREFIX)/include/hurd/machdev.h >/dev/null
	@if [ "$(VIRTIO_MSIX)" = 1 ]; then \
	    $(call lib_has_archive_symbol,$(PREFIX)/lib/libmachdev.a,ds_device_intr_alloc_msi) || { \
	        echo "gate: installed libmachdev.a lacks ds_device_intr_alloc_msi (virtio deviceServer links against it)" >&2; exit 1; }; \
	fi

# Pinned library versions: the skip predicates and gates below
# must match the SHAs in pins.mk (libgpg-error 39d7b85a = 1.57,
# libgcrypt 089ff0ed = 1.11.3); bump all three together.
GPGRT_VER := 1.57
GCRYPT_VER := 1.11.3

# libgpg-error (gnulib) honours --disable-rpath, keeping this
# host's $HOME/opt path out of the installed DSO (no other prefix
# library carries an RPATH); the content-aware gate then skips
# only when the installed header carries the pinned version
# string, so a pin bump rebuilds instead of silently keeping
# the old library.
gpg-error: hurd
	@if [ -e "$(PREFIX)/lib/libgpg-error.a" ] && [ -e "$(PREFIX)/lib/libgpg-error.so" ] \
	    && [ -e "$(PREFIX)/include/gpgrt.h" ] \
	    && grep -q '^#define GPG_ERROR_VERSION "$(GPGRT_VER)"' $(PREFIX)/include/gpg-error.h 2>/dev/null \
	    && ! $(PREFIX)/bin/x86_64-gnu-readelf -d $(PREFIX)/lib/libgpg-error.so.0 2>/dev/null | grep -q 'R\(PATH\|UNPATH\)'; then \
	    echo "(skipping: libgpg-error already installed)"; \
	else \
	    echo "gpg-error: (re)building (installed copy missing or version differs from 3p/libgpg-error)"; \
	    rm -rf $(BUILD)/gpg-error-src $(BUILD)/gpg-error && \
	    cp -a $(REPO_ROOT)/3p/libgpg-error $(BUILD)/gpg-error-src && \
	    cd $(BUILD)/gpg-error-src && \
	    autoreconf -if && \
	    mkdir -p $(BUILD)/gpg-error && cd $(BUILD)/gpg-error && \
	    PATH=$(PREFIX)/bin:$$PATH \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc \
	    CPPFLAGS="-I$(PREFIX)/include" LDFLAGS="-L$(PREFIX)/lib" CPATH=$(PREFIX)/include \
	    $(BUILD)/gpg-error-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --enable-static --disable-nls --disable-doc --disable-languages \
	        --disable-rpath && \
	    PATH=$(PREFIX)/bin:$$PATH make -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH make install; \
	fi
	@echo "=== gate: libgpg-error ==="
	ls $(PREFIX)/lib/libgpg-error.a $(PREFIX)/lib/libgpg-error.so \
	    $(PREFIX)/include/gpg-error.h >/dev/null
	@grep -q '^#define GPG_ERROR_VERSION "$(GPGRT_VER)"' $(PREFIX)/include/gpg-error.h || { \
	    echo "gate: installed gpg-error.h is not version $(GPGRT_VER) (stale or clobbered prefix?)" >&2; exit 1; }
	$(PREFIX)/bin/x86_64-gnu-readelf -h $(PREFIX)/lib/libgpg-error.so.0 \
	    | grep -q 'Machine:.*X86-64'
	@! $(PREFIX)/bin/x86_64-gnu-readelf -d $(PREFIX)/lib/libgpg-error.so.0 \
	    | grep -q 'R\(PATH\|UNPATH\)'

# libgcrypt in the prefix: real crypto backend for downstream
# consumers that need ECC/HASH primitives in the guest (e.g.
# netmach's P-384 identity backend), statically or dynamically.
# NOT wired into 3p/hurd: trans/random is built only under
# HAVE_LIBGCRYPT, but hurd-servers excludes trans and no Hurd
# recipe here sets PKG_CONFIG_PATH, so Hurd's PKG_CHECK_MODULES
# finds the host's libgcrypt.pc (version 1.12.4-unknown) instead
# of this prefix copy -- enabling random later needs explicit
# cross pkg-config wiring plus shipping libgcrypt.so.20 in the
# image.  Follows the libmachdev recipe: configure the pinned
# 3p/libgcrypt copy out-of-tree for the cross target and install
# into the prefix.  Plain libtool has no --disable-rpath
# (that is gnulib's, used by libgpg-error above; libgcrypt's
# configure warns "unrecognized options"), so strip the
# baked-in $HOME/opt RPATH from the installed DSO with
# patchelf after install (patchelf is a required host tool,
# checked like meson/ninja for libpciaccess).  The skip predicate
# deliberately repeats every gate check below (files, version,
# RPATH): a prefix installed by an older recipe that baked in an
# RPATH matches the version but must be rebuilt, not wedged
# against the gate erroring on every rerun.  The usual Hurd sed
# deleting the AC_NO_EXECUTABLES block is a no-op here (libgcrypt has no such
# block, only an AM_CONDITIONAL), so it is omitted; the gate
# requires both the static archive (static consumers link it
# directly) and the shared object + header, and links a static
# smoke binary so a broken -lgcrypt/-lgpg-error pair fails here
# rather than in a downstream consumer.
gcrypt: gpg-error
	@command -v patchelf >/dev/null 2>&1 || { \
	    echo "gcrypt: patchelf is required on the host"; exit 1; \
	}
	@if [ -e "$(PREFIX)/lib/libgcrypt.a" ] && [ -e "$(PREFIX)/lib/libgcrypt.so" ] \
	    && grep -q '^#define GCRYPT_VERSION "$(GCRYPT_VER)"' $(PREFIX)/include/gcrypt.h 2>/dev/null \
	    && ! $(PREFIX)/bin/x86_64-gnu-readelf -d $(PREFIX)/lib/libgcrypt.so.20 2>/dev/null | grep -q 'R\(PATH\|UNPATH\)'; then \
	    echo "(skipping: libgcrypt already installed)"; \
	else \
	    echo "gcrypt: (re)building (installed copy missing or version differs from 3p/libgcrypt)"; \
	    rm -rf $(BUILD)/gcrypt-src $(BUILD)/gcrypt && \
	    cp -a $(REPO_ROOT)/3p/libgcrypt $(BUILD)/gcrypt-src && \
	    cd $(BUILD)/gcrypt-src && \
	    autoreconf -if && \
	    mkdir -p $(BUILD)/gcrypt && cd $(BUILD)/gcrypt && \
	    PATH=$(PREFIX)/bin:$$PATH \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc \
	    CPPFLAGS="-I$(PREFIX)/include" LDFLAGS="-L$(PREFIX)/lib" CPATH=$(PREFIX)/include \
	    $(BUILD)/gcrypt-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --enable-static --disable-doc && \
	    PATH=$(PREFIX)/bin:$$PATH make -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH make install && \
	    patchelf --remove-rpath $(PREFIX)/lib/libgcrypt.so.20; \
	fi
	@echo "=== gate: libgcrypt ==="
	ls $(PREFIX)/lib/libgcrypt.a $(PREFIX)/include/gcrypt.h >/dev/null
	@grep -q '^#define GCRYPT_VERSION "$(GCRYPT_VER)"' $(PREFIX)/include/gcrypt.h || { \
	    echo "gate: installed gcrypt.h is not version $(GCRYPT_VER) (stale or clobbered prefix?)" >&2; exit 1; }
	$(PREFIX)/bin/x86_64-gnu-readelf -h $(PREFIX)/lib/libgcrypt.so.20 \
	    | grep -q 'Machine:.*X86-64'
	@! $(PREFIX)/bin/x86_64-gnu-readelf -d $(PREFIX)/lib/libgcrypt.so.20 \
	    | grep -q 'R\(PATH\|UNPATH\)'
	@printf '#include <gcrypt.h>\nconst char *smoke(void){return gcry_check_version(0);}\nint main(void){return smoke()?0:1;}\n' \
	    > $(BUILD)/gcrypt-smoke.c && \
	$(PREFIX)/bin/x86_64-gnu-gcc -c $(BUILD)/gcrypt-smoke.c -o $(BUILD)/gcrypt-smoke.o && \
	$(PREFIX)/bin/x86_64-gnu-gcc $(BUILD)/gcrypt-smoke.o \
	    $(PREFIX)/lib/libgcrypt.a $(PREFIX)/lib/libgpg-error.a \
	    -lpthread -o $(BUILD)/gcrypt-smoke && \
	! $(PREFIX)/bin/x86_64-gnu-readelf -d $(BUILD)/gcrypt-smoke \
	    | grep -q 'NEEDED.*\(gcrypt\|gpg-error\)' && \
	echo "gate: static gcrypt smoke link ok"

# libstore in the prefix: the Hurd patched parted needs libstore at its
# configure and link time, and libstore's "part" store class needs parted.
# The dependency is circular, so it is broken in two passes: this target
# builds the Hurd tree without parted and installs libnetfs and libstore,
# which is what the parted configure check looks for; the storeio target
# then rebuilds the tree with --with-parted.
hurd-libstore: hurd mig
	@if [ -f "$(PREFIX)/lib/libstore.a" ] && [ -f "$(PREFIX)/lib/libnetfs.a" ] \
	    && [ -f "$(PREFIX)/lib/libdiskfs.a" ] \
	    && [ -f "$(PREFIX)/lib/libstore.so.0.3" ] \
	    && [ -f "$(PREFIX)/lib/libnetfs.so.0.3" ] \
	    && [ -f "$(PREFIX)/lib/libdiskfs.so.0.3" ]; then \
	    echo "(skipping: libstore already installed)"; \
	else \
	    rm -rf $(BUILD)/hurd-libstore-src $(BUILD)/hurd-libstore && \
	    cp -a $(REPO_ROOT)/3p/hurd $(BUILD)/hurd-libstore-src && \
	    cd $(BUILD)/hurd-libstore-src && \
	    sed -i -e '/^if test "x$$cross_compiling" = "xyes"; then$$/,/^fi$$/d' configure.ac && \
	    autoreconf -i && \
	    mkdir -p $(BUILD)/hurd-libstore && cd $(BUILD)/hurd-libstore && \
	    PATH=$(PREFIX)/bin:$$PATH \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc MIG=$(PREFIX)/bin/mig \
	    CPPFLAGS="" LDFLAGS="-L$(PREFIX)/lib" \
	    $(BUILD)/hurd-libstore-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --without-parted --without-libtirpc --without-libdaemon \
	        --without-rump --without-acpica --without-libcrypt --disable-profile && \
	    hurd_version=$$(sed -n 's/^package-version := //p' config.make); \
	    sed -e "s/MASTER_HURD_VERSION/\"$$hurd_version\"/" \
	        < $(BUILD)/hurd-libstore-src/version.h.in > $(BUILD)/hurd-libstore/version.h && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libshouldbeinlibc -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libihash -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libiohelp -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libports -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libpager -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libfshelp -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libnetfs -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libstore -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libdiskfs -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libnetfs install && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libstore install && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libdiskfs install && \
	    rm -rf $(BUILD)/hurd-libstore-src $(BUILD)/hurd-libstore; \
	fi
	@echo "=== gate: libstore ==="
	ls $(PREFIX)/lib/libstore.a $(PREFIX)/lib/libstore.so.0.3 \
	    $(PREFIX)/lib/libnetfs.a $(PREFIX)/lib/libnetfs.so.0.3 \
	    $(PREFIX)/lib/libdiskfs.a $(PREFIX)/lib/libdiskfs.so.0.3 >/dev/null

# libuuid is required by libparted, which the Hurd's libstore needs for its
# "part" store class (the partition device nodes /dev/wd0sN).  The cross
# prefix has no util-linux, so the minimal implementation in
# toolchain/libuuid (the subset libparted uses) is built here.  The shared
# library carries the libuuid.so.1 soname, so a dynamically linked storeio
# picks up the system's libuuid at run time.
libuuid:
	@if [ -f "$(PREFIX)/lib/libuuid.a" ]; then \
	    echo "(skipping: libuuid already installed)"; \
	else \
	    rm -rf $(BUILD)/libuuid && mkdir -p $(BUILD)/libuuid && \
	    $(PREFIX)/bin/x86_64-gnu-gcc -O2 -g -Wall -fPIC \
	        -I$(REPO_ROOT)/toolchain/libuuid \
	        -c $(REPO_ROOT)/toolchain/libuuid/uuid.c \
	        -o $(BUILD)/libuuid/uuid.o && \
	    $(PREFIX)/bin/x86_64-gnu-ar rcs $(BUILD)/libuuid/libuuid.a $(BUILD)/libuuid/uuid.o && \
	    $(PREFIX)/bin/x86_64-gnu-gcc -shared -Wl,-soname,libuuid.so.1 \
	        -o $(BUILD)/libuuid/libuuid.so.1.0.0 $(BUILD)/libuuid/uuid.o && \
	    mkdir -p $(PREFIX)/lib $(PREFIX)/include/uuid && \
	    cp $(BUILD)/libuuid/libuuid.a $(BUILD)/libuuid/libuuid.so.1.0.0 $(PREFIX)/lib/ && \
	    ln -sf libuuid.so.1.0.0 $(PREFIX)/lib/libuuid.so.1 && \
	    ln -sf libuuid.so.1 $(PREFIX)/lib/libuuid.so && \
	    cp $(REPO_ROOT)/toolchain/libuuid/uuid/uuid.h $(PREFIX)/include/uuid/ && \
	    rm -rf $(BUILD)/libuuid; \
	fi
	@echo "=== gate: libuuid ==="
	ls $(PREFIX)/lib/libuuid.a $(PREFIX)/include/uuid/uuid.h >/dev/null

# libparted comes from 3p/parted, the Hurd patched parted: it provides
# ped_device_new_from_store, which libstore/part.c needs to build a
# partition store on top of a device store.  Only the library is built;
# the parted program is not needed.  device-mapper support is off (the
# cross prefix has no libdevmapper) and readline support is off (it would
# pull in a cross termcap).  parted 3.8 predates gcc 14, so the build
# uses gnu17 and turns the diagnostics that became errors into warnings.
# nilfs2.c uses offsetof without including stddef.h, so add that standard
# header to the copied source instead of relying on a transitive include.
# The tree is copied out first: it ships no configure script, so it has to
# be bootstrapped, and the checkout stays untouched.  A plain clone leaves
# the gnulib submodule uninitialized; use its HTTPS mirror because the
# recorded git:// URL is not usable in every build environment.
parted: libuuid hurd-libstore
	@if [ -f "$(PREFIX)/lib/libparted.a" ]; then \
	    echo "(skipping: libparted already installed)"; \
	else \
	    rm -rf $(BUILD)/parted-src $(BUILD)/parted && \
	    cp -a $(REPO_ROOT)/3p/parted $(BUILD)/parted-src && \
	    sed -i '/#include <config.h>/a #include <stddef.h>' \
	        $(BUILD)/parted-src/libparted/fs/nilfs2/nilfs2.c && \
	    git -C $(BUILD)/parted-src config submodule.gnulib.url \
	        https://github.com/coreutils/gnulib.git && \
	    git -C $(BUILD)/parted-src submodule update --init --recursive && \
	    cd $(BUILD)/parted-src && \
	    ./bootstrap && \
	    mkdir -p $(BUILD)/parted && cd $(BUILD)/parted && \
	    PATH=$(PREFIX)/bin:$$PATH \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc \
	    CFLAGS="-O2 -g -std=gnu17 -fcommon -Wno-implicit-function-declaration \
	        -Wno-int-conversion -Wno-incompatible-pointer-types" \
	    LDFLAGS="-L$(PREFIX)/lib" \
	    $(BUILD)/parted-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --disable-device-mapper --without-readline --disable-nls \
	        --disable-gcc-warnings --enable-shared --enable-static && \
	    PATH=$(PREFIX)/bin:$$PATH make -C include/parted -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH make -C lib -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH make -C libparted -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH make -C include/parted install && \
	    PATH=$(PREFIX)/bin:$$PATH make -C libparted install && \
	    rm -rf $(BUILD)/parted-src $(BUILD)/parted; \
	fi
	@echo "=== gate: libparted ==="
	ls $(PREFIX)/lib/libparted.a $(PREFIX)/include/parted/parted.h >/dev/null
	$(PREFIX)/bin/x86_64-gnu-nm $(PREFIX)/lib/libparted.a | \
	    grep -q ped_device_new_from_store && \
	    echo "gate: libparted carries the Hurd store extension"

# storeio is not installed to the prefix by the `hurd` stage, so it has its
# own target. It builds inside a configured out-of-tree Hurd tree (a
# standalone `make -C 3p/hurd/storeio` fails: generated headers such as
# libstore/store.h, libnetfs/fs_S.h, version.h and libhurdbugaddr.a are
# missing).  Libs are built in dependency order:
#   libshouldbeinlibc -> libihash -> libiohelp -> libports -> libpager ->
#   libfshelp -> libnetfs -> libstore -> libhurdbugaddr -> storeio.
# The hurdkit-branch fix (commit e07e9590) fixes the --no-cache byte-to-block
# conversion (<< instead of >>) in storeio/dev.c.
# The tree is configured --with-parted, so libstore has the "part" store
# class and storeio can serve the partition device nodes (/dev/wd0sN) that
# the boot-time fsck opens.  Both a dynamic and a static storeio are built:
# the static one is self-contained (its libstore carries the local device
# class fix) and is what the vm image ships.
#
# The store classes that the static storeio carries.  A statically linked
# storeio only contains the classes whose objects the link pulls in, and the
# Hurd build's default set ("boot-store-types") is the minimal subset a boot
# filesystem needs: device, remap and part.  The vm image installs this
# binary as the system /hurd/storeio, which serves every device node, so it
# needs the full set of selectable classes: without "zero" the image's
# /dev/zero (storeio -Tzero) fails with "Invalid argument to --store-type"
# and the translator dies.  gunzip and bunzip2 stay out: the cross prefix
# has no libz/libbz2, and no device node uses them.
STOREIO_STORE_TYPES := device remap part file zero task copy nbd
storeio: hurd mig parted
	rm -rf $(BUILD)/hurd-src $(BUILD)/hurd && \
	cp -a $(REPO_ROOT)/3p/hurd $(BUILD)/hurd-src && \
	find $(BUILD)/hurd-src \( -name '*.a' -o -name '*.o' \) -delete && \
	cd $(BUILD)/hurd-src && \
	sed -i -e '/^if test "x$$cross_compiling" = "xyes"; then$$/,/^fi$$/d' configure.ac && \
	autoreconf -i && \
	mkdir -p $(BUILD)/hurd && cd $(BUILD)/hurd && \
	    PATH=$(PREFIX)/bin:$$PATH \
	    CC=$(PREFIX)/bin/x86_64-gnu-gcc MIG=$(PREFIX)/bin/mig \
	    CPPFLAGS="" LDFLAGS="-L$(PREFIX)/lib" \
	    $(BUILD)/hurd-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --with-parted --without-libtirpc --without-libdaemon \
	        --without-rump --without-acpica --without-libcrypt --disable-profile && \
	    hurd_version=$$(sed -n 's/^package-version := //p' config.make); \
	    sed -e "s/MASTER_HURD_VERSION/\"$$hurd_version\"/" \
	        < $(BUILD)/hurd-src/version.h.in > $(BUILD)/hurd/version.h && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libshouldbeinlibc -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libihash -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libiohelp -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libports -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libpager -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libfshelp -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libnetfs -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libstore -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libhurdbugaddr -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C storeio storeio storeio.static \
	        LDLIBS="-lpthread -lhurduser -lmachuser -lparted -luuid -ldl" \
	        boot-store-types="$(STOREIO_STORE_TYPES)"
	@echo "=== gate: storeio ==="
	file $(BUILD)/hurd/storeio/storeio.static
	file $(BUILD)/hurd/storeio/storeio.static | grep -q 'for GNU/Hurd' || { echo "storeio: binary is not a GNU/Hurd ELF" >&2; exit 1; }
	$(PREFIX)/bin/x86_64-gnu-nm $(BUILD)/hurd/storeio/storeio.static | \
	    grep -q ped_device_probe_all && \
	    echo "gate: storeio carries the parted partition store"
	$(PREFIX)/bin/x86_64-gnu-nm $(BUILD)/hurd/storeio/storeio.static | \
	    grep -q ' store_zero_class$$' && \
	    echo "gate: storeio carries the zero store class"

# hurd-servers builds the Hurd servers and translators out of a copy of
# 3p/hurd, without installing to the prefix (installationdir is absolute,
# so DESTDIR prepends to an absolute path and produces a wrong nested
# path).  Binaries are read straight out of the out-of-tree build tree at
# $(BUILD)/hurd-servers/<subdir>/ (prefer <target>.static where it
# exists, falling back to <target>).
# Depends on hurd and mig for installed libraries and the MIG stub
# compiler.  Libs are built in dependency order (as storeio does):
#   libshouldbeinlibc -> libihash -> libiohelp -> libports -> libpager ->
#   libfshelp -> libnetfs -> libstore -> libhurdbugaddr,
#   plus libtrivfs libirqhelp for translators.
# The tree is configured --with-parted (like the storeio target): GRUB
# starts the static ext2fs with "-T typed part:2:device:wd0", and libstore
# only registers the "part" store class when built with parted.  Without
# it store_typed_open fails with EINVAL ("ext2fs: part:2:device:wd0:
# Invalid argument") and the guest never mounts its root.  With
# PARTED_LIBS set, boot_store_types gains "part", ext2fs.static links
# libstore_part.a, and Makeconf's .static rule appends $(PARTED_LIBS).
# pci-arbiter links libpciaccess, so the server build must refresh it too.
hurd-servers: hurd mig parted libpciaccess
	rm -rf $(BUILD)/hurd-servers-src $(BUILD)/hurd-servers && \
	cp -a $(REPO_ROOT)/3p/hurd $(BUILD)/hurd-servers-src && \
	find $(BUILD)/hurd-servers-src \( -name '*.a' -o -name '*.o' \) -delete && \
	mkdir -p $(BUILD)/hurd-servers-src/include/hurd && \
	shopt -s nullglob && \
	for d in $(BUILD)/hurd-servers-src/*/; do \
	    [ "$$d" = "$(BUILD)/hurd-servers-src/include/" ] && continue; \
	    d_base=$$(basename $$d); \
	    for h in $$d*.h; do \
	        b=$$(basename $$h); \
	        # Expose headers the prefix does not already provide, so the \
	        # in-place build never shadows consistent prefix headers.  Flat \
	        # (installhdrsubdir=., e.g. libps/ps.h) and <hurd/foo.h> \
	        # locations are both covered.  Never clobber a real header already \
	        # copied into the source tree (e.g. include/pids.h). \
	        if [ ! -f $(BUILD)/hurd-servers-src/include/$$b ] \
	            && [ ! -f $(PREFIX)/include/$$b ]; then \
	            ln -sf ../$$d_base/$$b $(BUILD)/hurd-servers-src/include/$$b; \
	        fi; \
	        if [ ! -f $(PREFIX)/include/hurd/$$b ]; then \
	            ln -sf ../../$$d_base/$$b $(BUILD)/hurd-servers-src/include/hurd/$$b; \
	        fi; \
	    done; \
	done && \
	cd $(BUILD)/hurd-servers-src && \
	sed -i -e '/^if test "x$$cross_compiling" = "xyes"; then$$/,/^fi$$/d' configure.ac && \
	autoreconf -i && \
	mkdir -p $(BUILD)/hurd-servers && cd $(BUILD)/hurd-servers && \
	PATH=$(PREFIX)/bin:$$PATH \
	CC=$(PREFIX)/bin/x86_64-gnu-gcc MIG=$(PREFIX)/bin/mig \
	CPPFLAGS="-isystem $(OVERLAY_INCLUDE)" LDFLAGS="-L$(PREFIX)/lib" \
	CFLAGS="$(CFLAGS)" \
	$(BUILD)/hurd-servers-src/configure \
	        --host=x86_64-gnu --build=x86_64-pc-linux-gnu --prefix=$(PREFIX) \
	        --libexecdir=$(HURD_LIBEXECDIR) \
	        --with-parted --without-libtirpc --without-libdaemon \
	        --without-rump --without-acpica --without-libcrypt --disable-profile && \
	    hurd_version=$$(sed -n 's/^package-version := //p' config.make); \
	    sed -e "s/MASTER_HURD_VERSION/\"$$hurd_version\"/" \
	        < $(BUILD)/hurd-servers-src/version.h.in > $(BUILD)/hurd-servers/version.h && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libshouldbeinlibc -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libihash -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libps -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libiohelp -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libports -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libcons -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libpipe -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libpager -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libfshelp -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libnetfs -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libstore -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libdiskfs -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libhurdbugaddr -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libtrivfs -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libmachdev -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libirqhelp -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libbpf -j$(NPROC) && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C libftpconn -j$(NPROC) && \
	    for d in $(HURD_SERVERS_SUBDIRS); do \
	        if [ "$$d" = storeio ]; then \
	            # The tree is --with-parted, so storeio compiles its own \
	            # part.c and its dynamic link needs -lparted (Makeconf only \
	            # appends PARTED_LIBS to .static links, and the command-line \
	            # LDLIBS below would drop storeio's Makefile default). \
	            PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C $$d \
	                LDLIBS="-lpthread -lhurduser -lmachuser -lparted -luuid -ldl" -j$(NPROC) || exit 1; \
	        elif [ "$$d" = pci-arbiter ]; then \
	            # pci-arbiter's Makefile defaults LDLIBS to -lpthread plus \
	            # libpciaccess_LIBS; the command-line LDLIBS override below \
	            # must carry libpciaccess explicitly or both its dynamic and \
	            # static links fail. \
	            PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C $$d \
	                LDLIBS="-lpthread -lhurduser -lmachuser -lpciaccess" -j$(NPROC) || exit 1; \
	        else \
	            PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C $$d LDLIBS="-lpthread -lhurduser -lmachuser" -j$(NPROC) || exit 1; \
	        fi; \
	    done && \
	    PATH=$(PREFIX)/bin:$$PATH CFLAGS="$(CFLAGS)" make -C ext2fs ext2fs.static \
	        LDLIBS="-lpthread -lhurduser -lmachuser" -j$(NPROC) || exit 1;
	@echo "=== gate: hurd-servers ==="
	python3 $(REPO_ROOT)/toolchain/prefix_skew.py audit $(PREFIX)
	file $(BUILD)/hurd-servers/ext2fs/ext2fs
	file $(BUILD)/hurd-servers/ext2fs/ext2fs.static
	$(PREFIX)/bin/x86_64-gnu-nm $(BUILD)/hurd-servers/ext2fs/ext2fs.static | \
	    grep -q store_part_open && \
	    echo "gate: ext2fs.static carries the parted partition store"
	grep -q '^libexecdir = $(HURD_LIBEXECDIR)$$' $(BUILD)/hurd-servers/config.make && \
	LC_ALL=C grep -aq '$(HURD_LIBEXECDIR)/console-run' $(BUILD)/hurd-servers/startup/startup && \
	LC_ALL=C grep -aq '$(HURD_LIBEXECDIR)/runsystem' $(BUILD)/hurd-servers/init/init && \
	echo "gate: Hurd runtime libexecdir is $(HURD_LIBEXECDIR)"

# 9pfs calls two RPC stubs directly: exec_exec_paths (file-exec-paths.c,
# from libhurduser) and mach_port_move_member (io-reauthenticate.c, from
# libmachuser). libc NEEDs both DSOs, so the loader finds them at run time;
# but GNU ld does not use a DSO that is only a *transitive* dependency of
# libc to resolve undefined references coming from regular objects, and
# refuses the link with "DSO missing from command line". 9pfs's Makefile
# does not honor LDFLAGS (it links with $(CFLAGS) and $(LIBS) only), so the
# extra libraries are passed by overriding LIBS on the make command line;
# 3p/9pfs stays pristine upstream.
9pfs: hurd
	$(MAKE) -C $(REPO_ROOT)/3p/9pfs clean
	$(MAKE) -C $(REPO_ROOT)/3p/9pfs \
	    $(VIRTIO_COMMON_FLAGS) \
	    LIBS="shouldbeinlibc ihash ports iohelp fshelp pager hurduser machuser" \
	    MIG=$(PREFIX)/bin/mig
	@echo "=== gate: 9pfs ==="
	file $(REPO_ROOT)/3p/9pfs/9pfs

# The virtio drivers live in their own repo (the standalone pattern of
# 3p/9pfs, per the virtio plan: standalone repo first, subtree-merge into
# 3p/hurd later); they link the cross prefix like 9pfs, plus libtrivfs and
# libpciaccess, and stay uncommitted to the 3p trees.  VIRTIO_DIR selects
# which checkout is built, so a workbranch can be tested in place.
# The driver build also needs the pinned Hurd source tree (for the
# libports MIG headers and libbpf) and the install prefix; both are
# passed explicitly so the virtio Makefile's defaults never apply here.
VIRTIO_DIR ?= $(HOME)/src/virtio
# Per-checkout header overlay for consumers of the cross prefix (the
# virtio drivers, 9pfs, and ad-hoc probes).  The shared PREFIX/include
# is one mutable copy for every checkout: two checkouts building at
# once (or one checkout committing a 3p change while another builds)
# silently clobber each other's headers -- e.g. a libpciaccess rebuild
# re-pins the tree and the installed pciaccess.h/irqhelp.h vanish
# mid-build.  Pointing the consumer builds at $(BUILD)/overlay-include
# (seeded from the prefix, then overridden per checkout) keeps those
# races out of the fast-changing headers while the slow toolchain
# stages (gcc/glibc/mig) stay shared in PREFIX.
#
# Usage: seed once after the prefix stages exist
# (`make -C toolchain overlay-headers`), then edit headers under
# $(BUILD)/overlay-include/<...> in this checkout and build consumers
# against them; the shared prefix files stay untouched.  The overlay
# defaults to the prefix include dir when unset, so existing builds
# are unchanged until a checkout opts in.
#
# Variable semantics (do not conflate):
#   OVERLAY_INCLUDE       include directory to prepend (may equal
#                         $(PREFIX)/include when unset).
#   HURD_PREFIX           the real install prefix; the virtio Makefile
#                         derives $(HURD_PREFIX)/include/... paths (MIG
#                         .defs inputs) from it, so it must never be
#                         pointed at an include dir.
#   HURD_INCLUDE          include dir for the MIG stub generation
#                         (-I flag and .defs prerequisites); equals
#                         OVERLAY_INCLUDE so overlay .defs win.
VIRTIO_MSIX ?=

# Mode boundary (single place): the default INTx build links the shared
# PREFIX libraries and reads overlay/shared headers; the opt-in MSI-X
# build additionally prepends the shadow MSI_PREFIX (device.defs with
# MSI routines, libpciaccess/libirqhelp with MSI symbols).  Putting the
# shadow on the default path would poison every INTx link: the shadow
# libirqhelp needs device_intr_*_msi stubs that the shared libmachuser
# (built by glibc from the shared prefix device.defs) does not have.
# 9pfs shares VIRTIO_COMMON_FLAGS but ignores LDFLAGS, so it only sees
# the CPATH side, which is mode-correct for the same reason.
OVERLAY_INCLUDE ?= $(PREFIX)/include
ifeq ($(VIRTIO_MSIX),1)
MSI_LIB_FLAGS := -L$(MSI_PREFIX)/lib
MSI_INCLUDE := $(MSI_PREFIX)/include:
# MSI-X MIG generation must use the shadow device.defs (with MSI
# routines), not an overlay seeded from the shared prefix (without).
HURD_INCLUDE ?= $(MSI_PREFIX)/include
else
MSI_LIB_FLAGS :=
MSI_INCLUDE :=
HURD_INCLUDE ?= $(OVERLAY_INCLUDE)
endif
# NOTE: to bisect device.defs differences, pass
# HURD_INCLUDE=$(MSI_PREFIX)/include (MSI-X) or $(OVERLAY_INCLUDE)
# (default) explicitly; the defaults above follow the mode.
# Cross-compile flags shared by the virtio drivers and 9pfs (both link the
# cross prefix the same way). VIRTIO_MAKEFLAGS adds HURD_SRC/HURD_PREFIX on
# top; 9pfs inlines these directly with its own LIBS and MIG overrides.
VIRTIO_COMMON_FLAGS = \
    PATH=$(PREFIX)/bin:$$PATH \
    CC=$(PREFIX)/bin/x86_64-gnu-gcc \
    CPATH=$(MSI_INCLUDE)$(OVERLAY_INCLUDE):$(PREFIX)/include \
    LDFLAGS="$(MSI_LIB_FLAGS)"

# Private build directory for MSI-X virtio builds.  The virtio tree is a
# single shared checkout ($(VIRTIO_DIR)) whose top level holds MSI-X
# objects and legacy/ holds INTx objects; `make clean` there deletes
# both layouts, so two hurdkit checkouts (or a default build racing an
# MSI-X build) clobber each other mid-compile.  MSI-X builds therefore
# never run in $(VIRTIO_DIR): the target below stages a private copy at
# $(BUILD)/virtio-msix (tracked files only, via git ls-files, so stale
# objects from another checkout/mode cannot leak in) and builds there.
# The default INTx build keeps using $(VIRTIO_DIR)/legacy directly,
# which is the layout the image staging and test scripts expect.
ifeq ($(VIRTIO_MSIX),1)
VIRTIO_BUILD_DIR := .
VIRTIO_SRC_DIR ?= $(BUILD)/virtio-msix
else
VIRTIO_BUILD_DIR := legacy
VIRTIO_SRC_DIR ?= $(VIRTIO_DIR)
endif

# Stage the private MSI-X tree from the virtio checkout.  Tracked files
# only (git ls-files): untracked objects/binaries from a concurrent
# default build must not be copied, or the mode stamp would happily
# reuse INTx objects for an MSI-X link.  The destination is recreated
# from scratch so files deleted upstream cannot linger as stale
# objects/headers in the private tree.
virtio-msix-tree: FORCE
ifeq ($(VIRTIO_MSIX),1)
	@rm -rf $(VIRTIO_SRC_DIR) && mkdir -p $(VIRTIO_SRC_DIR)
	@git -C $(VIRTIO_DIR) ls-files -z | \
	    while IFS= read -r -d '' f; do \
	        mkdir -p "$(VIRTIO_SRC_DIR)/$$(dirname "$$f")" && \
	        cp "$(VIRTIO_DIR)/$$f" "$(VIRTIO_SRC_DIR)/$$f"; \
	    done
	@echo "staged MSI-X virtio tree at $(VIRTIO_SRC_DIR)"
else
	@echo "virtio-msix-tree: not staging (VIRTIO_MSIX != 1; default INTx build uses $(VIRTIO_DIR) directly)"
endif

VIRTIO_MAKEFLAGS = \
    $(VIRTIO_COMMON_FLAGS) \
    VIRTIO_MSIX=$(VIRTIO_MSIX) \
    HURD_PREFIX=$(PREFIX) \
    HURD_INCLUDE=$(HURD_INCLUDE) \
    HURD_SRC=$(REPO_ROOT)/3p/hurd \
    CFLAGS="$(CFLAGS)" \
    LIBS="shouldbeinlibc ihash ports iohelp fshelp trivfs pciaccess hurduser machuser irqhelp"

# NOTE: these targets build virtio drivers per $VIRTIO_MSIX (default off =
# INTx-only binaries under $(VIRTIO_DIR)/legacy/; =1 = MSI-X binaries in
# the private $(VIRTIO_SRC_DIR)).  Gates spell the build tree via
# VIRTIO_BUILD_DIR/VIRTIO_SRC_DIR so the same targets are correct in
# either mode instead of silently testing the other layout.  The
# top-level Makefile forwards an opt-in VIRTIO_MSIX=1 only when the
# caller sets it, keeping legacy staging the default.

# Hurd servers/translators to ship in a vm image (subdirs of 3p/hurd).
# Must mirror the top-level Makefile's HURD_SERVERS_SUBDIRS default.
# Excludes daemons and trans, which use makemode := servers (multiple
# binaries per dir) and don't fit the single-binary-per-dir loop.
HURD_SERVERS_SUBDIRS ?= auth proc exec startup mach-defpager term \
	ext2fs tmpfs fatfs pci-arbiter \
	storeio pfinet console init devnode pflocal boot \
	hostmux usermux ftpfs shutdown rtc \
	eth-multiplexer

# Seed the per-checkout header overlay from the shared prefix.  The
# overlay is a plain copy (not a symlink farm) so edits in this
# checkout never write through to the shared prefix.  A manifest of
# the seeded file hashes lets re-seeding refuse to clobber locally
# edited files (see toolchain/overlay_seed.py; OVERLAY_FORCE=1 to
# overwrite).  Consumers opt in with
# OVERLAY_INCLUDE=$(BUILD)/overlay-include (see the HURD_INCLUDE
# comment above).
overlay-headers:
	@mkdir -p $(BUILD)/overlay-include
	@python3 $(REPO_ROOT)/toolchain/overlay_seed.py $(PREFIX)/include $(BUILD)/overlay-include
	@if [ -f $(BUILD)/overlay-include/device/device.defs ] \
	    && ! cmp -s $(BUILD)/overlay-include/device/device.defs \
	              $(MSI_PREFIX)/include/device/device.defs 2>/dev/null; then \
	    echo "overlay-headers: WARNING: overlay device/device.defs differs from the shadow copy in $(MSI_PREFIX)/include; re-seed (overlay-headers) or rebuild gnumach shadow headers if the drift is unintended" >&2; \
	fi
	@if [ -f $(BUILD)/overlay-include/hurd/irqhelp.h ] \
	    && ! cmp -s $(BUILD)/overlay-include/hurd/irqhelp.h \
	              $(MSI_PREFIX)/include/hurd/irqhelp.h 2>/dev/null; then \
	    echo "overlay-headers: WARNING: overlay hurd/irqhelp.h differs from the shadow copy in $(MSI_PREFIX)/include; re-seed (overlay-headers) if unintended" >&2; \
	fi

# Template for the dynamic virtio drivers: the virtio repo Makefile's
# default target builds every driver in one pass, so each hurdkit target
# only (re)builds it and gates on the binaries it names.  The gate list
# is per-driver because the repo Makefile builds more than each harness
# installs (console .so modules, RPC clients, ...).  libtrivfs is a
# prerequisite of every driver, not just 9p: the one-pass build compiles
# virtio-9p.o, which includes hurd/trivfs.h, and only the libtrivfs
# stage installs that header.
# $(1) = target/driver name, $(2) = space-separated gate binaries
# (relative to $(VIRTIO_BUILD_DIR)), $(3) = extra prerequisites (optional).
define virtio_driver_target
virtio-$(1): hurd libpciaccess libirqhelp libtrivfs $(3)
	@exec 9>"$$(VIRTIO_SRC_DIR).lock"; flock 9; \
	$$(MAKE) -C $$(VIRTIO_SRC_DIR) clean && \
	$$(MAKE) -C $$(VIRTIO_SRC_DIR) $$(VIRTIO_MAKEFLAGS)
	@echo "=== gate: virtio-$(1) ==="
	$$(foreach b,$(2),file $$(VIRTIO_SRC_DIR)/$$(VIRTIO_BUILD_DIR)/$$(b);)
endef

# MSI-X builds stage a private tree first (see VIRTIO_SRC_DIR above);
# virtio-msix-tree is a no-op in the default INTx mode.
ifeq ($(VIRTIO_MSIX),1)
VIRTIO_TREE_PREREQ := virtio-msix-tree
else
VIRTIO_TREE_PREREQ :=
endif

$(eval $(call virtio_driver_target,9p,virtio-9p,$(VIRTIO_TREE_PREREQ)))
$(eval $(call virtio_driver_target,balloon,virtio-balloon,$(VIRTIO_TREE_PREREQ)))
$(eval $(call virtio_driver_target,gpu,virtio-gpu virtio-gpu-console.so,$(VIRTIO_TREE_PREREQ)))
$(eval $(call virtio_driver_target,input,virtio-input virtio-input-console.so,$(VIRTIO_TREE_PREREQ)))
$(eval $(call virtio_driver_target,serial,virtio-serial vser-client,$(VIRTIO_TREE_PREREQ)))
$(eval $(call virtio_driver_target,vsock,virtio-vsock vvsock-client,$(VIRTIO_TREE_PREREQ)))
$(eval $(call virtio_driver_target,blk,virtio-blk vblk-client,$(VIRTIO_TREE_PREREQ)))
$(eval $(call virtio_driver_target,net,virtio-net vnet-client,$(VIRTIO_TREE_PREREQ)))

# Virtio driver builds run `make clean` in the active tree and rebuild
# every driver in one pass, so two driver targets in one parallel make
# race on clean/build artifacts (observed .mode-stamp failures).  The
# template below serializes clean+build with a lockfile; `make -j`
# still parallelizes inside each sub-make.

# Static build of virtio-blk: links all Hurd libs (including libpciaccess.a)
# into a single self-contained binary named virtio-blk.static, suitable for
# the vm image where dynamic library paths may not be set up.
# Compiles objects via the repo Makefile, then links manually with -static and
# --start-group/--end-group to break circular static-archive references
# between libmachdev, libtrivfs, libports, libiohelp, libfshelp and
# libshouldbeinlibc.
# The static binary serves the bootstrap chain (--next-task) and --serve
# through libmachdev (the rumpdisk pattern); its virtio-blk-machdev.o
# replaces the libports translator objects (virtio-blk-serve.o,
# virtio-serve.o, deviceServer.o, notifyServer.o), which define the same
# trivfs hooks and ds_device_* symbols as libmachdev and cannot be linked
# beside it.  The dynamic virtio-blk keeps that libports path.
# The static libraries for shouldbeinlibc, ihash, ports, iohelp, fshelp,
# trivfs, machdev, pciaccess, hurduser, machuser and irqhelp must be
# pre-installed (built by the hurd/libtrivfs/libmachdev/libirqhelp/
# libpciaccess targets; pciaccess and irqhelp come from their mode-selected
# prefixes, the rest from PREFIX). The pin in 3p/hurd blocks those targets
# here, so we check explicitly instead of declaring a make dependency.
virtio-blk-static: libmachdev libpciaccess $(VIRTIO_TREE_PREREQ)
	@exec 9>"$(VIRTIO_SRC_DIR).lock"; flock 9; \
	$(MAKE) -C $(VIRTIO_SRC_DIR) clean && \
	$(MAKE) -C $(VIRTIO_SRC_DIR) $(VIRTIO_MAKEFLAGS) && \
	$(MAKE) -C $(VIRTIO_SRC_DIR) $(VIRTIO_BUILD_DIR)/virtio-blk-machdev.o $(VIRTIO_MAKEFLAGS)
	@missing=; \
	for pair in shouldbeinlibc=$(PREFIX)/lib ihash=$(PREFIX)/lib ports=$(PREFIX)/lib \
	            iohelp=$(PREFIX)/lib fshelp=$(PREFIX)/lib trivfs=$(PREFIX)/lib \
	            machdev=$(PREFIX)/lib hurduser=$(PREFIX)/lib machuser=$(PREFIX)/lib \
	            pciaccess=$(LIBPCIACCESS_PREFIX)/lib irqhelp=$(LIBIRQHELP_PREFIX)/lib; do \
	    lib=$${pair%%=*}; dir=$${pair#*=}; \
	    [ -f "$$dir/lib$${lib}.a" ] || missing="$$missing lib$${lib}.a"; \
	done; \
	if [ -n "$$missing" ]; then \
	    echo "virtio-blk-static: missing static libraries:$$missing" >&2; \
	    echo "  Build them first (e.g. make -C toolchain hurd libtrivfs libmachdev libirqhelp libpciaccess)" >&2; \
	    exit 1; \
	fi
	$(PREFIX)/bin/x86_64-gnu-gcc -static \
	    $(MSI_LIB_FLAGS) -L$(PREFIX)/lib \
	    $(VIRTIO_SRC_DIR)/$(VIRTIO_BUILD_DIR)/virtio-blk.o \
	    $(VIRTIO_SRC_DIR)/$(VIRTIO_BUILD_DIR)/virtio-blk-dev.o \
	    $(VIRTIO_SRC_DIR)/$(VIRTIO_BUILD_DIR)/virtio-blk-req.o \
	    $(VIRTIO_SRC_DIR)/$(VIRTIO_BUILD_DIR)/virtio-blk-hurd.o \
	    $(VIRTIO_SRC_DIR)/$(VIRTIO_BUILD_DIR)/virtio-blk-machdev.o \
	    $(VIRTIO_SRC_DIR)/$(VIRTIO_BUILD_DIR)/virtio-pool.o \
	    $(VIRTIO_SRC_DIR)/$(VIRTIO_BUILD_DIR)/virtio-pci.o \
	    $(VIRTIO_SRC_DIR)/$(VIRTIO_BUILD_DIR)/virtio-pci-modern.o \
	    $(VIRTIO_SRC_DIR)/$(VIRTIO_BUILD_DIR)/virtio-queue.o \
	    -o $(VIRTIO_SRC_DIR)/virtio-blk.static -pthread \
	    -Wl,--start-group \
	    -lmachdev -lshouldbeinlibc -lihash -lports -liohelp -lfshelp \
	    -ltrivfs -lpciaccess -lhurduser -lmachuser -lirqhelp \
	    -Wl,--end-group
	@echo "=== gate: virtio-blk-static ==="
	file $(VIRTIO_SRC_DIR)/virtio-blk.static

# Clean the virtio driver build artifacts in the active tree only:
# the default build cleans $(VIRTIO_DIR), an MSI-X build cleans the
# private $(VIRTIO_SRC_DIR) and leaves $(VIRTIO_DIR) untouched.
virtio-clean:
ifeq ($(VIRTIO_MSIX),1)
	@test -d $(VIRTIO_SRC_DIR) && $(MAKE) -C $(VIRTIO_SRC_DIR) clean || true
else
	$(MAKE) -C $(VIRTIO_DIR) clean
endif

verify-vm: 9pfs
	@echo "=== V2: ELF check ==="
	file $(REPO_ROOT)/3p/9pfs/9pfs
	$(PREFIX)/bin/x86_64-gnu-readelf -h $(REPO_ROOT)/3p/9pfs/9pfs | sed -n '1,12p'
	@echo "=== V3: install into VM ==="
	scp -P $(SSH_PORT) -i $(REPO_ROOT)/img/keys/root_p384 -o StrictHostKeyChecking=accept-new \
	    $(REPO_ROOT)/3p/9pfs/9pfs root@127.0.0.1:/tmp/9pfs
	ssh -p $(SSH_PORT) -i $(REPO_ROOT)/img/keys/root_p384 -o StrictHostKeyChecking=accept-new \
	    root@127.0.0.1 'file /tmp/9pfs && chmod 755 /tmp/9pfs'
	@echo "=== V4: smoke test ==="
	ssh -p $(SSH_PORT) -i $(REPO_ROOT)/img/keys/root_p384 -o StrictHostKeyChecking=accept-new \
	    root@127.0.0.1 '/tmp/9pfs --version'
	ssh -p $(SSH_PORT) -i $(REPO_ROOT)/img/keys/root_p384 -o StrictHostKeyChecking=accept-new \
	    root@127.0.0.1 '/tmp/9pfs --help; echo EXIT=$$?'

# Prefix age-skew audit/repair (see toolchain/prefix_skew.py). The
# Hurd-lib stages skip on artifact existence alone, so a glibc pin
# bump strands libs linked against the old libc; audit lists DSOs
# whose needed GLIBC_* exceeds the prefix libc's defined ceiling,
# repair salvages them (with their .a siblings) and rebuilds the
# owning stages so their gates fire again. Clean prefix: no-op.
prefix-audit:
	python3 $(REPO_ROOT)/toolchain/prefix_skew.py audit $(PREFIX)

prefix-repair:
	python3 $(REPO_ROOT)/toolchain/prefix_skew.py repair $(PREFIX)
	$(MAKE) hurd libtrivfs libirqhelp libmachdev libpciaccess hurd-libstore libuuid parted gpg-error gcrypt

clean:
	rm -rf $(BUILD)/*

# --- docker backend ----------------------------------------------------------

else ifeq ($(BACKEND),docker)

# Stages 1–6 run inside the container with /src/3p (Hurd sources, ro) and
# /opt/x86_64-gnu (install prefix, rw) bind-mounted. Stages 7–8 (Hurd
# libs, 9pfs) additionally need MIG (already installed by the container run
# above) and are intentionally stubbed here.
toolchain: 3p-pin Dockerfile.hurd-x86_64-gnu docker-stages.sh
	docker build -t hurd-x86_64-gnu -f Dockerfile.hurd-x86_64-gnu .
	@echo "=== running build stages 1-6 in container ==="
	mkdir -p $(HOME)/opt/x86_64-gnu
	docker run --rm \
	    --user "$$(id -u):$$(id -g)" \
	    -e HOME=/tmp/home \
	    -v $$(readlink -f $(REPO_ROOT)/3p):/src/3p:ro \
	    -v $(HOME)/opt/x86_64-gnu:/opt/x86_64-gnu:rw \
	    hurd-x86_64-gnu

binutils gcc1 gcc2 gnumach mig glibc: toolchain
	@echo "stages $@ are run by the container above (binutils -> gcc2, incl. MIG)"

hurd gpg-error gcrypt libpciaccess libirqhelp libmachdev libtrivfs 9pfs verify-vm \
virtio-9p virtio-balloon virtio-blk virtio-net virtio-gpu virtio-input virtio-serial virtio-vsock virtio-blk-static virtio-msix-tree virtio-clean: toolchain
	@echo "stage $@ is not implemented in the docker backend yet;"
	@echo "run it host-local: make -C toolchain $@ BACKEND=hostlocal"
	@echo "(MIG, the Hurd headers and glibc are installed in the prefix;"
	@echo "the Hurd libraries build against the freshly built glibc)"

fetch: toolchain
	@echo "sources are fetched inside the Docker image during docker build"

toolchain-clean:
	docker rmi -f hurd-x86_64-gnu 2>/dev/null || true

clean: toolchain-clean

endif
