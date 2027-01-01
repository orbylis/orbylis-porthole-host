/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

#pragma once

/* A checked password. Kept while its bearer is signed in: a systemd-homed home stays unlocked for as long. */
typedef struct _PortholeLogin PortholeLogin;

/* NULL if it is not the password, or the account may not be used now; `problem` (to be freed) then says why in the
 * second case, and is NULL in the first. Takes as long as PAM likes: call it off the main loop. */
PortholeLogin *porthole_login_new (const char *service, const char *user, const char *password, const char *from,
                                   char **problem);
void porthole_login_free (PortholeLogin *login);
