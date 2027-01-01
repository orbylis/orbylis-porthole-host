/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* Built into the test copy of hostd only, never installed: the people of a made-up computer, and a PAM that takes the
 * password the test chose (PORTHOLE_TEST_PASSWORD). Without these a test would need root and real accounts. */

#include <pwd.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "pam.h"

struct _PortholeLogin
{
  int unused;
};

PortholeLogin *
porthole_login_new (const char *service, const char *user, const char *password, const char *from, char **problem)
{
  const char *right = getenv ("PORTHOLE_TEST_PASSWORD");

  *problem = NULL;
  /* Long enough for several to be asked at once */
  usleep (300 * 1000);
  if (right == NULL || strcmp (password, right) != 0)
    return NULL;
  if (strcmp (user, "expired") == 0)
    {
      *problem = strdup ("That account has expired.");
      return NULL;
    }
  return calloc (1, sizeof (PortholeLogin));
}

void
porthole_login_free (PortholeLogin *login)
{
  free (login);
}

static struct passwd people[] = {
  { .pw_name = "ada", .pw_uid = 59999, .pw_gecos = "Ada Lovelace,,,", .pw_shell = "/bin/bash" },
  { .pw_name = "expired", .pw_uid = 59998, .pw_gecos = "", .pw_shell = "/bin/bash" },
  { .pw_name = "service", .pw_uid = 59997, .pw_gecos = "", .pw_shell = "/usr/sbin/nologin" },
  { .pw_name = "root", .pw_uid = 0, .pw_gecos = "", .pw_shell = "/bin/bash" },
};
static size_t next;

struct passwd *
getpwnam (const char *name)
{
  for (size_t i = 0; i < sizeof people / sizeof *people; i++)
    if (strcmp (people[i].pw_name, name) == 0)
      return &people[i];
  return NULL;
}

void
setpwent (void)
{
  next = 0;
}

struct passwd *
getpwent (void)
{
  return next < sizeof people / sizeof *people ? &people[next++] : NULL;
}

void
endpwent (void)
{
}
