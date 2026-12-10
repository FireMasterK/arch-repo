// Preloaded into instrumented GUI programs while collecting PGO profiles.
//
// A windowed program is normally asked to quit with SIGTERM, and a signal exit
// skips atexit handlers, which is exactly where libgcov writes .gcda. Calling
// exit() from the handler runs those handlers first. This file is only used for
// training builds; it is never installed or shipped.

#include <signal.h>
#include <stdlib.h>

static void profile_term_exit(int sig) {
  (void)sig;
  exit(0);
}

__attribute__((constructor)) static void profile_term_init(void) {
  struct sigaction sa;
  sa.sa_handler = profile_term_exit;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = 0;
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGINT, &sa, NULL);
}
