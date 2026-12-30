/*
 * LICENSE: GPL v2, see LICENSE
 * (C) 2026 Joerg Jungermann
 *
 * bmcli-checkpassword-pam SERVICE [PROG ARGS...]
 * bmcli-checkpassword-pam -a SERVICE
 *
 * The checkpassword interface (D. J. Bernstein) with PAM behind it, for
 * the bmcli API's logins: reads "user\0password\0timestamp\0" (at most 512
 * bytes) from fd 3, checks user and password with the PAM service SERVICE
 * (pam_authenticate, pam_acct_mgmt), then runs PROG ARGS (or exits 0).
 * Exit: 0 ok (or PROG's), 1 refused, 2 usage, 111 temporary error.
 *
 * -a: the account only (pam_acct_mgmt, no password; the password field
 * is ignored, it may be empty): bmcli re-checks the user of a session
 * with it, so a user PAM no longer lets in loses its sessions too (group
 * rules, password aging, other backends; security audit run-2).
 *
 * Written for bmcli: checkpassword-pam (0.99, 2003) is not packaged in
 * Alpine. Runs as root (pam_unix reads /etc/shadow).
 */

#include <errno.h>
#include <security/pam_appl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX 512

static char buf[MAX + 1];

static void wipe(void) { memset(buf, 0, sizeof(buf)); }

/* answers every PAM prompt without echo with the password, the others
 * with nothing */
static int conv(int n, const struct pam_message **msg, struct pam_response **resp, void *data) {
  struct pam_response *r;
  int i;
  if (n <= 0 || n > PAM_MAX_NUM_MSG) return PAM_CONV_ERR;
  r = calloc((size_t)n, sizeof(*r));
  if (!r) return PAM_BUF_ERR;
  for (i = 0; i < n; i++) {
    if (msg[i]->msg_style == PAM_PROMPT_ECHO_OFF) {
      r[i].resp = strdup((const char *)data);
      if (!r[i].resp) {
        while (i-- > 0) free(r[i].resp);
        free(r);
        return PAM_BUF_ERR;
      }
    }
  }
  *resp = r;
  return PAM_SUCCESS;
}

int main(int argc, char **argv) {
  size_t len = 0;
  ssize_t got;
  char *user, *pass;
  pam_handle_t *h = NULL;
  struct pam_conv pc;
  int rc, account = 0;

  if (argc >= 2 && strcmp(argv[1], "-a") == 0) account = 1;
  if (argc < 2 || (account && argc != 3)) {
    fprintf(stderr, "usage: %s SERVICE [PROG ARGS...] | -a SERVICE\n", argv[0]);
    return 2;
  }
  if (account) {
    argv++;
    argc--;
  }
  while (len < MAX) {
    got = read(3, buf + len, MAX - len);
    if (got < 0 && errno == EINTR) continue;
    if (got < 0) return 111;
    if (got == 0) break;
    len += (size_t)got;
  }
  close(3);
  buf[len] = '\0';
  user = buf;
  if (strlen(user) >= len) { wipe(); return 2; }
  pass = user + strlen(user) + 1;
  if (pass + strlen(pass) >= buf + len) { wipe(); return 2; }
  if (*user == '\0') { wipe(); return 1; }

  pc.conv = conv;
  pc.appdata_ptr = pass;
  rc = pam_start(argv[1], user, &pc, &h);
  if (rc != PAM_SUCCESS) { wipe(); return 111; }
  rc = account ? PAM_SUCCESS : pam_authenticate(h, PAM_SILENT | PAM_DISALLOW_NULL_AUTHTOK);
  if (rc == PAM_SUCCESS) rc = pam_acct_mgmt(h, PAM_SILENT);
  pam_end(h, rc);
  wipe();
  if (rc == PAM_AUTHINFO_UNAVAIL || rc == PAM_BUF_ERR || rc == PAM_SYSTEM_ERR) return 111;
  if (rc != PAM_SUCCESS) return 1;
  if (argc > 2) {
    execvp(argv[2], argv + 2);
    return 111;
  }
  return 0;
}
