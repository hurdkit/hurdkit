/* A tmpfs file which is cut inside a page and grown again must read zeros
   past the cut, and bytes written after the cut must stay, also when the
   page goes to swap and back in between.

   Compile with: cc -O2 -Wall -o tmpfs-swap-cut tmpfs-swap-cut.c
   Usage: tmpfs-swap-cut DIRECTORY MIB

   To push the page out, a child process fills up to MIB MiB of memory.  Give
   more than the machine has free, and swap to take it.  A case whose page did
   not leave memory is skipped; with MIB 0 nothing is pushed out.

   The output is TAP.  It runs on Linux too (DIRECTORY=/dev/shm).  */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __MACH__
#include <mach.h>
#include <mach/gnumach.h>
#endif

#define OLD 0xab
#define NEW 0x5c
#define NEW_BYTES 1000
#define SLICE (64UL << 20)

static const struct
{
  const char *name;
  int out;			/* The page is pushed out before the cut,  */
  int back;			/* and read back without a write.  */
  int grow;			/* The file grows to the end of the page.  */
  int append;			/* New bytes are written and pushed out.  */
} cases[] = {
  { "cut while the page is in memory" },
  { "cut while the page is on swap", .out = 1 },
  { "cut after the page came back from swap", .out = 1, .back = 1 },
  { "new bytes after a cut while the page was on swap",
    .out = 1, .append = 1 },
  { "new bytes after a cut when the page had come back from swap",
    .out = 1, .back = 1, .append = 1 },
  { "new bytes after a cut and growth to the end of the page",
    .out = 1, .grow = 1, .append = 1 },
};
#define CASES (int) (sizeof cases / sizeof cases[0])

static size_t page_size, megabytes;

static void
die (const char *what)
{
  printf ("Bail out! %s: %s\n", what, strerror (errno));
  exit (2);
}

/* Is this page in memory?  Asking does not bring it back.  */
static int
in_memory (unsigned char *page)
{
#ifdef __MACH__
  vm_page_data_t copy;

  errno = vm_page_read_if_present (mach_task_self (), (vm_address_t) page,
				   copy);
  if (errno != KERN_SUCCESS && errno != KERN_FAILURE)
    die ("vm_page_read_if_present");
  return errno == KERN_SUCCESS;
#else
  unsigned char state;

  if (mincore (page, page_size, &state) < 0)
    die ("mincore");
  return state & 1;
#endif
}

/* Fill memory in a child process until PAGE has left it.  Returns whether it
   has.  */
static int
push_out (unsigned char *page)
{
  int status;
  pid_t pid;

  if (megabytes == 0 || !in_memory (page))
    return 1;
  fflush (stdout);
  pid = fork ();
  if (pid < 0)
    die ("fork");
  if (pid == 0)
    {
      size_t slices = (megabytes + 63) / 64, held = 0;
      volatile char *memory[slices];

      /* What was filled first may have to be used again to be kept.  */
      for (int pass = 1; pass <= 3; pass++)
	for (size_t i = 0; i < slices; i++)
	  {
	    if (i == held)
	      {
		void *slice = mmap (NULL, SLICE, PROT_READ | PROT_WRITE,
				    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if (slice == MAP_FAILED)
		  {
		    slices = held;
		    break;
		  }
		memory[held++] = slice;
	      }
	    for (size_t at = 0; at < SLICE; at += page_size)
	      memory[i][at] = pass;
	    usleep (200000);
	    if (!in_memory (page))
	      pass = 3, slices = i;
	  }
      /* The parent must not go on while an exit still frees this.  */
      for (size_t i = 0; i < held; i++)
	munmap ((void *) memory[i], SLICE);
      _exit (0);
    }
  if (waitpid (pid, &status, 0) != pid)
    die ("waitpid");
  if (status != 0)
    {
      printf ("Bail out! the process which fills memory: status %#x\n",
	      status);
      exit (2);
    }
  return !in_memory (page);
}

static int
check (const char *path, int n)
{
  size_t cut = page_size / 2, end = cut, length = 2 * page_size;
  size_t kept = 0, new = 0, zero = 0;
  unsigned char *map, *data = malloc (length);
  int stayed = 0, bad;
  int fd = open (path, O_CREAT | O_TRUNC | O_RDWR, 0600);

  if (fd < 0 || data == NULL)
    die (path);
  memset (data, OLD, length);
  if (pwrite (fd, data, length, 0) != (ssize_t) length)
    die ("write the file");
  map = mmap (NULL, length, PROT_READ, MAP_SHARED, fd, 0);
  if (map == MAP_FAILED)
    die ("mmap");

  if (cases[n].out)
    stayed |= !push_out (map);
  if (cases[n].back && pread (fd, data, 1, 0) != 1)
    die ("read the page back");
  if (ftruncate (fd, cut) < 0
      || (cases[n].grow && ftruncate (fd, page_size) < 0))
    die ("ftruncate");
  if (cases[n].append)
    {
      memset (data, NEW, NEW_BYTES);
      if (pwrite (fd, data, NEW_BYTES, cut) != NEW_BYTES)
	die ("write after the cut");
      end = cut + NEW_BYTES;
      stayed |= !push_out (map);
    }

  if (ftruncate (fd, length) < 0
      || pread (fd, data, length, 0) != (ssize_t) length)
    die ("grow and read");
  for (size_t i = 0; i < length; i++)
    if (i < cut)
      kept += data[i] != OLD;
    else if (i < end)
      new += data[i] != NEW;
    else
      zero += data[i] != 0;
  bad = kept || new || zero;
  printf ("%s %d - %s%s\n", bad ? "not ok" : "ok", n + 1, cases[n].name,
	  !bad && stayed ? " # SKIP the page did not leave memory" : "");
  if (bad)
    printf ("# wrong bytes: %zu before the cut, %zu of the new ones, "
	    "%zu after them\n", kept, new, zero);

  munmap (map, length);
  close (fd);
  unlink (path);
  free (data);
  return bad;
}

int
main (int argc, char **argv)
{
  char path[4096];
  int failures = 0;

  if (argc != 3)
    {
      fprintf (stderr, "usage: %s DIRECTORY MIB\n", argv[0]);
      return 2;
    }
  snprintf (path, sizeof path, "%s/tmpfs-swap-cut", argv[1]);
  megabytes = strtoul (argv[2], NULL, 10);
  page_size = sysconf (_SC_PAGESIZE);
  setvbuf (stdout, NULL, _IOLBF, 0);
  printf ("1..%d\n", CASES);
  for (int n = 0; n < CASES; n++)
    failures += check (path, n);
  return failures != 0;
}
