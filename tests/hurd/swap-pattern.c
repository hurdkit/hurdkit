/* Memory which has been to swap must read back as it was written.

   Compile with: cc -O2 -Wall -o swap-pattern swap-pattern.c
   Usage: swap-pattern MIB

   MIB MiB of memory are written, a pattern of its own in each page, and then
   read back.  Give more than the machine has free, on a machine with swap to
   take the rest: with less nothing goes to swap and the run proves nothing.
   A page which cannot be read gets SIGBUS or SIGSEGV and is counted.  If
   the default pager kills the object after a write error, the process is
   killed or faults on pages whose data is already gone.

   The output is TAP.  */

#define _GNU_SOURCE
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static sigjmp_buf back;

static void
on_fault (int signal_number)
{
  siglongjmp (back, signal_number);
}

int
main (int argc, char **argv)
{
  size_t page_size = sysconf (_SC_PAGESIZE);
  size_t mib, length, pages, words;
  volatile size_t page, faulted = 0, differed = 0, first = 0;
  struct sigaction action;
  uint64_t *memory;

  if (argc != 2)
    {
      fprintf (stderr, "usage: %s MIB\n", argv[0]);
      return 2;
    }
  mib = strtoul (argv[1], NULL, 10);
  length = mib << 20;
  pages = length / page_size;
  words = page_size / sizeof *memory;
  setvbuf (stdout, NULL, _IOLBF, 0);
  printf ("1..1\n");
  memory = mmap (NULL, length, PROT_READ | PROT_WRITE,
		 MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (memory == MAP_FAILED)
    {
      printf ("Bail out! cannot map %zu MiB\n", mib);
      return 2;
    }
  for (size_t p = 0; p < pages; p++)
    for (size_t w = 0; w < words; w++)
      memory[p * words + w] = (uint64_t) (p + 1) << 20 | w;
  printf ("# %zu pages written\n", pages);

  memset (&action, 0, sizeof action);
  action.sa_handler = on_fault;
  sigaction (SIGBUS, &action, NULL);
  sigaction (SIGSEGV, &action, NULL);
  for (page = 0; page < pages; page++)
    {
      if (sigsetjmp (back, 1))
	{
	  if (!faulted++ && !differed)
	    first = page;
	  continue;
	}
      for (size_t w = 0; w < words; w++)
	if (memory[page * words + w] != ((uint64_t) (page + 1) << 20 | w))
	  {
	    if (!differed++ && !faulted)
	      first = page;
	    break;
	  }
    }

  if (faulted || differed)
    {
      printf ("not ok 1 - %zu MiB read back as written\n", mib);
      printf ("# of %zu pages: %zu could not be read, %zu read other than "
	      "written; the first of them is page %zu\n",
	      pages, (size_t) faulted, (size_t) differed, (size_t) first);
      return 1;
    }
  printf ("ok 1 - %zu MiB read back as written\n", mib);
  return 0;
}
