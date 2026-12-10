/* Host-test fakes for go.c and load.c, linked with --wrap (test-go.sh,
 * test-load.sh). Interposes syscall/open/fopen/stat/sched_setaffinity/
 * execve so the loaders' argument parsing, parameter wiring and
 * module-load fallback chains run on a host kernel that must never be
 * asked to load anything.
 *
 * Controlled by environment, all optional:
 *   FAKE_ROOT          redirect /sys/, /proc/sys/, /proc/self/attr/ and
 *                      /data/local/tmp/ under this directory; also holds
 *                      the .module-loaded marker stat() answers for
 *                      /sys/module/<name> and the .finit-count counter
 *   FAKE_CAPTURE       file receiving one line per faked module syscall
 *   FAKE_FINIT_ERR     errno the first FAKE_FINIT_FAILS finit attempts
 *                      fail with (unset: finit always succeeds; FAILS
 *                      unset: every attempt fails)
 *   FAKE_INIT_ERR      errno init_module always fails with
 *   FAKE_DELETE_ERR    errno delete_module always fails with
 *   FAKE_LIE           finit/init return success but load nothing
 *   FAKE_KO_SWAP       O_RDONLY reopen of pa1q_handoff.ko reads swap.ko
 *                      instead (ko_read_fd inode pin must refuse it)
 *   FAKE_INSMOD_OK     execve of an insmod path loads (marker) and exits 0
 *   FAKE_SYSLOG_FILE   file served for SYS_syslog reads
 *   FAKE_SYSLOG_ERR    errno when no syslog file is set (default EPERM)
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

extern int __real_open(const char *path, int flags, ...);
extern FILE *__real_fopen(const char *path, const char *mode);
extern int __real_stat(const char *path, struct stat *st);
extern long __real_syscall(long n, ...);
extern int __real_execve(const char *path, char *const argv[], char *const envp[]);

static const char *root(void) { return getenv("FAKE_ROOT"); }

static void marker_path(char *buf, size_t n) {
    snprintf(buf, n, "%s/.module-loaded", root() ? root() : ".");
}
static int marker_present(void) {
    char p[1024];
    if (!root()) return 0;
    marker_path(p, sizeof p);
    return access(p, F_OK) == 0;
}
static void marker_set(void) {
    char p[1024];
    int fd;
    if (!root()) return;
    marker_path(p, sizeof p);
    fd = __real_open(p, O_WRONLY | O_CREAT, 0644);
    if (fd >= 0) close(fd);
}
static void marker_clear(void) {
    char p[1024];
    if (!root()) return;
    marker_path(p, sizeof p);
    unlink(p);
}

static const char *remap(const char *path) {
    static char buf[1024];
    const char *r = root();
    if (!r) return path;
    if (!strncmp(path, "/sys/", 5) || !strncmp(path, "/proc/sys/", 10) ||
        !strncmp(path, "/proc/self/attr/", 16) ||
        !strncmp(path, "/data/local/tmp/", 16)) {
        snprintf(buf, sizeof buf, "%s%s", r, path);
        return buf;
    }
    return path;
}

static int env_int(const char *name, int dflt) {
    const char *v = getenv(name);
    return v ? atoi(v) : dflt;
}

static void capture_write(const char *s) {
    const char *cap = getenv("FAKE_CAPTURE");
    int fd;
    size_t len = strlen(s);
    if (!cap) return;
    fd = __real_open(cap, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        ssize_t w = write(fd, s, len);
        (void)w;
        close(fd);
    }
}

/* Counts finit attempts across forked children (the counter file lives
 * in FAKE_ROOT, so vendor/setcon children share the sequence); reports
 * whether this attempt is within the failing prefix. */
static int finit_should_fail(void) {
    char p[1024];
    char buf[32] = {0};
    int count = 0;
    int fd;
    if (!root()) return 0;
    snprintf(p, sizeof p, "%s/.finit-count", root());
    fd = __real_open(p, O_RDWR | O_CREAT, 0644);
    if (fd >= 0) {
        ssize_t got = read(fd, buf, sizeof buf - 1);
        char out[32];
        int n;
        if (got > 0) count = atoi(buf);
        count++;
        n = snprintf(out, sizeof out, "%d\n", count);
        (void)!lseek(fd, 0, SEEK_SET);
        if (write(fd, out, (size_t)n) < 0) { /* best effort */ }
        close(fd);
    } else {
        count = 1;
    }
    if (!getenv("FAKE_FINIT_FAILS")) return 1;
    return count <= env_int("FAKE_FINIT_FAILS", 0);
}

int __wrap_open(const char *path, int flags, ...) {
    mode_t mode = 0;
    const char *p;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = va_arg(ap, mode_t);
        va_end(ap);
    }
    p = remap(path);
    if (getenv("FAKE_KO_SWAP") && (flags & O_ACCMODE) == O_RDONLY &&
        strstr(p, "pa1q_handoff.ko")) {
        static char swap[1024];
        snprintf(swap, sizeof swap, "%s/swap.ko", root() ? root() : ".");
        p = swap;
    }
    if (flags & (O_CREAT | O_TMPFILE))
        return __real_open(p, flags, mode);
    return __real_open(p, flags);
}

FILE *__wrap_fopen(const char *path, const char *mode) {
    return __real_fopen(remap(path), mode);
}

int __wrap_stat(const char *path, struct stat *st) {
    if (strstr(path, "/sys/module/")) {
        if (marker_present()) {
            memset(st, 0, sizeof *st);
            return 0;
        }
        errno = ENOENT;
        return -1;
    }
    return __real_stat(path, st);
}

int __wrap_sched_setaffinity(pid_t pid, size_t size, const cpu_set_t *set) {
    (void)pid; (void)size; (void)set;
    return 0;
}

int __wrap_execve(const char *path, char *const argv[], char *const envp[]) {
    if (getenv("FAKE_INSMOD_OK") && strstr(path, "insmod")) {
        marker_set();
        _exit(0);
    }
    return __real_execve(path, argv, envp);
}

long __wrap_syscall(long n, ...) {
    va_list ap;
    long a1, a2, a3;
    va_start(ap, n);
    a1 = va_arg(ap, long);
    a2 = va_arg(ap, long);
    a3 = va_arg(ap, long);
    va_end(ap);

    if (n == SYS_finit_module) {
        int fd = (int)a1;
        const char *params = (const char *)a2;
        int fl = fcntl(fd, F_GETFL);
        int acc = fl >= 0 ? (fl & O_ACCMODE) : -1;
        char head[64];
        snprintf(head, sizeof head, "finit accmode=%d params=", acc);
        capture_write(head);
        capture_write(params ? params : "(null)");
        capture_write("\n");
        if (!getenv("FAKE_LIE") && getenv("FAKE_FINIT_ERR") &&
            finit_should_fail()) {
            errno = env_int("FAKE_FINIT_ERR", EPERM);
            return -1;
        }
        if (!getenv("FAKE_LIE")) marker_set();
        return 0;
    }
    if (n == SYS_init_module) {
        unsigned long len = (unsigned long)a2;
        const char *params = (const char *)a3;
        char head[96];
        snprintf(head, sizeof head, "init len=%lu params=", len);
        capture_write(head);
        capture_write(params ? params : "(null)");
        capture_write("\n");
        if (getenv("FAKE_INIT_ERR")) {
            errno = env_int("FAKE_INIT_ERR", EPERM);
            return -1;
        }
        if (!getenv("FAKE_LIE")) marker_set();
        return 0;
    }
    if (n == SYS_delete_module) {
        char line[512];
        snprintf(line, sizeof line, "delete name=%s flags=%ld\n",
                 (const char *)a1, a2);
        capture_write(line);
        if (getenv("FAKE_DELETE_ERR")) {
            errno = env_int("FAKE_DELETE_ERR", EPERM);
            return -1;
        }
        marker_clear();
        return 0;
    }
    if (n == SYS_syslog) {
        char *buf = (char *)a2;
        long len = a3;
        const char *file = getenv("FAKE_SYSLOG_FILE");
        if (file) {
            int fd = __real_open(file, O_RDONLY);
            ssize_t got = 0;
            if (fd >= 0) {
                got = read(fd, buf, (size_t)len);
                close(fd);
            }
            if (got < 0) got = 0;
            if (got == 0) errno = 0;
            return got;
        }
        errno = env_int("FAKE_SYSLOG_ERR", EPERM);
        return -1;
    }
    return __real_syscall(n, a1, a2, a3);
}
