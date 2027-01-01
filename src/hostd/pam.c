/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

#include <security/pam_appl.h>
#include <stdlib.h>
#include <string.h>

#include "pam.h"

struct _PortholeLogin
{
  pam_handle_t *handle;
  struct pam_conv conversation;
  /* Only while authenticating */
  const char *password;
};

/* Answers the one question there is an answer to */
static int
converse (int count, const struct pam_message **messages, struct pam_response **responses, void *data)
{
  PortholeLogin *login = data;
  struct pam_response *replies;

  if (count <= 0 || count > PAM_MAX_NUM_MSG)
    return PAM_CONV_ERR;
  replies = calloc (count, sizeof *replies);
  if (replies == NULL)
    return PAM_BUF_ERR;
  for (int i = 0; i < count; i++)
    {
      if (messages[i]->msg_style == PAM_PROMPT_ECHO_OFF && login->password != NULL)
        replies[i].resp = strdup (login->password);
      else if (messages[i]->msg_style == PAM_PROMPT_ECHO_ON)
        {
          for (int k = 0; k < i; k++)
            free (replies[k].resp);
          free (replies);
          return PAM_CONV_ERR;
        }
    }
  *responses = replies;
  return PAM_SUCCESS;
}

PortholeLogin *
porthole_login_new (const char *service, const char *user, const char *password, const char *from, char **problem)
{
  PortholeLogin *login = calloc (1, sizeof *login);
  int status;

  *problem = NULL;
  if (login == NULL)
    return NULL;
  login->conversation = (struct pam_conv) { converse, login };
  login->password = password;
  status = pam_start (service, user, &login->conversation, &login->handle);
  if (status == PAM_SUCCESS)
    status = pam_set_item (login->handle, PAM_RHOST, from);
  if (status == PAM_SUCCESS)
    status = pam_authenticate (login->handle, PAM_DISALLOW_NULL_AUTHTOK);
  if (status == PAM_SUCCESS)
    {
      /* Locked and expired accounts, and a family's time limits */
      status = pam_acct_mgmt (login->handle, PAM_DISALLOW_NULL_AUTHTOK);
      if (status != PAM_SUCCESS)
        *problem = strdup (pam_strerror (login->handle, status));
    }
  login->password = NULL;
  if (status != PAM_SUCCESS)
    {
      if (login->handle != NULL)
        pam_end (login->handle, status);
      free (login);
      return NULL;
    }
  return login;
}

void
porthole_login_free (PortholeLogin *login)
{
  if (login == NULL)
    return;
  pam_end (login->handle, PAM_SUCCESS);
  free (login);
}
