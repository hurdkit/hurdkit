/* Renaming a directory onto a directory above it must fail, and leave the
   file system working.

   Usage: diskfs-rename-parent DIRECTORY

   libdiskfs locks the parent of the source and then the target of the
   rename, which here is that parent or one of its parents.  The output is
   TAP.  It runs on Linux too, which checks the expectations themselves.

   A case that fails leaves a rename stuck in the translator: the
   directories it used, and every later rename of a directory, hang until
   that translator is gone.  So give the test a file system of its own, for
   example
     settrans -ac mnt /hurd/tmpfs 64M
   or ext2fs on a file that holds an ext2 image.  */

#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

/* How long a case may take.  */
#define GRACE 30

/* The directories a case starts with, outermost first.  */
static const char *const tree[] = { "a", "a/b", "a/b/c", "a/b/c/d", "a/b/d" };
#define TREE (sizeof tree / sizeof *tree)

static int
report (const char *what, const char *path)
{
  printf ("# %s %s: %s\n", what, path, strerror (errno));
  return 1;
}

/* RC is what a rename of FROM onto TO returned: it must have failed with
   WANT, or with OTHER, and have moved nothing.  */
static int
refused (int rc, const char *from, const char *to, int want, int other)
{
  struct stat st;

  if (rc == 0)
    {
      printf ("# rename %s onto %s succeeded\n", from, to);
      return 1;
    }
  if (errno != want && errno != other)
    return report ("rename", from);
  if (stat (from, &st) != 0)
    return report ("stat", from);
  return 0;
}

static int
onto_parent (void)
{
  return refused (rename ("a/b/d", "a/b"), "a/b/d", "a/b", ENOTEMPTY, EEXIST);
}

static int
onto_grandparent (void)
{
  return refused (rename ("a/b/c/d", "a/b"), "a/b/c/d", "a/b",
                  ENOTEMPTY, EEXIST);
}

static int
onto_parent_noreplace (void)
{
  return refused (renameat2 (AT_FDCWD, "a/b/d", AT_FDCWD, "a/b",
                             RENAME_NOREPLACE),
                  "a/b/d", "a/b", EEXIST, EEXIST);
}

/* The locks are free again if these still work.  */
static int
usable_after (void)
{
  if (onto_parent ())
    return 1;
  if (mkdir ("a/b/e", 0700) != 0)
    return report ("mkdir", "a/b/e");
  if (rename ("a/b/e", "a/e") != 0)
    return report ("rename", "a/b/e");
  if (rename ("a/e", "a/b/c/e") != 0)
    return report ("rename", "a/e");
  if (rmdir ("a/b/c/e") != 0)
    return report ("rmdir", "a/b/c/e");
  return 0;
}

static const struct test_case
{
  const char *description;
  int (*run) (void);
} cases[] = {
  { "a directory renamed onto its parent is refused", onto_parent },
  { "a directory renamed onto its grandparent is refused", onto_grandparent },
  { "the same without replacing", onto_parent_noreplace },
  { "the directories are usable afterwards", usable_after },
};
#define CASES (sizeof cases / sizeof *cases)

static int
in_tree (const struct test_case *test)
{
  int failed = 0;
  size_t i;

  for (i = 0; i < TREE; i++)
    if (mkdir (tree[i], 0700) != 0)
      return report ("mkdir", tree[i]);
  failed = test->run ();
  if (failed)
    return 1;
  for (i = TREE; i-- > 0;)
    if (rmdir (tree[i]) != 0)
      return report ("rmdir", tree[i]);
  return 0;
}

/* Each case runs in a child process, which can be killed when it is
   stuck.  */
static int
run (const char *directory, size_t number)
{
  char root[4096];

  snprintf (root, sizeof root, "%s/diskfs-rename-parent-%ld-%zu", directory,
            (long) getpid (), number);
  if (mkdir (root, 0700) != 0)
    return report ("mkdir", root);

  fflush (stdout);
  pid_t child = fork ();
  if (child < 0)
    return report ("fork", "");
  if (child == 0)
    {
      int failed = chdir (root) != 0 ? report ("chdir", root)
                                     : in_tree (&cases[number]);
      fflush (stdout);
      _exit (failed);
    }

  int status = 0;
  for (int tenths = 0; tenths < GRACE * 10; tenths++)
    {
      pid_t got = waitpid (child, &status, WNOHANG);
      if (got == child)
        {
          int failed = !WIFEXITED (status) || WEXITSTATUS (status) != 0;
          if (!failed && rmdir (root) != 0)
            return report ("rmdir", root);
          return failed;
        }
      usleep (100000);
    }
  printf ("# the rename does not return\n");
  kill (child, SIGKILL);
  return 1;
}

int
main (int argc, char **argv)
{
  int failures = 0;

  if (argc != 2)
    {
      fprintf (stderr, "usage: diskfs-rename-parent DIRECTORY\n");
      return 2;
    }
  setvbuf (stdout, NULL, _IOLBF, 0);

  printf ("TAP version 13\n1..%zu\n", CASES);
  for (size_t i = 0; i < CASES; i++)
    {
      int failed = run (argv[1], i);
      failures += failed;
      printf ("%sok %zu - %s\n", failed ? "not " : "", i + 1,
              cases[i].description);
      /* A stuck rename keeps its locks: the rest would hang too.  */
      if (failed)
        break;
    }
  return failures != 0;
}
