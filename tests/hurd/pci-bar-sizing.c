/* Sizing a base address register through pci-arbiter must not move the
   region under its driver.

   pci-bar-sizing [-t SECONDS] DISK [SCRATCH [KNOWN]]

   1. With the registers of the display: while one client sizes one, a second
      client and the config file see the address unchanged, the sizing client
      gets the size, and a client which goes away while sizing leaves nothing
      behind.
   2. While one client sizes the register window of the SATA controller over
      and over, four processes read DISK, which may be in use, and compare
      with what they read before.  A block which now reads as zeros is a
      failure; one which holds something else is listed, as a file system on
      DISK writes to it.  With SCRATCH, two more write patterns to it and
      compare what they read back; SCRATCH is a disk whose contents do not
      matter.  With KNOWN, four more read a disk which nothing writes, where
      any difference is a failure.  It is made beforehand: each 8 byte word
      of the first 4 KiB of each of its first 64 MiB holds its own byte
      offset, exclusive or 0x5a5a5a5a5a5a5a5a.

   The last line is "PCIBAR two-clients=... left-sizing=... load=...", and the
   exit status is zero only if all three passed.

   Without the change in pci-arbiter, part 1 fails, and part 2 takes the
   controller's registers away from under its driver many times.  A command
   which the driver starts just then is lost, but that is rare, and a run of
   part 2 may pass all the same.  Run it in a throwaway guest, as root.

   gcc -O2 -Wall -o pci-bar-sizing pci-bar-sizing.c -lpciaccess  */

#define _GNU_SOURCE
#include <errno.h>
#include <error.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <hurd.h>
#include <device/device.h>
#include <pciaccess.h>

#define READERS 4
#define WRITERS 2
#define BLOCKS 64
#define SPAN 256
#define BLOCK 4096
#define KNOWN_MASK 0x5a5a5a5a5a5a5a5aull
#define ROM_OFFSET 0x30

static double
now (void)
{
  struct timespec t;

  clock_gettime (CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
}

/* Find the first device whose class, shifted right by SHIFT, is CLASS.  */
static struct pci_device *
find_device (uint32_t class, int shift)
{
  struct pci_slot_match match =
    { PCI_MATCH_ANY, PCI_MATCH_ANY, PCI_MATCH_ANY, PCI_MATCH_ANY, 0 };
  struct pci_device_iterator *iter = pci_slot_match_iterator_create (&match);
  struct pci_device *dev;

  while ((dev = pci_device_next (iter)))
    if (dev->device_class >> shift == class)
      break;
  pci_iterator_destroy (iter);

  if (!dev)
    error (2, 0, "no device of class %#x", class);
  errno = pci_device_probe (dev);
  if (errno)
    error (2, errno, "probing the device of class %#x", class);
  return dev;
}

static uint32_t
get (struct pci_device *dev, int off)
{
  uint32_t v;
  int err = pci_device_cfg_read_u32 (dev, &v, off);

  if (err)
    error (2, err, "reading configuration register %#x", off);
  return v;
}

static void
put (struct pci_device *dev, int off, uint32_t v)
{
  int err = pci_device_cfg_write_u32 (dev, v, off);

  if (err)
    error (2, err, "writing configuration register %#x", off);
}

/* The size a mask read back after writing all ones stands for.  */
static uint64_t
mask_size (uint32_t mask, int rom)
{
  uint32_t bits;

  if (!mask)
    return 0;
  if (rom)
    bits = mask & 0xfffff800;
  else if (mask & 1)
    {
      bits = mask & ~3u;
      if (!(bits & 0xffff0000))
	bits |= 0xffff0000;
    }
  else
    bits = mask & ~0xfu;
  return (uint32_t) (~bits + 1);
}

/* Open the config file of DEV at the arbiter which serves the "pci" device,
   as its own open.  */
static int
open_config (struct pci_device *dev)
{
  mach_port_t master, pci;
  file_t root, file;
  char name[64];
  error_t err;

  err = get_privileged_ports (NULL, &master);
  if (err)
    error (2, err, "device master (run me as root)");
  err = device_open (master, D_READ, "pci", &pci);
  if (err)
    error (2, err, "opening the pci device");
  root = file_name_lookup_under (pci, ".", O_DIRECTORY | O_RDONLY, 0);
  if (root == MACH_PORT_NULL)
    error (2, errno, "arbiter root");
  snprintf (name, sizeof name, "%04x/%02x/%02x/%u/config", dev->domain,
	    dev->bus, dev->dev, dev->func);
  file = file_name_lookup_under (root, name, O_RDONLY, 0);
  if (file == MACH_PORT_NULL)
    error (2, errno, "%s", name);
  return openport (file, O_RDONLY);
}

static uint32_t
file_get (int fd, int off)
{
  uint32_t v;

  if (pread (fd, &v, 4, off) != 4)
    error (2, errno, "reading the config file");
  return v;
}

/* A child which reads registers of the display through its own open, told
   which by its parent.  */
static void
second_client (int from, int to)
{
  struct pci_device *dev = NULL;
  int off;

  while (read (from, &off, sizeof off) == sizeof off)
    {
      uint32_t v;

      if (!dev)
	{
	  pci_system_init ();
	  dev = find_device (0x03, 16);
	}
      v = get (dev, off);
      if (write (to, &v, sizeof v) != sizeof v)
	break;
    }
  _exit (0);
}

/* A child which asks for a size and goes away without restoring.  */
static void
leaving_client (int from)
{
  int off;

  if (read (from, &off, sizeof off) == sizeof off)
    {
      pci_system_init ();
      put (find_device (0x03, 16), off, 0xffffffff);
    }
  _exit (0);
}

static int
check (const char *what, uint32_t got, uint32_t want)
{
  if (got == want)
    return 0;
  printf ("  WRONG %s: %#x, not %#x\n", what, got, want);
  return 1;
}

/* Part 1.  Returns the number of wrong values.  */
static int
two_clients (struct pci_device *vga, int fd, int to_b, int from_b)
{
  int bad = 0, i;

  for (i = 0; i <= 6; i++)
    {
      int rom = i == 6, off = rom ? ROM_OFFSET : 0x10 + 4 * i;
      uint64_t size = rom ? vga->rom_size : vga->regions[i].size;
      uint32_t old, ones = rom ? 0xfffff800 : 0xffffffff, mask, b, f;

      if (!size)
	continue;
      old = get (vga, off);
      put (vga, off, ones);
      mask = get (vga, off);
      f = file_get (fd, off);
      if (write (to_b, &off, sizeof off) != sizeof off
	  || read (from_b, &b, sizeof b) != sizeof b)
	error (2, errno, "second client");
      put (vga, off, old);

      printf ("  register %#x: address %#x, mask %#x, size %llu;"
	      " meanwhile second client %#x, config file %#x\n", off, old,
	      mask, (unsigned long long) size, b, f);
      bad += check ("size the sizing client learnt",
		    mask_size (mask, rom), size);
      bad += check ("what the second client saw", b, old);
      bad += check ("what the config file showed", f, old);
      bad += check ("the register afterwards", get (vga, off), old);
      bad += check ("the config file afterwards", file_get (fd, off), old);
    }
  return bad;
}

struct tally
{
  long reads, known, zeros, changed, wrong, errors, slow, writes, stale;
};

static void
reader (const char *disk, int first, const off_t *at, char (*ref)[BLOCK],
	double begin, double until, int out)
{
  struct tally t = { 0 };
  long changed[BLOCKS] = { 0 };
  double since[BLOCKS];
  int fd = open (disk, O_RDONLY), i = first;
  static const char zero[BLOCK];
  char *buf = aligned_alloc (BLOCK, BLOCK);

  if (fd < 0 || !buf)
    error (2, errno, "%s", disk);
  while (now () < until && t.zeros + t.errors + t.slow < 5)
    {
      double start = now ();
      ssize_t n = pread (fd, buf, BLOCK, at[i]);

      t.reads++;
      if (now () - start > 2)
	t.slow++;
      if (n != BLOCK)
	t.errors++;
      else if (memcmp (buf, ref[i], BLOCK))
	{
	  if (memcmp (buf, zero, BLOCK))
	    {
	      if (!changed[i]++)
		since[i] = start - begin;
	      t.changed++;
	    }
	  else
	    t.zeros++;
	}
      i = (i + READERS) % BLOCKS;
    }
  for (i = first; i < BLOCKS; i += READERS)
    if (changed[i])
      dprintf (1, "  changed: offset=%lld reads=%ld first=%.1f\n",
	       (long long) at[i], changed[i], since[i]);
  if (write (out, &t, sizeof t) != sizeof t)
    _exit (1);
  _exit (0);
}

/* What the KNOWN disk holds in the block at OFF.  */
static void
pattern (uint64_t *words, off_t off)
{
  int i;

  for (i = 0; i < BLOCK / 8; i++)
    words[i] = (uint64_t) (off + 8 * i) ^ KNOWN_MASK;
}

/* Read KNOWN, which nothing writes: any difference is wrong.  */
static void
known_reader (const char *known, int first, double until, int out)
{
  struct tally t = { 0 };
  int fd = open (known, O_RDONLY), i = first;
  char *buf = aligned_alloc (BLOCK, BLOCK);
  uint64_t *expected = aligned_alloc (BLOCK, BLOCK);

  if (fd < 0 || !buf || !expected)
    error (2, errno, "%s", known);
  while (now () < until && t.wrong + t.errors + t.slow < 5)
    {
      off_t off = (off_t) i << 20;
      double start = now ();
      ssize_t n = pread (fd, buf, BLOCK, off);

      t.known++;
      if (now () - start > 2)
	t.slow++;
      pattern (expected, off);
      if (n != BLOCK)
	t.errors++;
      else if (memcmp (buf, expected, BLOCK))
	t.wrong++;
      i = (i + READERS) % BLOCKS;
    }
  if (write (out, &t, sizeof t) != sizeof t)
    _exit (1);
  _exit (0);
}

/* What block AT of the scratch disk holds in generation GEN.  */
static void
fill (char *buf, off_t at, long gen)
{
  uint64_t x = (uint64_t) at * 0x9e3779b97f4a7c15ull ^ (uint64_t) gen;
  int i;

  memcpy (buf, &at, sizeof at);
  memcpy (buf + 8, &gen, sizeof gen);
  for (i = 16; i < BLOCK; i += 8)
    {
      x ^= x << 13;
      x ^= x >> 7;
      x ^= x << 17;
      memcpy (buf + i, &x, 8);
    }
}

/* Write block after block of SCRATCH and read each back at once.  */
static void
writer (const char *scratch, int which, double until, int out)
{
  struct tally t = { 0 };
  int fd = open (scratch, O_RDWR), i;
  static const char zero[BLOCK];
  char *buf = aligned_alloc (BLOCK, BLOCK), *back = aligned_alloc (BLOCK, BLOCK);
  char *before = aligned_alloc (BLOCK, BLOCK);
  long gen;

  if (fd < 0 || !buf || !back || !before)
    error (2, errno, "%s", scratch);
  for (gen = 1;; gen++)
    for (i = 0; i < SPAN; i++)
      {
	off_t at = (off_t) (which * SPAN + i) * BLOCK;
	double start = now ();

	if (start >= until
	    || t.zeros + t.stale + t.wrong + t.errors + t.slow >= 5)
	  {
	    if (write (out, &t, sizeof t) != sizeof t)
	      _exit (1);
	    _exit (0);
	  }
	fill (buf, at, gen);
	fill (before, at, gen - 1);
	t.writes++;
	if (pwrite (fd, buf, BLOCK, at) != BLOCK
	    || pread (fd, back, BLOCK, at) != BLOCK)
	  t.errors++;
	else if (memcmp (back, buf, BLOCK))
	  {
	    if (!memcmp (back, zero, BLOCK))
	      t.zeros++;
	    else if (gen > 1 && !memcmp (back, before, BLOCK))
	      t.stale++;
	    else
	      t.wrong++;
	  }
	if (now () - start > 2)
	  t.slow++;
      }
}

/* Part 2.  Returns nonzero if a read or a write went wrong.  */
static int
load (const char *disk, const char *scratch, const char *known,
      double seconds)
{
  static off_t at[BLOCKS];
  static char ref[BLOCKS][BLOCK], again[BLOCK];
  static const char zero[BLOCK];
  struct pci_device *ahci = find_device (0x0106, 8);
  uint32_t old = get (ahci, 0x24);
  int children = READERS + (scratch ? WRITERS : 0) + (known ? READERS : 0);
  struct tally sum = { 0 };
  long sizes = 0;
  int pipes[2], fd, n = 0, i;
  off_t off;
  double begin, until;

  fd = open (disk, O_RDONLY);
  if (fd < 0)
    error (2, errno, "%s", disk);
  /* Blocks which hold data and do not change under us.  */
  for (off = 1 << 20; n < BLOCKS && off < (off_t) 1 << 31; off += 1 << 20)
    if (pread (fd, ref[n], BLOCK, off) == BLOCK
	&& memcmp (ref[n], zero, BLOCK)
	&& pread (fd, again, BLOCK, off) == BLOCK
	&& !memcmp (ref[n], again, BLOCK))
      at[n++] = off;
  close (fd);
  if (n < BLOCKS)
    error (2, 0, "only %d blocks with data on %s", n, disk);

  if (known)
    {
      static uint64_t expected[BLOCK / 8];

      fd = open (known, O_RDONLY);
      if (fd < 0)
	error (2, errno, "%s", known);
      for (i = 0; i < BLOCKS; i++)
	{
	  pattern (expected, (off_t) i << 20);
	  if (pread (fd, again, BLOCK, (off_t) i << 20) != BLOCK
	      || memcmp (again, expected, BLOCK))
	    error (2, 0, "%s does not hold its pattern in MiB %d", known, i);
	}
      close (fd);
    }

  if (pipe (pipes))
    error (2, errno, "pipe");
  fflush (stdout);
  begin = now ();
  until = begin + seconds;
  for (i = 0; i < READERS; i++)
    switch (fork ())
      {
      case -1:
	error (2, errno, "fork");
      case 0:
	reader (disk, i, at, ref, begin, until, pipes[1]);
      }
  for (i = 0; known && i < READERS; i++)
    switch (fork ())
      {
      case -1:
	error (2, errno, "fork");
      case 0:
	known_reader (known, i, until, pipes[1]);
      }
  for (i = 0; scratch && i < WRITERS; i++)
    switch (fork ())
      {
      case -1:
	error (2, errno, "fork");
      case 0:
	writer (scratch, i, until, pipes[1]);
      }
  close (pipes[1]);

  while (now () < until)
    {
      put (ahci, 0x24, 0xffffffff);
      get (ahci, 0x24);
      put (ahci, 0x24, old);
      sizes++;
      usleep (2000);
      if (waitpid (-1, NULL, WNOHANG) > 0)
	break;
    }

  for (i = 0; i < children; i++)
    {
      struct tally t;

      if (read (pipes[0], &t, sizeof t) != sizeof t)
	{
	  sum.errors++;
	  break;
	}
      sum.reads += t.reads;
      sum.zeros += t.zeros;
      sum.changed += t.changed;
      sum.known += t.known;
      sum.wrong += t.wrong;
      sum.errors += t.errors;
      sum.slow += t.slow;
      sum.writes += t.writes;
      sum.stale += t.stale;
    }
  printf ("  load: sizes=%ld reads=%ld known=%ld writes=%ld zeros=%ld stale=%ld"
	  " wrong=%ld changed=%ld errors=%ld slow=%ld\n",
	  sizes, sum.reads, sum.known, sum.writes, sum.zeros, sum.stale,
	  sum.wrong, sum.changed, sum.errors, sum.slow);
  /* Enough happened for silence to mean something.  */
  if (!sum.zeros && !sum.stale && !sum.wrong && !sum.errors && !sum.slow
      && (sum.reads < 1000 || (known && sum.known < 1000)
	  || (scratch && sum.writes < 1000)
	  || sizes < 1000))
    {
      printf ("  too little happened\n");
      return 1;
    }
  return sum.zeros || sum.stale || sum.wrong || sum.errors || sum.slow;
}

int
main (int argc, char **argv)
{
  int to_b[2], from_b[2], to_c[2];
  double seconds = 30;
  int opt, bad, left, loaded, off = 0x10, fd;
  struct pci_device *vga;
  uint32_t old, after;
  const char *scratch, *known;

  while ((opt = getopt (argc, argv, "t:")) != -1)
    if (opt == 't')
      seconds = atof (optarg);
    else
      return 2;
  if (argc - optind < 1 || argc - optind > 3)
    error (2, 0, "usage: %s [-t SECONDS] DISK [SCRATCH [KNOWN]]",
	   argv[0]);
  setvbuf (stdout, NULL, _IOLBF, 0);
  scratch = argc - optind > 1 ? argv[optind + 1] : NULL;
  known = argc - optind > 2 ? argv[optind + 2] : NULL;

  /* The other clients are forked before anything is open, so that their
     opens are their own.  */
  if (pipe (to_b) || pipe (from_b) || pipe (to_c))
    error (2, errno, "pipe");
  if (fork () == 0)
    {
      close (to_b[1]);
      close (to_c[1]);
      second_client (to_b[0], from_b[1]);
    }
  if (fork () == 0)
    {
      close (to_b[1]);
      close (to_c[1]);
      leaving_client (to_c[0]);
    }

  errno = pci_system_init ();
  if (errno)
    error (2, errno, "pci_system_init");
  vga = find_device (0x03, 16);
  fd = open_config (vga);
  bad = two_clients (vga, fd, to_b[1], from_b[0]);
  printf ("  two clients: %d wrong\n", bad);

  /* A client which goes away while sizing.  */
  old = get (vga, off);
  if (write (to_c[1], &off, sizeof off) != sizeof off)
    error (2, errno, "leaving client");
  close (to_c[1]);
  close (to_b[1]);
  wait (NULL);
  wait (NULL);
  after = get (vga, off);
  left = check ("the register after its sizer left", after, old)
    + check ("the config file after its sizer left", file_get (fd, off), old);
  if (after != old)
    put (vga, off, old);

  loaded = load (argv[optind], scratch, known, seconds);
  printf ("PCIBAR two-clients=%s left-sizing=%s load=%s\n",
	  bad ? "FAIL" : "PASS", left ? "FAIL" : "PASS",
	  loaded ? "FAIL" : "PASS");
  return bad || left || loaded;
}
