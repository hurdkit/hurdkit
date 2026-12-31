# Fetch, convert, and boot a Debian GNU/Hurd x86_64 image via QEMU.
#
# The downloaded image is stored in img/ and is never deleted.
# A pristine qcow2 base disk is created from it (after offline
# preparation), and the VM boots from a temporary copy-on-write
# overlay so the base stays unchanged.

# Pinned Hurd image version
VERSION       := 20260314

# Configuration
REPO_ROOT     ?= $(CURDIR)
IMG_DIR       := img
IMG_URL       := https://cdimage.debian.org/cdimage/ports/latest/hurd-amd64/debian-hurd-amd64-$(VERSION).img.tar.xz
MD5_SUM       := 91dc71608fcfc9f237028f1fe87c39c2
IMG_TAR       := $(IMG_DIR)/debian-hurd-amd64-$(VERSION).img.tar.xz
RAW_IMG       := $(IMG_DIR)/debian-hurd-amd64-$(VERSION).img
# Out-of-tree cross build directory (matches toolchain/Makefile). Per-checkout
# under the repo root, not a shared ~/work dir: several checkouts may build at
# once, and the toolchain targets rm -rf their build subdirs, which deleted a
# concurrent build's tree mid-compile ("can't create *.o: No such file").
BUILD         ?= $(abspath $(REPO_ROOT))/build
# Cross prefix holding hurdkit-built libraries (matches toolchain/Makefile):
# the VM image ships libpciaccess/libirqhelp/libmachuser from here because
# the packages image's versions predate the MSI-X symbols.
PREFIX        ?= $(HOME)/opt/x86_64-gnu
# Per-checkout shadow prefix for opt-in MSI-X artifacts (matches
# toolchain/Makefile): used by the VIRTIO_MSIX=1 build; the default INTx
# build links and installs libpciaccess in PREFIX.
MSI_PREFIX    ?= $(BUILD)/msi-prefix
# Stamp for the extraction step: the tarball preserves the member mtime,
# which is older than the tarball itself, so the raw image would otherwise
# be extracted again on every make invocation.
EXTRACT_STAMP := $(IMG_DIR)/.extracted
WORK_IMG      := $(IMG_DIR)/hurd.work.img
# "base" is the raw, offline-prepared OS image: no accounts, no SSH keys,
# no guest packages.  Every provisioning step lands in its own staged image
# on top of it (accounts -> packages -> kernel), so rebuilding the base
# never silently drops the provisioning, and the test harnesses can take
# their CoW snapshots from the stage that matches what they need.
#
# All modifications happen on the qcow2 base (built from a temporary raw
# copy).  The downloaded .img is only ever read: it may be a symlink to
# an image shared between several checkouts, and every step below treats
# it as read-only (extraction is skipped while it exists, preparation
# copies it and refuses source == work, verification opens it read-only).
BASE_IMG      := $(IMG_DIR)/hurd.base.qcow2
# Fingerprint of the inputs that produced the base image (same inputs:
# existing base is reused as is, however old it is; different inputs:
# the base is rebuilt).  Stored beside the base as a sidecar so that a
# base copied or linked in from another checkout can be recognised and
# adopted ("make adopt-base").  ?= so the whole family can be shared
# between checkouts at once: BASE_IMG=../img/hurd.base.qcow2 BASE_FP=...
BASE_FP       ?= $(BASE_IMG).fp
# Force a base rebuild even when the fingerprint matches.  The check is
# skipped with FORCE_BASE=1 (the preparation script's --force).
FORCE_BASE    ?= 0
TMP_DIR       := $(IMG_DIR)/tmp
MEMORY        := 2G
CPU_COUNT     := 4
# ?= so the port can come from the environment or the command line
# (SSH_PORT=2223 make run): everything below (run, run-nokvm, ssh,
# ssh-peon, the provisioning stages) already uses this one variable.
SSH_PORT      ?= 2222
SSH_HOST      ?= 127.0.0.1
REUSE         ?= 0
ROOT_PASSWORD := hurdkit
# The in-VM package upgrade is off by default: the sid archive ships a
# hurd-dev that cannot be unpacked on Hurd. Set it to 1 to run
# "apt-get update" and "apt-get upgrade" during the provisioning.
RUN_APT_UPGRADE ?= 0
# The packages that the guest gets during the provisioning. The list can be
# changed, and the provisioning installs the packages that are missing.
# libx11-data supplies the X11 Compose tables that the Hurd console's
# xkbcommon-based pc_kbd driver loads, so it is installed even though the
# removal list purges the rest of the X11 data.
GUEST_PACKAGES := curl python3 gdb git jq libx11-data
# Staged image builds (make stage): VARIANT is the image that is produced,
# STAGE the stage that is applied on top of STAGE_INPUT, CUSTOM_KERNEL the
# host-built kernel binary that the kernel stage ships in the overlay.
STAGE_INPUT   ?= $(BASE_IMG)
VARIANT       ?= $(IMG_DIR)/hurd.kernel.qcow2
STAGE         ?= kernel
CUSTOM_KERNEL ?=
# The image the test harnesses boot: the staged packages variant carries
# the account SSH keys (accounts stage) and gdb/python3 (packages stage),
# unlike the raw base.  As a make prerequisite it pulls the stage chain
# (base -> accounts -> packages) through the rules below when missing or
# stale, so a test run never boots an image without keys.
TEST_IMG      ?= $(IMG_DIR)/hurd.packages.qcow2
# A host directory copied into the guest filesystem by the kernel stage,
# for out-of-tree drivers, init scripts etc.  CUSTOM_KERNEL travels in
# the same overlay.
CUSTOM_OVERLAY ?=
# The SSH keys of the guest accounts. The private keys stay in this
# directory and are used to log into the guest without a password.
SSH_KEY_DIR   := $(IMG_DIR)/keys
# The host directory shared with the guest through virtio-9p, and the
# standalone repo of the virtio drivers (translator and daemons).
# VIRTIO_DIR is overridable so a workbranch (e.g. ~/src/virtio) can be
# built and tested without touching the checked-out tree.
SHARE_DIR     := $(CURDIR)/$(IMG_DIR)/share
# Opt-in MSI-X virtio build (default empty = INTx/legacy layout).
VIRTIO_MSIX   ?=
VIRTIO_DIR    ?= $(HOME)/src/virtio
VIRTIO_NET_DIR ?= $(VIRTIO_DIR)
VNET_IMG       ?= $(IMG_DIR)/hurd.vnet.qcow2
# Virtio binary locations follow the build mode (see the VIRTIO_MSIX
# block below): the default INTx build lands under legacy/ in the
# shared virtio checkout and is staged exactly (never a stale top-level
# MSI-X build); an opt-in VIRTIO_MSIX=1 build lands at the top level of
# the private $(BUILD)/virtio-msix tree.  The *_BIN variables are the
# single spelling image staging and the file-target rules share, so
# the two modes cannot stage each other's binaries.
ifeq ($(VIRTIO_MSIX),1)
VIRTIO_TREE := $(BUILD)/virtio-msix
VIRTIO_BLK_STATIC := $(VIRTIO_TREE)/virtio-blk.static
VIRTIO_9P_BIN := $(VIRTIO_TREE)/virtio-9p
VIRTIO_BALLOON_BIN := $(VIRTIO_TREE)/virtio-balloon
VIRTIO_BLK_BIN := $(VIRTIO_TREE)/virtio-blk
VIRTIO_BLK_CLIENT_BIN := $(VIRTIO_TREE)/vblk-client
VIRTIO_NET_BIN := $(VIRTIO_TREE)/virtio-net
VIRTIO_NET_CLIENT_BIN := $(VIRTIO_TREE)/vnet-client
else
VIRTIO_TREE := $(VIRTIO_DIR)
VIRTIO_BLK_STATIC := $(VIRTIO_DIR)/virtio-blk.static
VIRTIO_9P_BIN := $(VIRTIO_DIR)/legacy/virtio-9p
VIRTIO_BALLOON_BIN := $(VIRTIO_DIR)/legacy/virtio-balloon
VIRTIO_BLK_BIN := $(VIRTIO_DIR)/legacy/virtio-blk
VIRTIO_BLK_CLIENT_BIN := $(VIRTIO_DIR)/legacy/vblk-client
VIRTIO_NET_BIN := $(VIRTIO_NET_DIR)/legacy/virtio-net
VIRTIO_NET_CLIENT_BIN := $(VIRTIO_NET_DIR)/legacy/vnet-client
endif
# The gnumach source checkout used for the kernel build. Override this to
# build a worktree instead of the pinned 3p checkout.
GNUMACH_DIR   ?= 3p/gnumach
# Number of CPUs configured in the gnumach kernel.
GNUMACH_NCPUS ?= 1
# Tickless gnumach build.
GNUMACH_TICKLESS ?= yes
# Profiling counters build (MACH_COUNTERS=1; see
# 3p/gnumach/kern/counters.c). Read back via HOST_COUNTERS_INFO.
GNUMACH_COUNTERS ?= no
# Device drivers compiled into gnumach. Ideally set to "none" for the vm image
# (virtio provides all needed devices); empty keeps all drivers.
GNUMACH_DEVICE_DRIVERS ?= none
# Optimization flags for cross-compiled Hurd userspace and virtio drivers.
CFLAGS ?= -O2 -g -Wall
# Per-checkout header overlay for consumer builds (see toolchain/Makefile).
# Empty/unset means the shared prefix include dir; set to
# $(BUILD)/overlay-include (after `make -C toolchain overlay-headers`)
# to build virtio/9pfs consumers against this checkout's headers.
# Forwarded to every toolchain sub-make below.
OVERLAY_INCLUDE ?=
TOOLCHAIN_OVERLAY_ARG := $(if $(OVERLAY_INCLUDE),OVERLAY_INCLUDE=$(OVERLAY_INCLUDE))
# Opt-in MSI-X virtio build (see toolchain/Makefile): empty (default) builds
# the INTx-only drivers under legacy/ and stages those binaries above; set
# VIRTIO_MSIX=1 to build the top-level MSI-X layout instead, which needs the
# shadow MSI_PREFIX libraries shipped in the VM image (see SHIPPED_LIB_DIRS).
# Forwarded, never forced, so the shipped image stays on the legacy staging
# path unless the caller explicitly opts in.
TOOLCHAIN_VIRTIO_MSIX_ARG := $(if $(VIRTIO_MSIX),VIRTIO_MSIX=$(VIRTIO_MSIX))
# Common virtio forwarding bundle: every toolchain sub-make below that
# builds a virtio driver needs the mode flag, the source tree, CFLAGS
# and the overlay arg.  One spelling means a new forwarded variable
# cannot be forgotten on one target (the failure mode this replaced:
# 14 hand-copied argument lists).
TOOLCHAIN_VIRTIO_ARGS = $(TOOLCHAIN_VIRTIO_MSIX_ARG) VIRTIO_DIR=$(VIRTIO_DIR) CFLAGS="$(CFLAGS)" $(TOOLCHAIN_OVERLAY_ARG)
TOOLCHAIN_VIRTIO_NET_ARGS = $(TOOLCHAIN_VIRTIO_MSIX_ARG) VIRTIO_DIR=$(VIRTIO_NET_DIR) CFLAGS="$(CFLAGS)" $(TOOLCHAIN_OVERLAY_ARG)
# Track libpciaccess source edits and the installed prefix copy so
# pci-arbiter and the virtio binaries relink when the library changes.
# The active install prefix follows the same mode boundary as
# toolchain/Makefile (shared PREFIX for INTx, shadow MSI_PREFIX for MSI-X).
LIBPCIACCESS_PREFIX = $(if $(filter 1,$(VIRTIO_MSIX)),$(MSI_PREFIX),$(PREFIX))
LIBPCIACCESS_FP_FILE = $(LIBPCIACCESS_PREFIX)/lib/libpciaccess.fp
LIBPCIACCESS_SOURCES := $(shell find 3p/libpciaccess -type f -not -path '*/.git/*' \
	-not -name '*.o' -not -name '*.a' -not -name '*.so' -not -name '*.so.*' 2>/dev/null)
FORCE_LIBPCIACCESS ?= 0
# The vm image and its overlay directory.
HURD_VM_IMG           := $(IMG_DIR)/hurd.vm.qcow2
HURD_OVERLAY_DIR      := $(TMP_DIR)/vm-overlay
# Hurd servers/translators to ship in the vm overlay (subdirs of 3p/hurd).
# Must mirror toolchain/Makefile's HURD_SERVERS_SUBDIRS default.
# XXX: console-client
HURD_SERVERS_SUBDIRS  := auth proc exec startup mach-defpager term \
	ext2fs tmpfs fatfs pci-arbiter \
	storeio pfinet console init devnode pflocal boot \
	hostmux usermux shutdown rtc \
	eth-multiplexer
# Track source edits so the gnumach kernel and hurd-servers rebuilds
# when the 3p trees change.
HURD_SOURCES := $(shell find 3p/hurd -type f -not -path '*/.git/*' \
	-not -name '*.o' -not -name '*.a' -not -name '*.so' -not -name '*.so.*' 2>/dev/null)
# 9pfs is built inside its source tree, next to the files that MIG generates:
# only what git tracks there is a source.
NINEPFS_SOURCES := $(wildcard $(addprefix 3p/9pfs/,$(shell git -C 3p/9pfs ls-files 2>/dev/null)))

# Number of vCPUs for the SMP test harness (default 2; must equal
# GNUMACH_NCPUS for the SMP kernel build or gnumach's ACPI parse aborts).
SMP_CPU_COUNT ?= 2

# Number of vCPUs for the UP test harness (default 1; must equal
# GNUMACH_NCPUS for the UP kernel build).
UP_CPU_COUNT ?= 1

# Toolchain
QEMU_SYSTEM   := qemu-system-x86_64
QEMU_IMG      := qemu-img
WGET          := wget
TAR           := tar
MKDIR_P       := mkdir -p
RM            := rm -f
# Serialises the image building steps: two concurrent builds would write to
# the same image files and corrupt them.
LOCK          := flock
LOCK_FILE     := $(IMG_DIR)/.build.lock
SHA256SUM     ?= sha256sum

.PHONY: all download check base check-base adopt-base accounts packages kernel provision stage
.PHONY: run run-nokvm ssh ssh-peon
.PHONY: clean distclean clean-images rebuild no-rebuild-touch
.PHONY: toolchain toolchain-clean toolchain-docker
.PHONY: verify-vm hurd-build
.PHONY: gnumach-kernel smp-kernel up-kernel 9pfs fetch-3p hurd-servers
.PHONY: libpciaccess libpciaccess-clean force-libpciaccess
.PHONY: virtio-blk virtio-blk-static virtio-blk-test virtio-net virtio-net-test
.PHONY: virtio-9p-multi-test
.PHONY: virtio-net-image virtio-net-connectivity-test
.PHONY: virtio-bench-image virtio-bench-vnet-image virtio-bench hurd-vm-image
.PHONY: run-smp-tests run-up-tests smp-image up-image clock-pause-test
.PHONY: virtio-clean gnumach-clean hurd-servers-clean glibc-clean
.PHONY: clean-artifacts clean-shared
.PHONY: release-image

# The default builds the whole image pipeline, with every intermediate
# exposed as its own qcow2 (see the stage rules below).
all: base accounts packages

# Download the image if missing
$(IMG_TAR):
	$(MKDIR_P) $(IMG_DIR)
	$(WGET) -O $@ $(IMG_URL)

# Verify MD5 checksum
check: $(IMG_TAR)
	@echo "$$(md5sum $(IMG_TAR) | cut -d' ' -f1)  $(IMG_TAR)" | grep -q "^$(MD5_SUM)  " || { echo "Checksum failed"; exit 1; }

# Download the image only
download: check

# Extract the raw image from the tarball if missing.  When the raw image
# already exists (a regular file or a symlink to a shared image) the
# extraction is skipped entirely: the shared file must never be
# overwritten, replaced or written through.
$(EXTRACT_STAMP): $(IMG_TAR)
	@if [ -e "$(RAW_IMG)" ] || [ -L "$(RAW_IMG)" ]; then \
		echo "extract: $(RAW_IMG) already present (shared or previously extracted), skipping extraction"; \
	else \
		$(TAR) -xJf $< -C $(IMG_DIR); \
	fi
	touch $@

# Fingerprint of everything that determines the base image content: the
# downloaded source image (by content hash, so a shared/symlinked source
# is recognised wherever it lives), the preparation scripts and the root
# password (the password itself is never stored, only its hash together
# with the other inputs).  The source is hashed on every run, which
# streams a few GiB read-only; when the recorded fingerprint's stat key
# (inode, size, mtime of the resolved source file) still matches, the
# recorded hash is trusted instead and the run stays instant.  A changed
# stat key always re-hashes, so a replaced source can never be mistaken
# for the recorded one; the only trust assumption is that an unchanged
# inode/size/mtime means unchanged content, which holds for a pristine
# downloaded image that nothing here ever writes to.
define BASE_FP_BODY
version=$(VERSION)
md5=$(MD5_SUM)
src_stat=$$(stat -Lc '%i %s %Y' $(RAW_IMG) 2>/dev/null)
src_sha_recorded=$$(sed -n 's/^source_sha256=//p' $(BASE_FP) 2>/dev/null | head -n 1)
src_stat_recorded=$$(sed -n 's/^source_stat=//p' $(BASE_FP) 2>/dev/null | head -n 1)
if [ -n "$$src_stat" ] && [ "$$src_stat" = "$$src_stat_recorded" ] && [ -n "$$src_sha_recorded" ]; then
	source_sha256=$$src_sha_recorded
else
	source_sha256=$$($(SHA256SUM) $(RAW_IMG) 2>/dev/null | cut -d' ' -f1)
fi
prepare_sha256=$$(cat scripts/prepare_base.sh scripts/partition.sh | $(SHA256SUM) | cut -d' ' -f1)
password_sha256=$$(printf '%s' '$(ROOT_PASSWORD)' | $(SHA256SUM) | cut -d' ' -f1)
qemu_img=$$(qemu-img --version 2>/dev/null | head -n 1)
printf '%s\n' "version=$$version" "md5=$$md5" "source_stat=$$src_stat" "source_sha256=$$source_sha256" "prepare_sha256=$$prepare_sha256" "password_sha256=$$password_sha256" "qemu_img=$$qemu_img"
endef
export BASE_FP_BODY

# Prepare the raw image offline (GRUB serial console, passwords, sshd
# configuration), then convert it to a qcow2 base image.  All writes land
# on the raw work copy and on the qcow2 base; the downloaded $(RAW_IMG)
# is only read (it may be a symlink to a shared image).  The phony
# .base-build below runs the fingerprint comparison (reuse / adopt /
# rebuild); the plain file target keeps its timestamp role for the
# staged chain.
base: .base-build $(BASE_IMG)

# The base build:
#   * Reuses the existing base when its fingerprint (see BASE_FP_BODY)
#     still matches the current inputs.  Timestamps alone never force a
#     rebuild, so touching a preparation script, or a base copied or
#     linked in from another checkout, does not discard the staged
#     chain.  A fingerprints-less base is adopted: it is verified with
#     scripts/check_base.sh (read-only) and, when it passes and matches
#     the current scripts and password, the fingerprint is recorded
#     beside it instead of rebuilding.
#   * Otherwise rebuilds: prepare_base.sh (which itself skips a work
#     image that already passes its checks) writes a temporary raw copy
#     derived from the pristine source, qemu-img converts it to qcow2 in
#     a temporary file, and only the finished image is moved into place
#     with its fingerprint.  A symlinked BASE_IMG is refused by default
#     (moving over it would replace the shared file): unlink it first
#     with "make adopt-base" or a manual rm.  Set FORCE_BASE=1 to
#     rebuild regardless of the fingerprint.
# The fingerprint decides reuse for a direct "make base", not timestamps:
# the phony .base-build recipe below runs whenever the base is targeted
# explicitly (make base, and the stage chain on its first build).  It is
# deliberately NOT a prerequisite of $(BASE_IMG): a phony prerequisite
# would run this recipe on every invocation that merely mentions the
# base downstream -- including an up-to-date "make hurd-vm-image" whose
# packages image already exists -- which recomputes the fingerprint (and
# hashes the multi-GiB source whenever its stat cache misses) for
# nothing.  Instead $(BASE_IMG) keeps plain file prerequisites (its
# recipe calls .base-build), so an up-to-date chain skips the base
# entirely, while a missing or stale base (newer script) still rebuilds;
# and "make base" names .base-build directly so it always runs the
# fingerprint comparison.  trade-off: an input change that touches no
# prerequisite timestamp (a replaced source with an old mtime, a changed
# ROOT_PASSWORD passed on the command line) is only caught by that
# explicit run, not by an incremental chain build; "make base" or
# "make check-base" remains the check.
.PHONY: .base-build
$(BASE_IMG): $(EXTRACT_STAMP) scripts/prepare_base.sh scripts/partition.sh scripts/check_base.sh
	$(MAKE) .base-build

.base-build: $(EXTRACT_STAMP)
	@$(MKDIR_P) $(IMG_DIR)
	@printf '%s\n' "$$BASE_FP_BODY" | sh > $(BASE_FP).tmp
	@$(LOCK) $(LOCK_FILE) sh -c 'set -eu; \
		BASE="$(BASE_IMG)"; FP="$(BASE_FP)"; TMPFP="$(BASE_FP).tmp"; \
		if [ "$(FORCE_BASE)" != "1" ] && [ -f "$$BASE" ] && [ -f "$$FP" ]; then \
			sed '/^source_stat=/d' "$$FP" > "$$FP.nostat"; \
			sed '/^source_stat=/d' "$$TMPFP" > "$$TMPFP.nostat"; \
			if cmp -s "$$FP.nostat" "$$TMPFP.nostat"; then \
				echo "base: fingerprint matches, reusing $$BASE as is"; \
				cat "$$TMPFP" > "$$FP"; \
				rm -f "$$TMPFP" "$$FP.nostat" "$$TMPFP.nostat"; \
				exit 0; \
			fi; \
			rm -f "$$FP.nostat" "$$TMPFP.nostat"; \
		fi; \
		if [ "$(FORCE_BASE)" != "1" ] && [ -f "$$BASE" ] && [ ! -f "$$FP" ]; then \
			echo "base: $$BASE has no fingerprint yet, verifying it before adopting ..."; \
			if ROOT_PASSWORD=$(ROOT_PASSWORD) bash scripts/check_base.sh "$$BASE" $(ROOT_PASSWORD) && cat "$$TMPFP" > "$$FP"; then \
				echo "base: adopted $$BASE (fingerprint recorded in $$FP)"; \
				rm -f "$$TMPFP"; \
				exit 0; \
			fi; \
			echo "base: $$BASE did not verify as prepared for the current inputs; rebuilding it" >&2; \
		elif [ -f "$$BASE" ] && [ -f "$$FP" ]; then \
			echo "base: inputs changed since $$BASE was built; rebuilding it"; \
		fi; \
		if [ -L "$$BASE" ]; then \
			echo "base: $$BASE is a symlink; refusing to replace the shared file. Use make adopt-base to use it as is, or unlink it first to rebuild a local base" >&2; \
			exit 1; \
		fi; \
		echo "Building base image $$BASE"; \
		ROOT_PASSWORD=$(ROOT_PASSWORD) bash scripts/prepare_base.sh $(RAW_IMG) $(WORK_IMG); \
		$(QEMU_IMG) convert -f raw -O qcow2 $(WORK_IMG) $(WORK_IMG).qcow2; \
		mv -f $(WORK_IMG).qcow2 "$$BASE"; \
		rm -f $(WORK_IMG); \
		cat "$$TMPFP" > "$$FP"; rm -f "$$TMPFP"'

# Verify the base image without modifying it (and without converting it:
# scripts/check_base.sh serves it read-only over NBD).  Needs
# qemu-nbd/nbdfuse for a qcow2; a raw base is checked in place.
check-base:
	@if [ ! -f "$(BASE_IMG)" ]; then \
		echo "check-base: $(BASE_IMG) not found (build it with '\''make base'\'', or adopt an existing one with '\''make adopt-base'\'')" >&2; \
		exit 1; \
	fi
	@ROOT_PASSWORD=$(ROOT_PASSWORD) bash scripts/check_base.sh $(BASE_IMG) $(ROOT_PASSWORD)

# Adopt a base image that already exists (copied or symlinked in, with no
# fingerprint beside it) after verifying it read-only: records today's
# fingerprint beside it and marks it up to date, instead of rebuilding.
# Refuses an image that does not verify for the current scripts and root
# password; symlink the shared base as $(BASE_IMG) first, for example:
#   ln -s /path/to/shared/hurd.base.qcow2 img/hurd.base.qcow2
#   make adopt-base
adopt-base:
	@printf '%s\n' "$$BASE_FP_BODY" | sh > $(BASE_FP).tmp
	@$(LOCK) $(LOCK_FILE) sh -c 'set -eu; \
		if [ ! -f "$(BASE_IMG)" ]; then \
			echo "adopt-base: $(BASE_IMG) not found; symlink or copy a prepared base there first" >&2; \
			exit 1; \
		fi; \
		echo "adopt-base: verifying $(BASE_IMG) (read-only) ..."; \
		ROOT_PASSWORD=$(ROOT_PASSWORD) bash scripts/check_base.sh $(BASE_IMG) $(ROOT_PASSWORD); \
		cat $(BASE_FP).tmp > "$(BASE_FP)"; \
		touch "$(BASE_IMG)"; \
		echo "adopt-base: $(BASE_IMG) adopted; fingerprint recorded in $(BASE_FP)"'

# The staged provisioning chain, exposed stage by stage: each stage is its
# own qcow2 layered on the previous one, so "base" always stays the raw
# offline-prepared image and a base rebuild propagates through the chain
# instead of being folded into it.
accounts: $(IMG_DIR)/hurd.accounts.qcow2
packages: $(IMG_DIR)/hurd.packages.qcow2
kernel:   $(IMG_DIR)/hurd.kernel.qcow2

# Provisioning alias for the old provision-the-base workflow: build the
# accounts and packages stage images.  The base image itself is never
# provisioned in place.
provision: accounts packages

# Apply one provisioning stage to an image and write a new image layered on
# top of it: accounts -> packages -> kernel -> ... Each stage boots the input
# image in a throwaway overlay and promotes that overlay (with its writes) to
# VARIANT, a thin CoW image backed by the input, so a failed stage never
# touches the input. The kernel stage needs CUSTOM_KERNEL (for example the
# gnumach built under build/gnumach-kernel) or CUSTOM_OVERLAY.
#
#   make stage STAGE=kernel VARIANT=img/hurd.kernel.qcow2 \
#       CUSTOM_KERNEL=build/gnumach-kernel/gnumach
#
# The input image is not a make prerequisite: chaining means the input of a
# stage is the output of the previous one (see the chain rules below), and a
# one-off input does not have a rule. The stage script checks that it exists.
stage:
	@if [ ! -f "$(STAGE_INPUT)" ]; then \
		echo "stage: STAGE_INPUT not found: $(STAGE_INPUT)" >&2; exit 1; \
	fi
	@$(MKDIR_P) $(IMG_DIR)
	@$(LOCK) $(LOCK_FILE) env ROOT_PASSWORD=$(ROOT_PASSWORD) \
		CPU_COUNT=$(CPU_COUNT) MEMORY=$(MEMORY) \
		RUN_APT_UPGRADE=$(RUN_APT_UPGRADE) \
		GUEST_PACKAGES="$(GUEST_PACKAGES)" \
		CUSTOM_KERNEL="$(CUSTOM_KERNEL)" \
		CUSTOM_OVERLAY="$(CUSTOM_OVERLAY)" \
		SSH_KEY_DIR="$(abspath $(SSH_KEY_DIR))" \
		bash scripts/provision_stage.sh $(STAGE) $(abspath $(STAGE_INPUT)) $(abspath $(VARIANT)) $(SSH_PORT)

# The staged chain as real make targets: each stage image is built from the
# output of the previous stage, so rebuilding the variant rebuilds only the
# stages whose input or script changed. The accounts and packages images are
# the pipeline's intermediates; kernel variants are always built on top of
# the packages image, never into the base. An image backs its predecessor by
# path: if that predecessor is rebuilt, rebuild the dependent image too (make
# does, through these rules).
STAGE_ENV = ROOT_PASSWORD=$(ROOT_PASSWORD) \
		CPU_COUNT=$(CPU_COUNT) MEMORY=$(MEMORY) \
		RUN_APT_UPGRADE=$(RUN_APT_UPGRADE) \
		GUEST_PACKAGES="$(GUEST_PACKAGES)" \
		SSH_KEY_DIR="$(abspath $(SSH_KEY_DIR))"

$(SSH_KEY_DIR)/%_p384:
	@mkdir -p $(SSH_KEY_DIR)
	ssh-keygen -t ecdsa -b 384 -N '' -f $@ -C '$*@hurd' >/dev/null

$(SSH_KEY_DIR)/%_p384.pub: $(SSH_KEY_DIR)/%_p384
	@test -f $@ || ssh-keygen -y -f $< > $@

$(IMG_DIR)/hurd.accounts.qcow2: $(BASE_IMG) scripts/provision_stage.sh scripts/provision_guest.py $(SSH_KEY_DIR)/root_p384 $(SSH_KEY_DIR)/root_p384.pub $(SSH_KEY_DIR)/peon_p384 $(SSH_KEY_DIR)/peon_p384.pub
	@$(LOCK) $(LOCK_FILE) env $(STAGE_ENV) \
		bash scripts/provision_stage.sh accounts $(abspath $<) $(abspath $@) $(SSH_PORT)

$(IMG_DIR)/hurd.packages.qcow2: $(IMG_DIR)/hurd.accounts.qcow2 scripts/provision_stage.sh scripts/provision_guest.py
	@$(LOCK) $(LOCK_FILE) env $(STAGE_ENV) \
		bash scripts/provision_stage.sh packages $(abspath $<) $(abspath $@) $(SSH_PORT)

# $(CUSTOM_OVERLAY) is a directory prerequisite: make sees its mtime, which
# changes when entries are added or removed directly in it; an edit deep
# inside does not, and needs a re-run through the prerequisite-free stage
# target (or a touch of the directory).
$(IMG_DIR)/hurd.kernel.qcow2: $(IMG_DIR)/hurd.packages.qcow2 scripts/provision_stage.sh scripts/provision_guest.py $(CUSTOM_KERNEL) $(CUSTOM_OVERLAY)
	@$(LOCK) $(LOCK_FILE) env $(STAGE_ENV) \
		CUSTOM_KERNEL="$(CUSTOM_KERNEL)" \
		CUSTOM_OVERLAY="$(CUSTOM_OVERLAY)" \
		bash scripts/provision_stage.sh kernel $(abspath $<) $(abspath $@) $(SSH_PORT)

# Boot the image in a throwaway overlay for interactive use.  This boots
# the raw base: log in with the root password (the accounts and SSH keys
# live in the staged images).
run: $(BASE_IMG)
	$(MKDIR_P) $(TMP_DIR)
	@OVERLAY=$$(mktemp -u $(TMP_DIR)/XXXXXX.qcow2); \
	trap 'rm -f "$$OVERLAY"' EXIT; \
	$(QEMU_IMG) create -f qcow2 -b $(abspath $(BASE_IMG)) -F qcow2 $$OVERLAY; \
	if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then \
		echo "Booting with KVM acceleration" >&2; \
		$(QEMU_SYSTEM) \
			-enable-kvm \
			-cpu host \
			-smp $(CPU_COUNT) \
			-m $(MEMORY) \
			-drive file=$$OVERLAY,if=ide,cache=writeback \
			-netdev user,id=net0,hostfwd=tcp:$(SSH_HOST):$(SSH_PORT)-:22 \
			-device e1000,netdev=net0 \
			-nographic; \
	else \
		echo "KVM is not available, booting without acceleration" >&2; \
		$(QEMU_SYSTEM) \
			-cpu max \
			-smp $(CPU_COUNT) \
			-m $(MEMORY) \
			-drive file=$$OVERLAY,if=ide,cache=writeback \
			-netdev user,id=net0,hostfwd=tcp:$(SSH_HOST):$(SSH_PORT)-:22 \
			-device e1000,netdev=net0 \
			-nographic; \
	fi

# Boot without KVM
run-nokvm: $(BASE_IMG)
	$(MKDIR_P) $(TMP_DIR)
	@OVERLAY=$$(mktemp -u $(TMP_DIR)/XXXXXX.qcow2); \
	trap 'rm -f "$$OVERLAY"' EXIT; \
	$(QEMU_IMG) create -f qcow2 -b $(abspath $(BASE_IMG)) -F qcow2 $$OVERLAY; \
	$(QEMU_SYSTEM) \
		-cpu max \
		-smp $(CPU_COUNT) \
		-m $(MEMORY) \
		-drive file=$$OVERLAY,if=ide,cache=writeback \
		-netdev user,id=net0,hostfwd=tcp:$(SSH_HOST):$(SSH_PORT)-:22 \
		-device e1000,netdev=net0 \
		-nographic

# SSH into the running VM (the key of the root account is used when it
# exists, otherwise the password is asked for)
ssh:
	@KEY=""; \
	if [ -f "$(SSH_KEY_DIR)/root_p384" ]; then \
		KEY="-i $(SSH_KEY_DIR)/root_p384 -o IdentitiesOnly=yes"; \
	fi; \
	ssh $$KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p $(SSH_PORT) root@$(SSH_HOST)

# SSH into the running VM as the peon account
ssh-peon:
	@KEY=""; \
	if [ -f "$(SSH_KEY_DIR)/peon_p384" ]; then \
		KEY="-i $(SSH_KEY_DIR)/peon_p384 -o IdentitiesOnly=yes"; \
	fi; \
	ssh $$KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p $(SSH_PORT) peon@$(SSH_HOST)

# --- 3p sources (cloned only if they do not exist) ---
# The toolchain builds against git checkouts under 3p/. They are shared
# between this and other checkouts of the repo (3p may be a symlink to a
# common directory), so fetch-3p never deletes, resets or rewrites an
# existing repo; it only clones missing ones and then pins them to the
# exact commits used for the verified build (via toolchain/Makefile).
# The URLs match the verified checkouts.
3P_DIR   ?= 3p
include toolchain/pins.mk

fetch-3p:
	@set -e; \
	if [ -L $(3P_DIR) ] && [ ! -d $(3P_DIR) ]; then \
		echo "fetch-3p: $(3P_DIR) is a dangling symlink; point it at the 3p checkout"; \
		exit 1; \
	fi; \
	if [ ! -e $(3P_DIR) ]; then mkdir $(3P_DIR); fi; \
	if [ ! -d $(3P_DIR) ]; then echo "fetch-3p: $(3P_DIR) exists and is not a directory"; exit 1; fi; \
	for spec in $(3P_REPOS); do \
		repo=$${spec%%:*}; url=$${spec#*:}; \
		if [ -d $(3P_DIR)/$$repo/.git ]; then \
			echo "fetch-3p: $$repo already present, skipping"; \
		elif [ -e $(3P_DIR)/$$repo ]; then \
			echo "fetch-3p: $$repo exists but is not a git repo; refusing to overwrite"; \
			exit 1; \
		else \
			echo "fetch-3p: cloning $$url into $(3P_DIR)/$$repo"; \
			git clone $$url $(3P_DIR)/$$repo; \
		fi; \
	done
	@if [ '$(3P_DIR)' = '3p' ]; then \
		$(MAKE) -C toolchain 3p-pin; \
	else \
		echo "fetch-3p: non-default 3P_DIR; pin the tree manually with 'make -C toolchain 3p-pin' after pointing 3p at it"; \
	fi

# --- cross toolchain (delegates to toolchain/Makefile) ---
toolchain: fetch-3p    ; $(MAKE) -C toolchain toolchain
toolchain-clean:       ; $(MAKE) -C toolchain clean
toolchain-docker: fetch-3p ; $(MAKE) -C toolchain toolchain BACKEND=docker
hurd-build: fetch-3p   ; $(MAKE) -C toolchain hurd $(TOOLCHAIN_OVERLAY_ARG)
gnumach-kernel: fetch-3p ; $(MAKE) -C toolchain gnumach-kernel $(TOOLCHAIN_OVERLAY_ARG) \
	GNUMACH_DIR=$(abspath $(GNUMACH_DIR)) \
	GNUMACH_NCPUS=$(GNUMACH_NCPUS) \
	GNUMACH_TICKLESS=$(GNUMACH_TICKLESS) \
	GNUMACH_COUNTERS=$(GNUMACH_COUNTERS) \
	GNUMACH_DEVICE_DRIVERS=$(GNUMACH_DEVICE_DRIVERS)
gnumach-clean: ; $(RM) -r $(BUILD)/gnumach-kernel $(BUILD)/gnumach-kernel-src \
	$(BUILD)/gnumach $(BUILD)/gnumach-src
smp-kernel: fetch-3p ; $(MAKE) -C toolchain gnumach-kernel $(TOOLCHAIN_OVERLAY_ARG) \
	GNUMACH_DIR=$(abspath $(GNUMACH_DIR)) GNUMACH_NCPUS=2
up-kernel: fetch-3p ; $(MAKE) -C toolchain gnumach-kernel $(TOOLCHAIN_OVERLAY_ARG) \
	GNUMACH_DIR=$(abspath $(GNUMACH_DIR)) GNUMACH_NCPUS=1
9pfs: fetch-3p         ; $(MAKE) -C toolchain 9pfs $(TOOLCHAIN_OVERLAY_ARG)
virtio-9p: fetch-3p    ; $(MAKE) -C toolchain virtio-9p $(TOOLCHAIN_VIRTIO_ARGS)
virtio-balloon: fetch-3p    ; $(MAKE) -C toolchain virtio-balloon $(TOOLCHAIN_VIRTIO_ARGS)
virtio-gpu: fetch-3p       ; $(MAKE) -C toolchain virtio-gpu $(TOOLCHAIN_VIRTIO_ARGS)
virtio-blk: fetch-3p    ; $(MAKE) -C toolchain virtio-blk $(TOOLCHAIN_VIRTIO_ARGS)
virtio-net: fetch-3p    ; $(MAKE) -C toolchain virtio-net $(TOOLCHAIN_VIRTIO_NET_ARGS)
virtio-input: fetch-3p     ; $(MAKE) -C toolchain virtio-input $(TOOLCHAIN_VIRTIO_ARGS)
virtio-serial: fetch-3p    ; $(MAKE) -C toolchain virtio-serial $(TOOLCHAIN_VIRTIO_ARGS)
virtio-vsock: fetch-3p     ; $(MAKE) -C toolchain virtio-vsock $(TOOLCHAIN_VIRTIO_ARGS)
# Clean generated virtio artifacts in every configured driver tree, both
# the default INTx layout under legacy/ and the opt-in MSI-X layout at the
# top level.  The build outputs are listed explicitly (derived from the
# virtio .gitignore) so tracked sources and untracked notes (stuff/, .crush/)
# are never removed.  The private per-checkout MSI-X staging tree is removed
# too, so the next build restages it from VIRTIO_DIR.
virtio-clean:
	@if [ -d "$(VIRTIO_DIR)" ] && [ -f "$(VIRTIO_DIR)/Makefile" ]; then \
	    $(MAKE) -C "$(VIRTIO_DIR)" clean >/dev/null 2>&1 || true; \
	    $(MAKE) -C "$(VIRTIO_DIR)" clean VIRTIO_MSIX=1 >/dev/null 2>&1 || true; \
	fi
	@if [ "$(VIRTIO_NET_DIR)" != "$(VIRTIO_DIR)" ] && [ -d "$(VIRTIO_NET_DIR)" ] \
	    && [ -f "$(VIRTIO_NET_DIR)/Makefile" ]; then \
	    $(MAKE) -C "$(VIRTIO_NET_DIR)" clean >/dev/null 2>&1 || true; \
	    $(MAKE) -C "$(VIRTIO_NET_DIR)" clean VIRTIO_MSIX=1 >/dev/null 2>&1 || true; \
	fi
	@for d in $(sort $(VIRTIO_DIR) $(VIRTIO_NET_DIR)); do \
	    [ -d "$$d" ] || continue; \
	    rm -rf "$$d/legacy"; \
	    rm -f "$$d"/*.o "$$d"/*.d "$$d"/*.sdefsi* \
	        "$$d"/*Server.c "$$d"/vserDeviceReply.c "$$d"/*_S.h \
	        "$$d"/.mode-stamp "$$d"/device-legacy.defs* \
	        "$$d"/virtio-9p "$$d"/virtio-balloon "$$d"/virtio-blk \
	        "$$d"/virtio-blk.static "$$d"/virtio-blk.static.* \
	        "$$d"/vblk-client "$$d"/virtio-net "$$d"/vnet-client \
	        "$$d"/virtio-gpu "$$d"/virtio-gpu-console.so \
	        "$$d"/virtio-input "$$d"/virtio-input-console.so \
	        "$$d"/virtio-modern-test "$$d"/virtio-serial "$$d"/vser-client \
	        "$$d"/virtio-vsock "$$d"/vvsock-client "$$d"/virtio-vsock-proxy; \
	done
	$(RM) -r $(BUILD)/virtio-msix
storeio: fetch-3p       ; $(MAKE) -C toolchain storeio $(TOOLCHAIN_OVERLAY_ARG)
hurd-servers: fetch-3p   ; $(MAKE) -C toolchain hurd-servers $(TOOLCHAIN_OVERLAY_ARG)
# All Hurd out-of-tree build trees (servers, storeio, libstore, libtrivfs,
# libirqhelp, libmachdev) plus 9pfs.  The other prefix-installed library
# build trees (parted, libuuid, libpciaccess, libgpg-error, libgcrypt) are
# included with their shared-prefix installs.
hurd-servers-clean:
	rm -rf $(BUILD)/hurd-servers $(BUILD)/hurd-servers-src \
	    $(BUILD)/hurd $(BUILD)/hurd-src \
	    $(BUILD)/hurd-libstore $(BUILD)/hurd-libstore-src \
	    $(BUILD)/machdev $(BUILD)/machdev-src \
	    $(BUILD)/libuuid \
	    $(BUILD)/parted $(BUILD)/parted-src \
	    $(BUILD)/libpciaccess $(BUILD)/libpciaccess-static \
	    $(BUILD)/gpg-error $(BUILD)/gpg-error-src \
	    $(BUILD)/gcrypt $(BUILD)/gcrypt-src
	$(RM) $(BUILD)/gcrypt-smoke $(BUILD)/gcrypt-smoke.c $(BUILD)/gcrypt-smoke.o
	@if [ -f 3p/9pfs/Makefile ]; then \
	    $(MAKE) -C 3p/9pfs clean; \
	fi
libpciaccess: fetch-3p   ; $(MAKE) -C toolchain libpciaccess $(TOOLCHAIN_VIRTIO_MSIX_ARG) FORCE_LIBPCIACCESS=$(FORCE_LIBPCIACCESS)
libpciaccess-clean:      ; $(MAKE) -C toolchain libpciaccess-clean $(TOOLCHAIN_VIRTIO_MSIX_ARG)
virtio-blk-static: fetch-3p ; $(MAKE) -C toolchain virtio-blk-static $(TOOLCHAIN_VIRTIO_ARGS)

# Boot the guest with a host directory shared through QEMU's virtio-9p
# device and run the translator test matrix: the device selftest, the
# 9pfs mount gate and the Phase 3 assertions (see scripts/virtio_test.sh).
virtio-test: 9pfs virtio-9p $(TEST_IMG)
	$(MKDIR_P) $(TMP_DIR) $(SHARE_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		VIRTIO_DIR="$(VIRTIO_DIR)" BASE_IMG="$(abspath $(TEST_IMG))" \
		bash scripts/virtio_test.sh
# Shared-IRQ churn: add/exercise/remove the driver in a loop with network
# traffic on the e1000 line shared with virtio-9p.  Targets the
# registration/teardown path the one-shot matrix runs at most twice; see
# scripts/virtio_test.py phase_stress.
virtio-irq-stress: 9pfs virtio-9p $(TEST_IMG)
	$(MKDIR_P) $(TMP_DIR) $(SHARE_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		VIRTIO_DIR="$(VIRTIO_DIR)" BASE_IMG="$(abspath $(TEST_IMG))" \
		MODE=stress bash scripts/virtio_test.sh
# Two virtio-9p shares in one guest: one host directory and one mount
# tag each, two translators, two mounts.  Proves that the driver picks
# the device carrying the tag it was asked for, so the two shares stay
# separate (see scripts/virtio_9p_multi_test.sh).
virtio-9p-multi-test: 9pfs virtio-9p $(TEST_IMG)
	$(MKDIR_P) $(TMP_DIR) $(SHARE_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		VIRTIO_DIR="$(VIRTIO_DIR)" BASE_IMG="$(abspath $(TEST_IMG))" \
		bash scripts/virtio_9p_multi_test.sh
# Boot the guest with QEMU's virtio-balloon device and run the balloon
# matrix: driver selftest, a host-driven inflate/deflate round trip
# through the QEMU monitor (two-sided: guest status, device-model traces),
# churn and the teardown path (see scripts/virtio_balloon_test.sh).
virtio-balloon-test: virtio-balloon $(TEST_IMG)
	$(MKDIR_P) $(TMP_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		VIRTIO_DIR="$(VIRTIO_DIR)" MODE="$(MODE)" RAM_MB="$(RAM_MB)" \
		BASE_IMG="$(abspath $(TEST_IMG))" \
		bash scripts/virtio_balloon_test.sh
# Boot the guest with QEMU's virtio-blk device backed by a disposable raw
# disk image and run the disk matrix: the driver selftest (raw read/write/
# flush plus the Mach semantics layer), two-sided data checks (guest reads
# vs the host-seeded image, guest writes vs the image content afterwards),
# trace-backed device-model evidence, and the no-device negative boot
# (see scripts/virtio_blk_test.sh; plan stuff/virtio_disk_plan.md §7.3).
virtio-blk-test: virtio-blk $(TEST_IMG)
	$(MKDIR_P) $(TMP_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		VIRTIO_DIR="$(VIRTIO_DIR)" MODE="$(MODE)" \
		BASE_IMG="$(abspath $(TEST_IMG))" \
		bash scripts/virtio_blk_test.sh

# Boot the guest with QEMU's virtio-net device and run the network matrix:
# --status, the Phase 1/2 selftest (handshake, status flavors, write
# policy, NET_RCV_MSG delivery), the raw TX/RX traffic probe, a daemon
# smoke test and a Mach-device translator smoke test, plus the no-device
# negative boot (see scripts/virtio_net_test.sh).
virtio-net-test: virtio-net $(TEST_IMG)
	$(MKDIR_P) $(TMP_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		VIRTIO_DIR="$(VIRTIO_NET_DIR)" MODE="$(MODE)" \
		BASE_IMG="$(abspath $(TEST_IMG))" \
		bash scripts/virtio_net_test.sh

# Build a guest image whose primary network interface is virtio-net (replacing
# e1000): stages the virtio-net binary and a matching /etc/network/interfaces
# into the packages image via CUSTOM_OVERLAY.
virtio-net-image: virtio-net $(TEST_IMG) $(BUILD)/hurd-servers/.stamp
	$(MKDIR_P) $(TMP_DIR)/vnet-overlay/hurd $(TMP_DIR)/vnet-overlay/etc/network
	cp $(VIRTIO_NET_BIN) $(TMP_DIR)/vnet-overlay/hurd/virtio-net
	chmod 755 $(TMP_DIR)/vnet-overlay/hurd/virtio-net
	# Stage the freshly built pfinet too: without this the image silently
	# runs the packages image's Debian pfinet and pfinet changes never
	# reach the connectivity/bench guests (image provenance trap).
	cp $(BUILD)/hurd-servers/pfinet/pfinet $(TMP_DIR)/vnet-overlay/hurd/pfinet
	chmod 755 $(TMP_DIR)/vnet-overlay/hurd/pfinet
	printf '%s\n' \
	  '# This file describes the network interfaces available on your system' \
	  '# and how to activate them. For more information, see interfaces(5).' \
	  '' \
	  '# The loopback network interface' \
	  'auto lo' \
	  'iface lo inet loopback' \
	  '' \
	  '# The primary network interface (virtio-net)' \
	  'auto /dev/vnet0' \
	  'iface /dev/vnet0 inet dhcp' \
	  > $(TMP_DIR)/vnet-overlay/etc/network/interfaces
	@printf '%s\n' '#!/bin/sh' 'pkill -f netdde 2>/dev/null || true' > $(TMP_DIR)/vnet-overlay/etc/rc.local
	@chmod 755 $(TMP_DIR)/vnet-overlay/etc/rc.local
	@printf '%s\n' '#!/bin/sh' 'exit 0' > $(TMP_DIR)/vnet-overlay/hurd/netdde
	@chmod 755 $(TMP_DIR)/vnet-overlay/hurd/netdde
	SSH_PORT="$(SSH_PORT)" $(MAKE) stage STAGE=kernel \
		VARIANT="$(abspath $(VNET_IMG))" \
		STAGE_INPUT="$(abspath $(TEST_IMG))" \
		CUSTOM_OVERLAY="$(abspath $(TMP_DIR)/vnet-overlay)"

# Boot the virtio-net-only image and verify end-to-end connectivity.
virtio-net-connectivity-test: virtio-net-image
	$(MKDIR_P) $(TMP_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		BASE_IMG="$(abspath $(VNET_IMG))" \
		bash scripts/virtio_net_connectivity_test.sh

# Build a guest image carrying the hurdkit-branch gnumach (CUSTOM_KERNEL)
# and the static storeio from the fix-pfinet branch (CUSTOM_OVERLAY).  The
# storeio is staged as /hurd/storeio-fixed, never over /hurd/storeio, so the
# benchmark can exercise it while Debian's storeio keeps serving system
# nodes.  The static binary includes both the device fallback fix and the
# parted-backed "part" store class required by the partition nodes fsck opens
# at boot.
virtio-bench-image: $(IMG_DIR)/hurd.bench.qcow2

$(IMG_DIR)/hurd.bench.qcow2: $(TEST_IMG) scripts/provision_stage.sh scripts/provision_guest.py $(BUILD)/hurd/storeio/storeio.static $(VIRTIO_9P_BIN) 3p/9pfs/9pfs $(BUILD)/gnumach-kernel/gnumach $(BUILD)/hurd-servers/.stamp
	rm -rf $(TMP_DIR)/bench-overlay
	$(MKDIR_P) $(TMP_DIR)/bench-overlay/hurd $(TMP_DIR)/bench-overlay/etc/network
	cp $(BUILD)/hurd/storeio/storeio.static $(TMP_DIR)/bench-overlay/hurd/storeio-fixed
	chmod 755 $(TMP_DIR)/bench-overlay/hurd/storeio-fixed
	# Stage the freshly built pfinet (provenance trap: otherwise the bench
	# guest runs the packages image's Debian pfinet; see virtio-net-image).
	cp $(BUILD)/hurd-servers/pfinet/pfinet $(TMP_DIR)/bench-overlay/hurd/pfinet
	chmod 755 $(TMP_DIR)/bench-overlay/hurd/pfinet
	cp $(VIRTIO_9P_BIN) $(TMP_DIR)/bench-overlay/hurd/virtio-9p
	chmod 755 $(TMP_DIR)/bench-overlay/hurd/virtio-9p
	cp 3p/9pfs/9pfs $(TMP_DIR)/bench-overlay/hurd/9pfs
	chmod 755 $(TMP_DIR)/bench-overlay/hurd/9pfs
	# The e1000 leg boots this image with an e1000 NIC (no virtio-net
	# device), so the guest must bring up /dev/eth0 via DHCP.  The packages
	# image ships a vnet0-only interfaces file; overwrite it here.
	printf '%s\n' \
	  '# Primary interface for e1000 (bench e1000 leg).' \
	  'auto /dev/eth0' \
	  'iface /dev/eth0 inet dhcp' \
	  > $(TMP_DIR)/bench-overlay/etc/network/interfaces
	chmod 644 $(TMP_DIR)/bench-overlay/etc/network/interfaces
	SSH_PORT="$(SSH_PORT)" $(MAKE) stage STAGE=kernel \
		VARIANT="$(abspath $@)" \
		STAGE_INPUT="$(abspath $(TEST_IMG))" \
		CUSTOM_KERNEL="$(abspath $(BUILD)/gnumach-kernel/gnumach)" \
		CUSTOM_OVERLAY="$(abspath $(TMP_DIR)/bench-overlay)"

# Build a guest image whose only NIC is virtio-net (stages the driver and an
# `auto /dev/vnet0` interfaces entry via CUSTOM_OVERLAY), so SSH rides on the
# driver under test.  Used by the net-vnet leg of `make virtio-bench MODE=net`.
virtio-bench-vnet-image: $(IMG_DIR)/hurd.bench-vnet.qcow2

$(IMG_DIR)/hurd.bench-vnet.qcow2: $(TEST_IMG) scripts/provision_stage.sh scripts/provision_guest.py $(VIRTIO_NET_BIN) $(BUILD)/gnumach-kernel/gnumach $(BUILD)/hurd-servers/.stamp
	rm -rf $(TMP_DIR)/bench-vnet-overlay
	$(MKDIR_P) $(TMP_DIR)/bench-vnet-overlay/hurd $(TMP_DIR)/bench-vnet-overlay/etc/network
	cp $(VIRTIO_NET_BIN) $(TMP_DIR)/bench-vnet-overlay/hurd/virtio-net
	chmod 755 $(TMP_DIR)/bench-vnet-overlay/hurd/virtio-net
	# Stage the freshly built pfinet (provenance trap: see virtio-net-image).
	cp $(BUILD)/hurd-servers/pfinet/pfinet $(TMP_DIR)/bench-vnet-overlay/hurd/pfinet
	chmod 755 $(TMP_DIR)/bench-vnet-overlay/hurd/pfinet
	printf '%s\n' \
	  '# This file describes the network interfaces available on your system' \
	  '# and how to activate them. For more information, see interfaces(5).' \
	  '' \
	  '# The loopback network interface' \
	  'auto lo' \
	  'iface lo inet loopback' \
	  '' \
	  '# The primary network interface (virtio-net)' \
	  'auto /dev/vnet0' \
	  'iface /dev/vnet0 inet dhcp' \
	  > $(TMP_DIR)/bench-vnet-overlay/etc/network/interfaces
	@printf '%s\n' '#!/bin/sh' 'pkill -f netdde 2>/dev/null || true' > $(TMP_DIR)/bench-vnet-overlay/etc/rc.local
	@chmod 755 $(TMP_DIR)/bench-vnet-overlay/etc/rc.local
	@printf '%s\n' '#!/bin/sh' 'exit 0' > $(TMP_DIR)/bench-vnet-overlay/hurd/netdde
	@chmod 755 $(TMP_DIR)/bench-vnet-overlay/hurd/netdde
	SSH_PORT="$(SSH_PORT)" $(MAKE) stage STAGE=kernel \
		VARIANT="$(abspath $@)" \
		STAGE_INPUT="$(abspath $(TEST_IMG))" \
		CUSTOM_KERNEL="$(abspath $(BUILD)/gnumach-kernel/gnumach)" \
		CUSTOM_OVERLAY="$(abspath $(TMP_DIR)/bench-vnet-overlay)"

# libpciaccess source edits invalidate the installed prefix copy once;
# the toolchain target writes the source fingerprint, and the touch keeps
# this file's timestamp as the consumer rebuild trigger.
.PHONY: force-libpciaccess
force-libpciaccess:
$(LIBPCIACCESS_FP_FILE): $(LIBPCIACCESS_SOURCES) toolchain/Makefile toolchain/pins.mk \
		$(if $(filter 1,$(FORCE_LIBPCIACCESS)),force-libpciaccess)
	$(MAKE) -C toolchain libpciaccess $(TOOLCHAIN_VIRTIO_MSIX_ARG) FORCE_LIBPCIACCESS=$(FORCE_LIBPCIACCESS)
	touch $@

# Build the cross-compiled artifacts when they are missing or older than
# their sources, without forcing a full rebuild of the phony toolchain
# targets on every make run.
$(BUILD)/hurd/storeio/storeio.static: $(HURD_SOURCES) toolchain/Makefile toolchain/pins.mk
	$(MAKE) -C toolchain storeio CFLAGS="$(CFLAGS)" $(TOOLCHAIN_OVERLAY_ARG)

$(VIRTIO_9P_BIN): $(LIBPCIACCESS_FP_FILE)
	$(MAKE) -C toolchain virtio-9p $(TOOLCHAIN_VIRTIO_ARGS)

3p/9pfs/9pfs: $(NINEPFS_SOURCES)
	$(MAKE) -C toolchain 9pfs CFLAGS="$(CFLAGS)" $(TOOLCHAIN_OVERLAY_ARG)

# Track the gnumach source tree so edits trigger a rebuild (the build copies
# the tree, so a plain directory mtime is not enough).
GNUMACH_SOURCES := $(shell find $(GNUMACH_DIR) -type f -not -path '*/.git/*' 2>/dev/null)
$(BUILD)/gnumach-kernel/gnumach: $(GNUMACH_SOURCES)
	$(MAKE) -C toolchain gnumach-kernel GNUMACH_NCPUS=$(GNUMACH_NCPUS) GNUMACH_TICKLESS=$(GNUMACH_TICKLESS) GNUMACH_DEVICE_DRIVERS=$(GNUMACH_DEVICE_DRIVERS) CFLAGS="$(CFLAGS)" $(TOOLCHAIN_OVERLAY_ARG)

$(VIRTIO_NET_BIN): $(LIBPCIACCESS_FP_FILE)
	$(MAKE) -C toolchain virtio-net $(TOOLCHAIN_VIRTIO_NET_ARGS)

$(VIRTIO_BLK_STATIC): $(LIBPCIACCESS_FP_FILE)
	$(MAKE) -C toolchain virtio-blk-static $(TOOLCHAIN_VIRTIO_ARGS)

$(VIRTIO_BALLOON_BIN): $(LIBPCIACCESS_FP_FILE)
	$(MAKE) -C toolchain virtio-balloon $(TOOLCHAIN_VIRTIO_ARGS)

$(VIRTIO_BLK_BIN) $(VIRTIO_BLK_CLIENT_BIN): $(LIBPCIACCESS_FP_FILE)
	$(MAKE) -C toolchain virtio-blk $(TOOLCHAIN_VIRTIO_ARGS)

$(VIRTIO_NET_CLIENT_BIN): $(LIBPCIACCESS_FP_FILE)
	$(MAKE) -C toolchain virtio-net $(TOOLCHAIN_VIRTIO_NET_ARGS)

# Build the vm image: hurd.vm.qcow2 layered on hurd.packages.qcow2, shipping
# the tickless gnumach kernel, hurd servers/translators, all four virtio
# drivers and the 9pfs translator.
# CFLAGS must reach the toolchain through the environment: as a command-line
# variable it would override the Makeconf's "CFLAGS += ... $($*-CFLAGS)" in
# the recursive builds, and the per-target flags (e.g. pflocal's
# fsServer-CFLAGS) would be lost.
$(BUILD)/hurd-servers/.stamp: $(HURD_SOURCES) $(LIBPCIACCESS_FP_FILE) toolchain/Makefile toolchain/pins.mk toolchain/prefix_skew.py
	CFLAGS="$(CFLAGS)" $(MAKE) -C toolchain hurd-servers HURD_SERVERS_SUBDIRS="$(HURD_SERVERS_SUBDIRS)" $(TOOLCHAIN_OVERLAY_ARG)
	touch $@

hurd-vm-image: $(HURD_VM_IMG)

# Hurdkit-built libraries the dynamic MSI-X virtio drivers bind at
# runtime.  The packages image's versions predate the MSI-X symbols
# (pci_device_get_msix_info, irqhelp_install_msix_handler,
# device_intr_alloc_msi/release_msi), and lazy PLT resolution of a
# missing symbol wedges the caller instead of erroring, so MSI-X
# images ship the hurdkit builds.  libpciaccess/libirqhelp come from
# the per-checkout shadow MSI_PREFIX (never the shared PREFIX, so
# checkouts cannot contaminate each other); libmachuser stays shared
# (generated MIG stubs, additive weak symbols).  The default INTx
# image ships none of these: its drivers must run against the guest's
# pre-MSI-X system libraries, and the shadow libirqhelp's undefined
# MSI references would wedge them.  Soname globs (not exact versions)
# because the version tail changes with upstream releases; the bare
# .so symlink is skipped (only *.so.<digit>* real files ship).
ifeq ($(VIRTIO_MSIX),1)
SHIPPED_LIB_DIRS := libpciaccess.so.0=$(MSI_PREFIX)/lib libirqhelp.so.0=$(MSI_PREFIX)/lib libmachuser.so.1=$(PREFIX)/lib
else
SHIPPED_LIB_DIRS :=
endif
# Image prerequisites derived from SHIPPED_LIB_DIRS so the prereq list
# cannot drift from the copy loop below.
SHIPPED_LIB_PREREQS := $(foreach pair,$(SHIPPED_LIB_DIRS),$(wildcard $(subst =,/lib/,$(pair))*))

# glibc shared libraries matching the cross-built toolchain (glibc 2.44).
# The packages image's glibc is the same upstream release, but shipping
# our build keeps libc/libpthread in sync with our static servers and
# exercises the hurdkit glibc patches in dynamic binaries.  The dynamic
# loader is deliberately NOT shipped: the cross-built ld-x86-64.so.1 has
# the host prefix baked in as its default library search path.
GLIBC_SHIPPED_LIBS := \
	libc.so.0.3 \
	libc_malloc_debug.so.0 \
	libpthread.so.0.3 \
	libhurduser.so.0.3 \
	libmachuser.so.1 \
	libm.so.6 \
	libdl.so.2 \
	librt.so.1 \
	libanl.so.1 \
	libresolv.so.2 \
	libBrokenLocale.so.1
GLIBC_SHIPPED_PREREQS := $(addprefix $(PREFIX)/lib/,$(GLIBC_SHIPPED_LIBS))

# clean-shared (and clean-artifacts) removes these installed libraries while
# the image targets still list them as prerequisites.  Reinstall the whole
# ordered glibc stage in one go instead of failing with "No rule to make
# target" when the image build runs first.
$(GLIBC_SHIPPED_PREREQS) &:
	$(MAKE) -C toolchain glibc

glibc-libs-clean:
	$(RM) $(GLIBC_SHIPPED_PREREQS)

glibc-clean: ; $(RM) -r $(BUILD)/glibc

$(HURD_VM_IMG): $(TEST_IMG) scripts/provision_stage.sh scripts/provision_guest.py \
        $(BUILD)/gnumach-kernel/gnumach $(BUILD)/hurd-servers/.stamp \
        $(BUILD)/hurd-servers/libpipe/libpipe.so.0.3 \
        $(VIRTIO_BALLOON_BIN) $(VIRTIO_BLK_STATIC) \
        $(VIRTIO_NET_BIN) $(VIRTIO_9P_BIN) \
        $(BUILD)/hurd/storeio/storeio.static \
        3p/9pfs/9pfs cfg/grub.cfg cfg/grub.d/09_hurdkit cfg/network/interfaces cfg/motd \
        $(HURD_SOURCES) Makefile \
        $(SHIPPED_LIB_PREREQS) $(GLIBC_SHIPPED_PREREQS)
	rm -rf $(HURD_OVERLAY_DIR)
	$(MKDIR_P) $(HURD_OVERLAY_DIR)/hurd
	# Hurd servers/translators from the out-of-tree build tree.
	# Prefer <target>.static when it exists (matches storeio.static).
	# exec is the exception: cfg/grub.cfg starts it as
	# "module /lib/ld-x86-64.so.1 exec /hurd/exec", so the dynamic loader
	# loads it, and ld.so cannot load a static binary.  Ship the freshly
	# built dynamic exec (not Debian's, which crashes Go binaries at exec
	# time by handing them a stack pointer one past the mapped stack
	# region), but never exec.static.
	for s in $(HURD_SERVERS_SUBDIRS); do \
	    if [ "$$s" = storeio ]; then continue; fi; \
	    if [ "$$s" = exec ]; then \
	        cp $(BUILD)/hurd-servers/exec/exec "$(HURD_OVERLAY_DIR)/hurd/exec" || exit 1; \
	        chmod 755 "$(HURD_OVERLAY_DIR)/hurd/exec" || exit 1; \
	        continue; \
	    fi; \
	    b=$(BUILD)/hurd-servers/$$s/$$s; \
	    if [ -f "$$b.static" ]; then \
	        cp "$$b.static" "$(HURD_OVERLAY_DIR)/hurd/$$s" || exit 1; \
	    else \
	        test -f "$$b" || { echo "missing: $$b" >&2; exit 1; }; \
	        cp "$$b" "$(HURD_OVERLAY_DIR)/hurd/$$s" || exit 1; \
	    fi; \
	    chmod 755 "$(HURD_OVERLAY_DIR)/hurd/$$s" || exit 1; \
	done
	# The static storeio embeds the patched libstore, the partition store
	# class and every selectable store class (zero for /dev/zero, ...).
	# Replacing Debian's dynamic storeio alone would bind the image's
	# unpatched libstore and lose the device fallback fix.
	cp $(BUILD)/hurd/storeio/storeio.static $(HURD_OVERLAY_DIR)/hurd/storeio
	chmod 755 $(HURD_OVERLAY_DIR)/hurd/storeio
	# ext2fs.static is published under its own name so the guest can start
	# it directly as /hurd/ext2fs.static (the overlay loop already installs
	# it as /hurd/ext2fs).
	cp $(BUILD)/hurd-servers/ext2fs/ext2fs.static $(HURD_OVERLAY_DIR)/hurd/ext2fs.static
	chmod 755 $(HURD_OVERLAY_DIR)/hurd/ext2fs.static
	# GRUB boots pci-arbiter directly as a multiboot module from
	# /hurd/pci-arbiter.static, so publish the rebuilt static binary under
	# that name too (the overlay loop installs the same file as
	# /hurd/pci-arbiter).
	cp $(BUILD)/hurd-servers/pci-arbiter/pci-arbiter.static $(HURD_OVERLAY_DIR)/hurd/pci-arbiter.static
	chmod 755 $(HURD_OVERLAY_DIR)/hurd/pci-arbiter.static
	# libpipe.so.0.3: pflocal (and fifo) shipped dynamic above bind the
	# system libpipe.  The hurdkit libpipe changed struct pq/packet
	# layout (cached readable totals, packet back-pointer), so the new
	# pflocal MUST NOT run against Debian's libpipe: the header inlines
	# (pipe_readable, pq_tail, packet_fit) would read/write wrong
	# offsets.  Ship the matching hurdkit libpipe.  Only the /usr/lib
	# copy: in the guest /lib -> usr/lib (symlink), and an overlay entry
	# for lib/ itself fails tar extraction over the symlink.
	$(MKDIR_P) $(HURD_OVERLAY_DIR)/usr/lib/x86_64-gnu
	cp $(BUILD)/hurd-servers/libpipe/libpipe.so.0.3 $(HURD_OVERLAY_DIR)/usr/lib/x86_64-gnu/libpipe.so.0.3 || exit 1; \
	chmod 755 $(HURD_OVERLAY_DIR)/usr/lib/x86_64-gnu/libpipe.so.0.3
	# glibc shared libraries from the matched 2.44 cross build.
	for _lib in $(GLIBC_SHIPPED_LIBS); do \
	    cp $(PREFIX)/lib/$$_lib $(HURD_OVERLAY_DIR)/usr/lib/x86_64-gnu/$$_lib || exit 1; \
	    chmod 755 $(HURD_OVERLAY_DIR)/usr/lib/x86_64-gnu/$$_lib; \
	done
	# Ship the hurdkit builds in SHIPPED_LIB_DIRS (see its definition):
	# the packages image's versions predate the MSI-X symbols, and
	# lazy PLT resolution wedges the driver on a missing symbol.
	# virtio-blk.static already links libpciaccess statically.
	for _pair in $(SHIPPED_LIB_DIRS); do \
	    _soname=$${_pair%%=*}; _libdir=$${_pair#*=}; \
	    _found=; \
	    for _src in $$_libdir/$$_soname*; do \
	        [ -f "$$_src" ] || continue; _lib=$$(basename $$_src); \
	        case "$$_lib" in *.so.[0-9]*) cp $$_src $(HURD_OVERLAY_DIR)/usr/lib/x86_64-gnu/$$_lib || exit 1; \
	            chmod 755 $(HURD_OVERLAY_DIR)/usr/lib/x86_64-gnu/$$_lib; _found=1 ;; esac; \
	    done; \
	    test -n "$$_found" || { echo "missing: $$_soname versioned library in $$_libdir" >&2; exit 1; }; \
	done
	# Virtio drivers and 9pfs translator.
	cp $(VIRTIO_BALLOON_BIN) $(HURD_OVERLAY_DIR)/hurd/virtio-balloon
	cp $(VIRTIO_BLK_STATIC) $(HURD_OVERLAY_DIR)/hurd/virtio-blk.static
	cp $(VIRTIO_NET_BIN) $(HURD_OVERLAY_DIR)/hurd/virtio-net
	cp $(VIRTIO_9P_BIN)      $(HURD_OVERLAY_DIR)/hurd/virtio-9p
	cp 3p/9pfs/9pfs                 $(HURD_OVERLAY_DIR)/hurd/9pfs
	chmod 755 $(HURD_OVERLAY_DIR)/hurd/virtio-balloon \
	    $(HURD_OVERLAY_DIR)/hurd/virtio-blk.static \
	    $(HURD_OVERLAY_DIR)/hurd/virtio-net \
	    $(HURD_OVERLAY_DIR)/hurd/virtio-9p \
	    $(HURD_OVERLAY_DIR)/hurd/9pfs
	# The guest may boot either virtio-blk root + virtio-net (MODE=virtio)
	# or rumpdisk root + e1000 (MODE=rumpdisk).  Publish both network
	# interfaces so pfinet can bring up whichever one QEMU actually
	# exposes:
	#
	#   - /dev/vnet0 is served by /hurd/virtio-net --serve (published by
	#     stage_kernel via settrans -cp, scripts/provision_guest.py:777-783).
	#     QEMU exposes virtio-net-pci in scripts/hurd_vm.sh:boot_virtio
	#     (addr=0x6).  Works in MODE=virtio.
	#   - /dev/eth0 is served by devnode -M /dev/net eth0
	#     (/tmp/mnt-vm/usr/sbin/MAKEDEV:264) and backed by gnumach's
	#     device master via netdde or a kernel e1000 driver.  QEMU exposes
	#     e1000 in scripts/hurd_vm.sh:boot_rumpdisk.  Works in
	#     MODE=rumpdisk.  Fails benignly in MODE=virtio (no kernel eth0),
	#     just like the pre-existing "virtio-blk: open eth0: unknown
	#     device" noise; pfinet continues and login still works.
	#
	# QEMU exposes exactly one NIC at a time, so only the matching
	# interface comes up.  netdde is not started at boot in this image, so
	# there is no netdde/virtio-net conflict here (netdde is only measured
	# by the harness, not required).
	$(MKDIR_P) $(HURD_OVERLAY_DIR)/etc/network
	cp cfg/network/interfaces $(HURD_OVERLAY_DIR)/etc/network/interfaces
	chmod 644 $(HURD_OVERLAY_DIR)/etc/network/interfaces
	cp cfg/motd $(HURD_OVERLAY_DIR)/etc/motd
	chmod 644 $(HURD_OVERLAY_DIR)/etc/motd
	# GRUB configuration for the guest boot path.
	$(MKDIR_P) $(HURD_OVERLAY_DIR)/boot/grub
	gzip -c $(BUILD)/gnumach-kernel/gnumach > $(HURD_OVERLAY_DIR)/boot/gnumach-1.8-hurdkit.gz; \
	chmod 644 $(HURD_OVERLAY_DIR)/boot/gnumach-1.8-hurdkit.gz || exit 1
	cp cfg/grub.cfg $(HURD_OVERLAY_DIR)/boot/grub/grub.cfg || exit 1
	chmod 644 $(HURD_OVERLAY_DIR)/boot/grub/grub.cfg || exit 1
	# apt's upgrade of a GNU Mach package runs update-grub, which writes
	# grub.cfg anew: /etc/grub.d/09_hurdkit puts the virtio entry back, from
	# the copy of cfg/grub.cfg kept here.  The last command fails the build if
	# the script no longer finds that entry.
	$(MKDIR_P) $(HURD_OVERLAY_DIR)/etc/grub.d $(HURD_OVERLAY_DIR)/usr/share/hurdkit
	cp cfg/grub.cfg $(HURD_OVERLAY_DIR)/usr/share/hurdkit/grub.cfg
	chmod 644 $(HURD_OVERLAY_DIR)/usr/share/hurdkit/grub.cfg
	cp cfg/grub.d/09_hurdkit $(HURD_OVERLAY_DIR)/etc/grub.d/09_hurdkit
	chmod 755 $(HURD_OVERLAY_DIR)/etc/grub.d/09_hurdkit
	HURDKIT_GRUB_CFG=$(HURD_OVERLAY_DIR)/usr/share/hurdkit/grub.cfg \
	    sh $(HURD_OVERLAY_DIR)/etc/grub.d/09_hurdkit | grep -q '/hurd/virtio-blk.static'
	SSH_PORT="$(SSH_PORT)" $(MAKE) stage STAGE=kernel \
		VARIANT="$(abspath $@)" \
		STAGE_INPUT="$(abspath $(TEST_IMG))" \
		CUSTOM_OVERLAY="$(abspath $(HURD_OVERLAY_DIR))"
	bash scripts/fsck_qcow2.sh --check "$@"

# Master a distributable release image from the VM image (hurd.vm.qcow2
# by default, or RELEASE_IMG): convert it to raw, scrub SSH host keys,
# authorized_keys and machine ids from the copy (the source image is
# never modified), zerofree every ext partition and xz-compress the
# result. The released image regenerates its SSH host keys on first
# boot (patched into /etc/init.d/ssh). Override the output with
# RELEASE_OUT, e.g.:
#   make release-image RELEASE_OUT=img/hurdkit-release-1.0.qcow2.xz
# RELEASE_IMG is used as-is, not rebuilt: build it first with
# "make hurd-vm-image" (or any provisioned image) when needed.
RELEASE_IMG ?= $(HURD_VM_IMG)
RELEASE_OUT ?= $(IMG_DIR)/hurdkit-release.qcow2.xz
release-image: scripts/release_image.sh scripts/partition.sh
	@$(MKDIR_P) $(IMG_DIR)
	@$(LOCK) $(LOCK_FILE) bash scripts/release_image.sh $(abspath $(RELEASE_IMG)) $(abspath $(RELEASE_OUT)) $(VERSION)

# Build the SMP kernel image (-smp 2): gnumach with GNUMACH_NCPUS=2 staged
# into hurd.kernel.smp.qcow2 on top of the packages image.  Run this before
# `make run-smp-tests`.
smp-image: smp-kernel
	$(MKDIR_P) $(TMP_DIR)
	SSH_PORT="$(SSH_PORT)" $(MAKE) stage STAGE=kernel \
		VARIANT="$(abspath $(IMG_DIR)/hurd.kernel.smp.qcow2)" \
		STAGE_INPUT="$(abspath $(TEST_IMG))" \
		CUSTOM_KERNEL="$(abspath $(BUILD)/gnumach-kernel/gnumach)"

# Build the UP kernel image (-smp 1): gnumach with GNUMACH_NCPUS=1 staged
# into hurd.kernel.up.qcow2 on top of the packages image.  Run this before
# `make run-up-tests`.
up-image: up-kernel
	$(MKDIR_P) $(TMP_DIR)
	SSH_PORT="$(SSH_PORT)" $(MAKE) stage STAGE=kernel \
		VARIANT="$(abspath $(IMG_DIR)/hurd.kernel.up.qcow2)" \
		STAGE_INPUT="$(abspath $(TEST_IMG))" \
		CUSTOM_KERNEL="$(abspath $(BUILD)/gnumach-kernel/gnumach)"

# Boot the staged SMP kernel image (-smp 2) and run the SMP test matrix:
# the `smp` userland command plus the in-guest pset stress binary.  The
# SMP image is expected to already exist (built via `make smp-kernel
# GNUMACH_NCPUS=2` + `make stage STAGE=kernel VARIANT=... CUSTOM_KERNEL=...`).
# Pass SMP_IMG=... to boot a different image.
run-smp-tests:
	@if [ ! -f "$(IMG_DIR)/hurd.kernel.smp.qcow2" ]; then \
		echo "run-smp-tests: missing $(IMG_DIR)/hurd.kernel.smp.qcow2" >&2; \
		echo "  build it with: make smp-image" >&2; exit 1; \
	fi
	$(MKDIR_P) $(TMP_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		GDB="$(GDB)" SMP_IMG="$(abspath $(IMG_DIR)/hurd.kernel.smp.qcow2)" \
		SMP_CPU_COUNT="$(SMP_CPU_COUNT)" \
		bash scripts/run_smp_tests.sh

# Boot the guest and run the virtio benchmark matrix (block, filesystem, 9pfs,
# network).  See scripts/virtio_bench.sh and stuff/benchmark_plan.md.
# Boots hurd.bench.qcow2 (hurdkit gnumach + fixed storeio via CUSTOM_OVERLAY).
virtio-bench: $(IMG_DIR)/hurd.bench.qcow2 $(IMG_DIR)/hurd.bench-vnet.qcow2 $(VIRTIO_BLK_BIN) $(VIRTIO_NET_BIN)
	$(MKDIR_P) $(TMP_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		GDB="$(GDB)" MODE="$(MODE)" BENCH_RUNS="$(BENCH_RUNS)" \
		BENCH_JSON="$(BENCH_JSON)" RAM_MB="2048" \
		BASE_IMG="$(abspath $(IMG_DIR)/hurd.bench.qcow2)" \
		VIRTIO_DIR="$(VIRTIO_DIR)" VIRTIO_NET_DIR="$(VIRTIO_NET_DIR)" \
		VIRTIO_9P_BIN="$(VIRTIO_9P_BIN)" \
		VIRTIO_BLK_BIN="$(VIRTIO_BLK_BIN)" \
		VBLK_CLIENT_BIN="$(VIRTIO_BLK_CLIENT_BIN)" \
		VIRTIO_NET_BIN="$(VIRTIO_NET_BIN)" \
		VIRTIO_NET_CLIENT_BIN="$(VIRTIO_NET_CLIENT_BIN)" \
		NINEPFS_BIN="$(REPO_ROOT)/3p/9pfs/9pfs" \
		bash scripts/virtio_bench.sh

run-up-tests:
	@if [ ! -f "$(IMG_DIR)/hurd.kernel.up.qcow2" ]; then \
		echo "run-up-tests: missing $(IMG_DIR)/hurd.kernel.up.qcow2" >&2; \
		echo "  build it with: make up-image" >&2; exit 1; \
	fi
	$(MKDIR_P) $(TMP_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		GDB="$(GDB)" SMP_IMG="$(abspath $(IMG_DIR)/hurd.kernel.up.qcow2)" \
		SMP_CPU_COUNT="$(UP_CPU_COUNT)" \
		SMP_UP=1 \
		bash scripts/run_smp_tests.sh
verify-vm: fetch-3p    ; $(MAKE) -C toolchain verify-vm $(TOOLCHAIN_OVERLAY_ARG)

# Boot the staged SMP kernel image and pause the whole guest from the host
# (SIGSTOP/SIGCONT of its QEMU) while tests/hurd/clock-pause.c reads the
# clocks in it (see scripts/clock_pause_test.sh).  CLOCK_IMG and CLOCK_CPUS
# boot another kernel image, e.g. the UP one with 1 vCPU.
clock-pause-test:
	$(MKDIR_P) $(TMP_DIR)
	SSH_HOST="$(SSH_HOST)" SSH_PORT="$(SSH_PORT)" REUSE="$(REUSE)" \
		bash scripts/clock_pause_test.sh

# Print resolved configuration values useful for debugging.
print-config:
	@echo "BUILD=$(BUILD)"
	@echo "VIRTIO_DIR=$(VIRTIO_DIR)"
	@echo "VIRTIO_NET_DIR=$(VIRTIO_NET_DIR)"
	@echo "IMG_DIR=$(IMG_DIR)"
	@echo "TEST_IMG=$(TEST_IMG)"
	@echo "SSH_PORT=$(SSH_PORT)"

# Remove temporary overlay images
clean:
	$(RM) $(TMP_DIR)/*.qcow2
	$(RM) $(IMG_DIR)/.provision.*.qcow2
	$(RM) $(IMG_DIR)/.repair.*.raw
	$(RM) $(IMG_DIR)/.repaired.*.qcow2
	$(RM) $(IMG_DIR)/hurd.work.img
	$(RM) $(IMG_DIR)/hurd.work.img.qcow2

# Remove all generated images but keep the downloaded tarball
clean-images:
	$(RM) $(IMG_DIR)/*.qcow2 $(IMG_DIR)/*.img $(IMG_DIR)/*.fp $(IMG_DIR)/.extracted
	$(RM) -r $(TMP_DIR)

# Touch the staged chain images (base, accounts, packages) so that editing
# a prerequisite script (e.g. scripts/partition.sh) does not cascade into a
# full base rebuild. Only use this when you are sure the edited script does
# not change image contents; it suppresses make's "prerequisite is newer"
# check by making the images newer than the scripts.
no-rebuild-touch:
	@touch $(BASE_IMG) $(IMG_DIR)/hurd.accounts.qcow2 $(IMG_DIR)/hurd.packages.qcow2 2>/dev/null || true

# Rebuild the default image pipeline from scratch
rebuild: clean-images all

# Remove all downloaded/generated files, including the per-checkout
# out-of-tree build tree.
distclean:
	$(RM) -r $(IMG_DIR) $(BUILD)

# Installed libraries in the shared cross prefix built by the image-facing
# stages: Hurd, glibc, libpciaccess, parted/uuid, gpg-error/gcrypt.  The
# stages skip on installed-artifact existence, so clearing these forces a
# rebuild; compilers, mig, headers, the GCC runtime and binutils stay in
# place.  Every entry must be reinstalled by `make toolchain` (keep in
# sync with the stages in toolchain/Makefile).  PREFIX is shared between
# checkouts, so this rule touches no per-checkout tree and should be run
# only when no other checkout is building (a separate rule so a workbranch
# can clear only these installs).  The per-checkout MSI_PREFIX shadow
# installs are cleaned by clean-artifacts.  Rebuild the shared prefix with
# "make toolchain" after this rule: the stages are order-dependent, so
# glibc must be reinstalled before libpciaccess and the Hurd libraries
# can relink.
HURD_PREFIX_LIBS := \
	libbpf libcons libdiskfs libfshelp libftpconn libhurdbugaddr \
	libhurd-slab libihash libiohelp libirqhelp libmachdev \
	libnetfs libpager libpipe libports libps libshouldbeinlibc \
	libstore libtrivfs
EXTRA_PREFIX_LIBS := \
	libparted libparted-fs-resize libuuid libpciaccess \
	libgpg-error libgcrypt
GLIBC_PREFIX_LIBS := \
	libc libc_malloc_debug libm libmvec libpthread libdl librt \
	libresolv libanl libutil libBrokenLocale libhurduser libmachuser
GLIBC_PREFIX_PROGRAMS := \
	bin/gencat bin/getconf bin/getent bin/iconv bin/ldd bin/ld.so \
	bin/locale bin/localedef bin/makedb bin/mtrace bin/pcprofiledump \
	bin/sotruss bin/sprof bin/tzselect bin/xtrace bin/zdump \
	sbin/iconvconfig sbin/nscd sbin/sln sbin/zic \
	libexec/pt_chown
GPGCRYPT_PREFIX_PROGRAMS := \
	bin/dumpsexp bin/gpg-error bin/gpgrt-config bin/hmac256 \
	bin/libgcrypt-config bin/mpicalc

clean-shared:
	@set -e; \
	libdir='$(PREFIX)/lib'; \
	for lib in $(HURD_PREFIX_LIBS) $(EXTRA_PREFIX_LIBS) $(GLIBC_PREFIX_LIBS); do \
	    rm -f "$$libdir/$$lib.a" "$$libdir/$${lib}_pic.a" \
	        "$$libdir/$$lib.so" "$$libdir/$$lib.so."* \
	        "$$libdir/$$lib.la"; \
	done; \
	rm -f "$$libdir"/libstore_*.a \
	    "$$libdir"/libstore_*.so* \
	    "$$libdir"/libm-*.a \
	    "$$libdir"/libnss_*.so* \
	    "$$libdir"/libpthread2.a "$$libdir"/libpthread_syms.a \
	    "$$libdir"/libg.a "$$libdir"/libmcheck.a \
	    "$$libdir"/libmemusage.so "$$libdir"/libpcprofile.so \
	    "$$libdir"/libcrt.a "$$libdir"/libcrt_nonshared.a \
	    "$$libdir"/ld-*.so.* "$$libdir"/ld.so \
	    "$$libdir"/crt0.o "$$libdir"/crt1.o "$$libdir"/crti.o \
	    "$$libdir"/crtn.o "$$libdir"/Scrt1.o "$$libdir"/Mcrt1.o \
	    "$$libdir"/gcrt0.o "$$libdir"/gcrt1.o \
	    "$$libdir"/grcrt0.o "$$libdir"/grcrt1.o \
	    "$$libdir"/rcrt0.o "$$libdir"/rcrt1.o \
	    "$$libdir"/libpciaccess.fp \
	    "$$libdir"/pkgconfig/pciaccess.pc \
	    "$$libdir"/pkgconfig/gpg-error.pc \
	    "$$libdir"/pkgconfig/libgcrypt.pc \
	    "$$libdir"/pkgconfig/lwip.pc; \
	rm -rf "$$libdir/gconv" "$$libdir/audit"; \
	for f in $(GLIBC_PREFIX_PROGRAMS) $(GPGCRYPT_PREFIX_PROGRAMS); do \
	    rm -f "$(PREFIX)/$$f"; \
	done; \
	rm -rf "$(PREFIX)/libexec/getconf"

# Clear all binaries and intermediate build artifacts inserted after the
# accounts image: gnumach, Hurd servers/libraries, glibc, virtio, 9pfs and
# their link-time libraries.  clean-shared is part of the aggregate because
# the toolchain stages skip on installed-artifact existence; it can also be
# run alone (see above).
clean-artifacts: gnumach-clean hurd-servers-clean virtio-clean glibc-clean clean-shared
	$(RM) -r $(BUILD)/msi-prefix $(MSI_PREFIX)


.PHONY: release-torrent
release-torrent:
	cd img/ && mktorrent -v \
	  -l 21 \
	  -a udp://tracker.opentrackr.org:1337/announce \
	  -a udp://open.stealth.si:80/announce \
	  -a udp://tracker.torrent.eu.org:451/announce \
	  -a udp://open.demonii.com:1337/announce \
	  -o hurdkit-`date +%s`.torrent \
	  hurdkit-release.qcow2.xz

