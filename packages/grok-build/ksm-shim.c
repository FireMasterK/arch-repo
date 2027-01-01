/*
 * LD_PRELOAD shim that opts Grok Build's Electron processes into KSM merging.
 *
 * Electron has no built-in way to call prctl(PR_SET_MEMORY_MERGE, 1). On Linux
 * 6.4+ that prctl sets MMF_VM_MERGE_ANY on the mm, which marks every existing
 * private VMA VM_MERGEABLE and makes VMAs created later inherit the flag via
 * ksm_add_vma(). The mm flag also survives fork() and execve(), so one call in
 * each Electron process covers its children too.
 *
 * The periodic refresh is only run in the main (non-sandboxed) process.
 * Chromium's zygote checks ThreadHelpers::IsSingleThreaded() before entering
 * its sandbox and aborts on a pre-existing thread (the CHECK in
 * EnterLayerOneSandbox() shows up as a zygote_host_impl_linux.cc failure), so
 * --type=... children rely on the inherited MMF_VM_MERGE_ANY and the automatic
 * ksm_add_vma() marking instead.
 *
 * LD_PRELOAD is inherited by everything the IDE starts (integrated terminals,
 * language servers, ...), so the shim only acts inside the Electron binary
 * itself. Failures are silent: an older kernel or one without CONFIG_KSM
 * returns EINVAL and the shim simply does nothing.
 */
#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stddef.h>
#include <string.h>
#include <sys/prctl.h>
#include <time.h>
#include <unistd.h>

#ifndef PR_SET_MEMORY_MERGE
#define PR_SET_MEMORY_MERGE 67
#endif

#ifndef KSM_TARGET_EXE
#define KSM_TARGET_EXE "/usr/lib/electron43/electron"
#endif

#define KSM_REFRESH_SECONDS 5
#define KSM_THREAD_STACK_SIZE (64 * 1024)

static int
mark_mergeable(void)
{
	int rc;

	do {
		rc = prctl(PR_SET_MEMORY_MERGE, 1, 0, 0, 0);
	} while (rc == -1 && errno == EINTR);

	return rc;
}

static int
is_target_process(void)
{
	char path[PATH_MAX];
	ssize_t len = readlink("/proc/self/exe", path, sizeof(path) - 1);

	if (len <= 0)
		return 0;

	path[len] = '\0';
	return strcmp(path, KSM_TARGET_EXE) == 0;
}

/*
 * Chromium's zygote, renderer, utility and GPU processes carry a --type=...
 * argument and must not be given a refresh thread. The browser process has no
 * such argument. On failure to read the command line, err on the side of not
 * adding a thread.
 */
static int
is_chromium_child(void)
{
	char buf[8192];
	ssize_t total = 0;
	int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);

	if (fd == -1)
		return 1;

	while (total < (ssize_t)sizeof(buf) - 1) {
		ssize_t n = read(fd, buf + total, sizeof(buf) - 1 - (size_t)total);

		if (n <= 0)
			break;
		total += n;
	}
	close(fd);

	if (total <= 0)
		return 1;

	buf[total] = '\0';
	for (char *arg = buf; arg < buf + total; arg += strlen(arg) + 1) {
		if (strncmp(arg, "--type=", 7) == 0)
			return 1;
	}

	return 0;
}

static void *
refresh_loop(void *unused)
{
	(void)unused;

	for (;;) {
		struct timespec req = {.tv_sec = KSM_REFRESH_SECONDS};
		int rc;

		do {
			rc = clock_nanosleep(CLOCK_MONOTONIC, 0, &req, NULL);
		} while (rc == EINTR);

		/* An unexpected sleep failure must not become a busy loop. */
		if (rc != 0)
			sleep(KSM_REFRESH_SECONDS);

		mark_mergeable();
	}

	return NULL;
}

static void
start_refresh_thread(void)
{
	pthread_attr_t attr;
	pthread_t thread;
	int rc;

	if (pthread_attr_init(&attr) != 0)
		return;

	rc = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	if (rc == 0) {
		pthread_attr_setstacksize(&attr, KSM_THREAD_STACK_SIZE);
		rc = pthread_create(&thread, &attr, refresh_loop, NULL);
	}
	pthread_attr_destroy(&attr);

	if (rc == 0)
		pthread_setname_np(thread, "grok-ksm");
}

__attribute__((constructor)) static void
ksm_init(void)
{
	if (!is_target_process())
		return;

	/* Unsupported or disallowed: do not start a thread that cannot help. */
	if (mark_mergeable() != 0)
		return;

	if (is_chromium_child())
		return;

	start_refresh_thread();
}
