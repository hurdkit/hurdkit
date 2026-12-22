# Shared 3p source pins, imported by the top-level Makefile (image pipeline)
# and toolchain/Makefile (cross toolchain). Every 3p repo is listed once:
# its clone URL and its verified commit. Changing a pin here updates both
# Makefiles; there is no second place to forget.

# Clone URLs for the 3p checkouts (keyed by repo name, "repo:url").
3P_REPOS := \
	mig:https://github.com/hurdkit/mig.git \
	gnumach:https://github.com/hurdkit/gnumach.git \
	glibc:https://github.com/hurdkit/glibc.git \
	hurd:https://github.com/hurdkit/hurd.git \
	parted:https://git.savannah.gnu.org/git/parted.git \
	9pfs:https://github.com/hurdkit/9pfs.git \
	libpciaccess:https://gitlab.freedesktop.org/xorg/lib/libpciaccess.git \
	libgcrypt:https://github.com/gpg/libgcrypt.git \
	libgpg-error:https://github.com/gpg/libgpg-error.git

# Verified commits the toolchain builds against (keyed by repo name,
# "repo:sha"). Matches the 3P_PINS that used to live in toolchain/Makefile.
# mig, glibc, gnumach and hurd are pinned to branches instead of hashes
# ("repo:@branch"): each pin checkout tracks that branch, so an upstream push
# moves the build forward with it. glibc's hurdkit branch carries the local
# sigstate-lock recovery patches on top of the glibc-2.44 release.
# libpciaccess is pinned to a hash: its hurdkit branch (MSI-X capability
# parsing on top of the Hurd-backend compile fix) exists only locally and
# cannot be fetched from origin, so a branch pin would fail on a fresh clone.
3P_PINS := \
	mig:@hurdkit \
	glibc:@hurdkit \
	gnumach:@hurdkit \
	hurd:@hurdkit \
	parted:35909e6ae55fdfbde03c449a0ca170dda6bbbd3b \
	9pfs:@hurdkit \
	libpciaccess:e33aa5fd28f63b9842e36c1a8a954577eec042e3 \
	libgcrypt:089ff0edf61ba829714a568778087eeac5b0df82 \
	libgpg-error:39d7b85a7d69975f1dfec5a0add10b4d57dcfc9e

# Where to fetch a pinned commit when it is not reachable from origin.
3P_PIN_REMOTES := \
	libpciaccess:https://gitlab.freedesktop.org/xorg/lib/libpciaccess.git
