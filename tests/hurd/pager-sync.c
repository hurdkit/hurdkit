/* Writeback through a pager that has no memory object, and the directory
   operations on ext2fs that depend on it.

   Usage: pager-sync DIRECTORY [CYCLES]

   A pager has no memory object until the kernel sends it
   memory_object_init, and none after the kernel has terminated the
   object.  There is nothing to write back then, so pager_sync has to
   succeed.  ext2fs depends on that: rmdir truncates the directory, which
   flushes its pages and lets the kernel terminate the object, and syncs
   the pager right afterwards.  A libpager that fails there makes rmdir
   report an error for a directory that it did remove, and makes syncfs
   fail while files come and go.

   The kernel can also terminate the object while a sync is waiting for
   it.  It returns the dirty pages first, so the sync has to report
   what became of writing them, not fail because the object is gone.

   The pager cases run a pager of their own and are Hurd only.  The
   directory cases work in DIRECTORY and run on Linux too, which checks
   their expectations.  The directory cases depend on timing: they can
   pass on a filesystem that has the fault.  The output is TAP.

   Link with -lpager -lports -lpthread on the Hurd.  */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __GNU__
#include <mach.h>
#include <hurd.h>
#include <hurd/pager.h>
#include <hurd/ports.h>
#endif

#define WORKERS 4
/* A worker reports its progress every this many cycles.  */
#define PROGRESS 500
/* A case that has not finished after this many seconds fails.  */
#define CASE_TIMEOUT 1800

static const char *directory;
static long cycles = 2000;
static int test_number;
static int failed;

/* Run CASE_FUNCTION in a child process, which returns 0 if it passed, so
   that a fault or a hang fails that case instead of the whole run.  */
static void
run_case (const char *description, int (*case_function) (void))
{
  int status;
  pid_t child;

  fflush (stdout);
  child = fork ();
  if (child == 0)
    {
      alarm (CASE_TIMEOUT);
      status = case_function ();
      fflush (stdout);
      _exit (status);
    }
  test_number++;
  if (child > 0 && waitpid (child, &status, 0) == child
      && WIFEXITED (status) && WEXITSTATUS (status) == 0)
    printf ("ok %d - %s\n", test_number, description);
  else
    {
      printf ("not ok %d - %s\n", test_number, description);
      failed = 1;
    }
  fflush (stdout);
}

#ifdef __GNU__

#define PAGES 4

struct user_pager_info
{
  int writes;
  char written;			/* first byte of the last page written */
  int fail_writes;
  useconds_t write_delay;	/* how long a write takes */
};

error_t
pager_read_page (struct user_pager_info *upi, vm_offset_t page,
		 vm_address_t *buffer, int *write_lock)
{
  *write_lock = 0;
  return vm_allocate (mach_task_self (), buffer, vm_page_size, 1);
}

error_t
pager_write_page (struct user_pager_info *upi, vm_offset_t page,
		  vm_address_t buffer)
{
  if (upi->write_delay)
    usleep (upi->write_delay);
  if (upi->fail_writes)
    return EIO;
  upi->written = *(char *) buffer;
  upi->writes++;
  return 0;
}

error_t
pager_unlock_page (struct user_pager_info *upi, vm_offset_t address)
{
  return 0;
}

void
pager_notify_evict (struct user_pager_info *upi, vm_offset_t page)
{
}

error_t
pager_report_extent (struct user_pager_info *upi, vm_address_t *offset,
		     vm_size_t *size)
{
  *offset = 0;
  *size = PAGES * vm_page_size;
  return 0;
}

void
pager_clear_user_data (struct user_pager_info *upi)
{
}

void
pager_dropweak (struct user_pager_info *upi)
{
}

static struct pager *
new_pager (struct user_pager_info *upi)
{
  static struct port_bucket *bucket;
  static struct pager_requests *requests;
  struct pager *pager;

  if (!bucket)
    {
      bucket = ports_create_bucket ();
      if (!bucket || pager_start_workers (bucket, &requests))
	{
	  printf ("# cannot start the pager workers\n");
	  exit (1);
	}
    }
  pager = pager_create (upi, bucket, 1, MEMORY_OBJECT_COPY_DELAY, 0);
  if (!pager)
    {
      printf ("# pager_create: %s\n", strerror (errno));
      exit (1);
    }
  return pager;
}

/* Map PAGER.  The send right is kept, so the pager stays when the kernel
   terminates the object.  */
static char *
map_pager (struct pager *pager)
{
  mach_port_t object = ports_get_send_right (pager);
  vm_address_t address = 0;
  error_t err;

  err = vm_map (mach_task_self (), &address, PAGES * vm_page_size, 0, 1,
		object, 0, 0, VM_PROT_READ | VM_PROT_WRITE,
		VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE);
  if (err)
    {
      printf ("# vm_map: %s\n", strerror (err));
      exit (1);
    }
  return (char *) address;
}

static int
expect (const char *what, error_t got, error_t wanted)
{
  if (got == wanted)
    return 0;
  printf ("# %s: %s, expected %s\n", what,
	  got ? strerror (got) : "success",
	  wanted ? strerror (wanted) : "success");
  return 1;
}

static int
sync_before_init (void)
{
  static struct user_pager_info upi;
  struct pager *pager = new_pager (&upi);
  int bad = 0;

  bad |= expect ("pager_sync", pager_sync (pager, 0), 0);
  bad |= expect ("waiting pager_sync", pager_sync (pager, 1), 0);
  bad |= expect ("pager_sync_some",
		 pager_sync_some (pager, 0, vm_page_size, 1), 0);
  return bad;
}

static int
sync_writes_back (void)
{
  static struct user_pager_info upi;
  struct pager *pager = new_pager (&upi);
  char *memory = map_pager (pager);
  int bad;

  memory[0] = 'x';
  bad = expect ("pager_sync", pager_sync (pager, 1), 0);
  if (upi.writes == 0 || upi.written != 'x')
    {
      printf ("# the dirty page was not written\n");
      bad = 1;
    }
  return bad;
}

static int
sync_reports_failed_write (void)
{
  static struct user_pager_info upi;
  struct pager *pager = new_pager (&upi);
  char *memory = map_pager (pager);

  memory[0] = 'y';
  upi.fail_writes = 1;
  return expect ("pager_sync", pager_sync (pager, 1), EIO);
}

static int
sync_after_termination (void)
{
  static struct user_pager_info upi;
  struct pager *pager = new_pager (&upi);
  char *memory = map_pager (pager);
  int bad;

  memory[0] = 'z';
  bad = expect ("pager_sync of the mapped object", pager_sync (pager, 1), 0);
  /* Unreferenced, the object stays cached while it has pages; flushing
     them makes the kernel terminate it.  */
  vm_deallocate (mach_task_self (), (vm_address_t) memory,
		 PAGES * vm_page_size);
  pager_flush (pager, 1);
  sleep (1);
  bad |= expect ("pager_sync", pager_sync (pager, 0), 0);
  bad |= expect ("waiting pager_sync", pager_sync (pager, 1), 0);
  return bad;
}

/* Sync PAGER while the kernel terminates its object, and return what the
   sync returned.  An object that must not be cached is terminated when
   it is unmapped: the kernel returns the dirty page and then says that
   the object is gone.  The page takes a while to write, so the sync is
   issued before the pager has been told.  */
static error_t
sync_during_termination (struct pager *pager, struct user_pager_info *upi)
{
  char *memory = map_pager (pager);

  memory[0] = 'w';
  pager_change_attributes (pager, 0, MEMORY_OBJECT_COPY_DELAY, 1);
  upi->write_delay = 2000000;
  vm_deallocate (mach_task_self (), (vm_address_t) memory,
		 PAGES * vm_page_size);
  usleep (500000);
  return pager_sync (pager, 1);
}

static int
sync_while_terminating (void)
{
  static struct user_pager_info upi;
  struct pager *pager = new_pager (&upi);
  int bad;

  bad = expect ("pager_sync", sync_during_termination (pager, &upi), 0);
  if (upi.writes == 0 || upi.written != 'w')
    {
      printf ("# the dirty page was not written\n");
      bad = 1;
    }
  return bad;
}

static int
sync_while_terminating_reports_failed_write (void)
{
  static struct user_pager_info upi;
  struct pager *pager = new_pager (&upi);

  upi.fail_writes = 1;
  return expect ("pager_sync", sync_during_termination (pager, &upi), EIO);
}

#endif /* __GNU__ */

/* Make DIRECTORY, put a file in it, and take both away again.  Return 0
   or 1, saying what failed.  */
static int
directory_cycle (const char *name, long cycle)
{
  char file[4096];
  struct stat st;
  const char *what;
  int fd, err;

  snprintf (file, sizeof file, "%s/file", name);
  what = "mkdir";
  if (mkdir (name, 0700))
    goto fail;
  what = "open";
  fd = open (file, O_CREAT | O_WRONLY, 0600);
  if (fd < 0)
    goto fail;
  what = "write";
  if (write (fd, "x", 1) != 1)
    goto fail;
  what = "close";
  if (close (fd))
    goto fail;
  what = "unlink";
  if (unlink (file))
    goto fail;
  what = "rmdir";
  if (rmdir (name))
    goto fail;
  return 0;

 fail:
  err = errno;
  printf ("# cycle %ld: %s: %s (the directory is %s)\n", cycle, what,
	  strerror (err), stat (name, &st) ? "gone" : "still there");
  unlink (file);
  rmdir (name);
  return 1;
}

static int
directory_cycles (void)
{
  int worker, status, bad = 0;

  for (worker = 0; worker < WORKERS; worker++)
    if (fork () == 0)
      {
	char name[4096];
	long cycle, failures = 0;

	snprintf (name, sizeof name, "%s/pager-sync.%d", directory,
		  (int) getpid ());
	for (cycle = 0; cycle < cycles / WORKERS; cycle++)
	  {
	    failures += directory_cycle (name, cycle);
	    /* Says where a filesystem that hangs stopped.  */
	    if ((cycle + 1) % PROGRESS == 0)
	      {
		printf ("# worker %d: %ld cycles\n", worker, cycle + 1);
		fflush (stdout);
	      }
	  }
	if (failures)
	  printf ("# %ld of %ld cycles failed\n", failures, cycle);
	fflush (stdout);
	_exit (failures != 0);
      }
  for (worker = 0; worker < WORKERS; worker++)
    if (wait (&status) < 0 || !WIFEXITED (status) || WEXITSTATUS (status))
      bad = 1;
  return bad;
}

static int
syncfs_during_churn (void)
{
  char name[4096];
  long round, failures = 0, first_round = 0;
  int fd, first = 0;
  pid_t churner;

  fd = open (directory, O_RDONLY);
  if (fd < 0)
    {
      printf ("# %s: %s\n", directory, strerror (errno));
      return 1;
    }
  snprintf (name, sizeof name, "%s/pager-sync.churn.%d", directory,
	    (int) getpid ());
  churner = fork ();
  if (churner == 0)
    {
      for (round = 0; ; round++)
	directory_cycle (name, round);
    }
  for (round = 0; round < cycles / 10; round++)
    {
      if (syncfs (fd))
	{
	  if (!first)
	    {
	      first = errno;
	      first_round = round + 1;
	    }
	  failures++;
	}
      if ((round + 1) % (PROGRESS / 10) == 0)
	{
	  printf ("# %ld syncfs calls, %ld failed\n", round + 1, failures);
	  fflush (stdout);
	}
    }
  if (churner > 0)
    {
      char file[4096 + 8];

      kill (churner, SIGKILL);
      waitpid (churner, NULL, 0);
      snprintf (file, sizeof file, "%s/file", name);
      unlink (file);
      rmdir (name);
    }
  if (failures)
    printf ("# %ld of %ld syncfs calls failed, the first, call %ld, with %s\n",
	    failures, round, first_round, strerror (first));
  return failures != 0 || churner < 0;
}

int
main (int argc, char **argv)
{
  if (argc < 2)
    {
      fprintf (stderr, "usage: %s DIRECTORY [CYCLES]\n", argv[0]);
      return 2;
    }
  directory = argv[1];
  if (argc > 2)
    cycles = atol (argv[2]);

#ifdef __GNU__
  run_case ("sync of a pager the kernel has not initialized",
	    sync_before_init);
  run_case ("sync writes a dirty page back", sync_writes_back);
  run_case ("sync reports a write that fails", sync_reports_failed_write);
  run_case ("sync after the kernel terminated the object",
	    sync_after_termination);
  run_case ("sync while the kernel terminates the object",
	    sync_while_terminating);
  run_case ("sync while the kernel terminates reports a write that fails",
	    sync_while_terminating_reports_failed_write);
#endif
  run_case ("rmdir succeeds for each directory it removes", directory_cycles);
  run_case ("syncfs succeeds while directories come and go",
	    syncfs_during_churn);

  printf ("1..%d\n", test_number);
  return failed;
}
