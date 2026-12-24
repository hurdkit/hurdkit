/* Pseudo terminals for an ordinary user: grantpt, unlockpt, openpty and
   forkpty.

   Usage: pty-user

   On the Hurd the slave node of a pseudo terminal is a file of the file
   system, and only root may give it to another user.  grantpt then needs the
   setuid root helper whose path the C library carries (/usr/lib/pt_chown);
   in a library built without --enable-pt_chown, grantpt, openpty and forkpty
   fail with EPERM for every user but root.

   Run it as an ordinary user, or as root: root gives the node to itself
   before each case and runs the case as user and group 65534.  An ordinary
   user only reaches the helper on nodes that belong to somebody else, as on
   a freshly installed system.  Each case runs in a child process, and the
   output is TAP.  It runs on Linux too, which checks the expectations
   themselves.

   Build: gcc -O2 -Wall -o pty-user pty-user.c -lutil  */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <pty.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define UNPRIVILEGED 65534

static int failures;
static unsigned int number;

static int
failed (const char *what)
{
  printf ("# %s: %s\n", what, strerror (errno));
  return 1;
}

/* The slave side NAME is a terminal of the caller's that it can open.  */
static int
check_slave (const char *name)
{
  struct stat st;
  if (stat (name, &st) < 0)
    return failed ("stat");
  if (st.st_uid != getuid ())
    {
      printf ("# %s belongs to user %u, not %u\n", name,
              (unsigned int) st.st_uid, (unsigned int) getuid ());
      return 1;
    }
  int slave = open (name, O_RDWR | O_NOCTTY);
  if (slave < 0)
    return failed ("open of the slave");
  if (!isatty (slave))
    return failed ("isatty");
  close (slave);
  return 0;
}

static int
test_grantpt (void)
{
  int master = posix_openpt (O_RDWR | O_NOCTTY);
  if (master < 0)
    return failed ("posix_openpt");
  const char *name = ptsname (master);
  struct stat st;
  if (name == NULL || stat (name, &st) < 0)
    return failed ("ptsname");
  printf ("# %s belongs to user %u before grantpt\n", name,
          (unsigned int) st.st_uid);
  if (grantpt (master) < 0)
    return failed ("grantpt");
  if (unlockpt (master) < 0)
    return failed ("unlockpt");
  return check_slave (name);
}

static int
test_openpty (void)
{
  int master, slave;
  if (openpty (&master, &slave, NULL, NULL, NULL) < 0)
    return failed ("openpty");
  if (!isatty (slave))
    return failed ("isatty");
  return 0;
}

static int
test_forkpty (void)
{
  int master;
  pid_t pid = forkpty (&master, NULL, NULL, NULL);
  if (pid < 0)
    return failed ("forkpty");
  if (pid == 0)
    {
      if (write (STDOUT_FILENO, "terminal\n", 9) != 9)
        _exit (1);
      _exit (0);
    }

  char buf[64];
  size_t have = 0;
  while (have < sizeof buf - 1)
    {
      ssize_t n = read (master, buf + have, sizeof buf - 1 - have);
      if (n <= 0)
        break;
      have += n;
      if (memchr (buf, '\n', have) != NULL)
        break;
    }
  buf[have] = '\0';

  int status;
  if (waitpid (pid, &status, 0) != pid)
    return failed ("waitpid");
  if (strstr (buf, "terminal") == NULL || status != 0)
    {
      printf ("# read %zu bytes from the master, child status %#x\n", have,
              (unsigned int) status);
      return 1;
    }
  return 0;
}

/* As root on the Hurd, give the first free pseudo terminal to root, so that
   the next case has to have it handed over.  */
static void
give_to_root (void)
{
#ifdef __GNU__
  if (getuid () != 0)
    return;
  int master = posix_openpt (O_RDWR | O_NOCTTY);
  if (master < 0)
    return;
  const char *name = ptsname (master);
  if (name == NULL || chown (name, 0, 0) < 0)
    printf ("# cannot give a node to root: %s\n", strerror (errno));
  close (master);
#endif
}

static void
run (const char *description, int (*test) (void))
{
  give_to_root ();
  fflush (stdout);
  pid_t pid = fork ();
  if (pid == 0)
    {
      if (getuid () == 0
          && (setgroups (0, NULL) < 0 || setgid (UNPRIVILEGED) < 0
              || setuid (UNPRIVILEGED) < 0))
        exit (failed ("dropping root"));
      alarm (60);
      exit (test ());
    }

  int status = -1;
  int passed = pid > 0 && waitpid (pid, &status, 0) == pid && status == 0;
  if (!passed)
    {
      failures++;
      if (WIFSIGNALED (status))
        printf ("# killed by signal %d\n", WTERMSIG (status));
    }
  printf ("%sok %u - %s\n", passed ? "" : "not ", ++number, description);

  /* Keep the node the case had, which it may now own, so that the next case
     gets another one.  */
  if (getuid () != 0)
    posix_openpt (O_RDWR | O_NOCTTY);
  else
    give_to_root ();
}

int
main (void)
{
  printf ("TAP version 13\n1..3\n");
  run ("grantpt and unlockpt hand the slave to the caller", test_grantpt);
  run ("openpty", test_openpty);
  run ("forkpty", test_forkpty);
  return failures != 0;
}
