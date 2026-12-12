/* Host-test fakes for go.c and load.c, linked with --wrap (test-go.sh,
 * test-load.sh). Interposes syscall/open/fopen/stat/sched_setaffinity/
 * execve so the loaders' argument parsing, parameter wiring and
 * module-load fallback chains run on a host kernel that must never be
 * asked to load anything.
 *
 * Controlled by environment, all optional:
 *   FAKE_ROOT          redirect /sys/, /proc/sys/, /proc/self/attr/,
 *                      /data/local/tmp/, /proc/kallsyms and /proc/meminfo
 *                      under this directory; also holds the .module-loaded
 *                      marker stat() answers for /sys/module/<name> and
 *                      the .finit-count counter
 *   FAKE_CAPTURE       file receiving one line per faked module syscall
 *   FAKE_AFFINITY_FILE file receiving sched_setaffinity captures (kept
 *                      apart from FAKE_CAPTURE: pinning helpers read the
 *                      first capture line, and affinity precedes loads)
 *   FAKE_SYSCALL_FILE  file receiving execve/syslog/other-syscall captures
 *                      (same reason; unset: those fakes capture nothing)
 *   FAKE_AFFINITY_ERR  errno sched_setaffinity fails with
 *   FAKE_KO_PIN_MODE   crafted ko_read_fd/write_ko pin failures:
 *                      dev|ino|size perturb that fstat field on the
 *                      reopened KO fd; fstatfail fails the writer fstat;
 *                      closefail fails the writer close
 *   FAKE_FINIT_ERR     errno the first FAKE_FINIT_FAILS finit attempts
 *                      fail with (unset: finit always succeeds; FAILS
 *                      unset: every attempt fails)
 *   FAKE_INIT_ERR      errno init_module always fails with
 *   FAKE_DELETE_ERR    errno delete_module always fails with
 *   FAKE_LIE           finit/init return success but load nothing
 *   FAKE_KO_SWAP       O_RDONLY reopen of any .ko reads swap.ko instead
 *                      (the dev+ino+size pin must refuse it, EIO)
 *   FAKE_INSMOD_OK     execve of an insmod path loads (marker) and exits 0
 *   FAKE_SYSLOG_FILE   file served for SYS_syslog reads
 *   FAKE_SYSLOG_ERR    errno when no syslog file is set (default EPERM)
 *   FAKE_WRITE_FAULT   "<path substring>:<mode>" fault injection on
 *                      writes to the first opened path containing the
 *                      substring: partial (1 byte per write), eintr<N>
 *                      (first N writes fail EINTR), fail (EIO), zero
 *                      (return 0). Unset: writes pass through.
 *   FAKE_READ_FAULT    same grammar for reads: partial (1 byte per
 *                      read), eintr<N>, fail (EIO), zero (return 0,
 *                      i.e. immediate EOF). Unset: reads pass through.
 *   FAKE_UID/FAKE_EUID getuid/geteuid return these (go link only):
 *                      distinct values separate a swapped print.
 *   FAKE_CLOSEFAIL_SUB first close of an fd opened on a path holding
 *                      this substring fails EIO (write_text probe);
 *                      FAKE_CLOSEFAIL_ERR picks a distinct errno.
 *   FAKE_KO_PIN_ERR    errno afterfstatfail fails with (default EIO).
 *   FAKE_CPU_FLIP      text the aggregate cpu/online file is rewritten
 *                      to at the first per-cpu online write of "0"
 *                      (mid-sweep aggregate drift).
 *   FAKE_CPU_LIE=1     per-cpu "0" writes report success but are not
 *                      applied (a kernel that accepts the store yet
 *                      leaves the CPU online): only go.c's final
 *                      aggregate verify reads the CPU back.
 *   FAKE_CPU_VANISH=<cpuN>
 *                      that CPU's online file is unlinked right after
 *                      the first per-cpu write of the sweep (hotplug
 *                      removal mid-sweep; the aggregate file keeps
 *                      its pre-vanish contents).
 *   FAKE_PIPE_READ_EINTR first N reads from a FIFO fail EINTR
 *                      (the vendor child's error pipe).
 *   FAKE_INSMOD_SIGNAL execve of an insmod path kills the child with
 *                      this signal (load.c's signalled-child case);
 *                      FAKE_INSMOD_EXIT exits with this code instead,
 *                      writing nothing to the error pipe (load.c's
 *                      nonzero-exit case).
 *   FAKE_INSMOD_SIGNAL_AFTER_LOAD
 *                      insmod child sets the loaded marker FIRST, then
 *                      raises FAKE_INSMOD_SIGNAL (default SIGKILL:
 *                      uncatchable and unblockable; the handler is
 *                      also reset to SIG_DFL so even a catchable signo
 *                      still reads WIFSIGNALED in the parent).
 *   FAKE_STEP3_FORK_FAIL=1
 *                      the first fork() fails EAGAIN. Scope: steps 1-2
 *                      never fork, so the first fork in any run that
 *                      reaches it is load.c's step-3 fork; the step-4
 *                      fork (second) is unaffected. Needs --wrap=fork
 *                      (test-load.sh only; weak symbols keep the
 *                      unwrapped test-go.sh link working).
 *   FAKE_STEP3_SIGNAL  <signo> the step-3 vendor-finit child raises
 *                      this signo at its finit_module attempt (after
 *                      its setcon write to attr/current, before the
 *                      marker/error decision), SIG_DFL reset as above.
 *   FAKE_INSMOD_SLEEP=1 an insmod execve sleeps 3s after its capture
 *                      line, before any marker decision (the step-4
 *                      parent-death orphan case).
 *   FAKE_INSMOD_FLOOD=1 an insmod execve writes 200 KiB to stdout
 *                      before any marker decision: more than a pipe
 *                      buffer, so a wait-then-read parent deadlocks
 *                      (pair with FAKE_INSMOD_OK=1 to then load).
 *   FAKE_VENDOR_SLEEP=1 the vendor setcon write (attr/current holding
 *                      vendor_modprobe) sleeps 3s first, once per
 *                      process: the parent-death orphan cases kill
 *                      the loader during that window and assert the
 *                      child never reaches its finit attempt.
 *   FAKE_KO_PIN_MODE=reopenfail fails the O_RDONLY KO reopen EIO;
 *                      =afterfstatfail fails the reopened fd's fstat.
 *                      The init_module capture line also carries
 *                      head=<first 16 image bytes, hex> so a shifted
 *                      image pointer is visible.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

extern int __real_open(const char *path, int flags, ...);
extern FILE *__real_fopen(const char *path, const char *mode);
extern int __real_stat(const char *path, struct stat *st);
extern int __real_fstat(int fd, struct stat *st);
extern int __real_close(int fd);
extern void *__real_mmap(void *addr, size_t len, int prot, int flags,
                         int fd, off_t off);
extern ssize_t __real_read(int fd, void *buf, size_t n);
extern ssize_t __real_write(int fd, const void *buf, size_t n);
extern long __real_syscall(long n, ...);
extern uid_t __real_getuid(void);
extern uid_t __real_geteuid(void);
extern int __real_execve(const char *path, char *const argv[], char *const envp[]);
/* Weak: only --wrap=fork builds (test-load.sh) resolve __real_fork to
 * the real fork; the test-go.sh link has no --wrap=fork and must not
 * gain an undefined symbol from the unused __wrap_fork. */
extern pid_t __real_fork(void) __attribute__((weak));

static const char *root(void) { return getenv("FAKE_ROOT"); }

/* FAKE_KO_PIN_MODE targets, recorded by __wrap_open. */
static int ko_rdonly_fd = -1;
static int ko_writer_fd = -1;

/* FAKE_WRITE_FAULT target, recorded by __wrap_open. */
static int fault_fd = -1;
static char fault_mode[16];
static int fault_budget;

static int rfault_fd = -1;
static char rfault_mode[16];
static int rfault_budget;

/* FAKE_CLOSEFAIL_SUB target, recorded by __wrap_open. */
static int closefail_fd = -1;
/* FAKE_CPU_FLIP target: first per-cpu online write flips the aggregate. */
static int flip_fd = -1;
static int flip_done;
static int vanish_done;
static int pipe_read_budget = -1;
/* FAKE_STEP3_SIGNAL arming: fd of the step-3 child's attr/current
 * setcon write (the parent only reads attr/current), and whether the
 * vendor ctx has been written through it in this process. */
static int vendor_setcon_fd = -1;
static int vendor_setcon_done;
static int vendor_sleep_done;
/* FAKE_STEP3_FORK_FAIL ordinal: fork() calls in this process. */
static int fork_count;

static void fault_arm(const char *env, int fd, const char *p,
                      int *slot_fd, char *mode_buf, int *budget) {
    const char *spec = getenv(env);
    char needle[256];
    const char *colon;
    size_t nlen;

    if (!spec) return;
    colon = strchr(spec, ':');
    if (!colon) return;
    nlen = (size_t)(colon - spec);
    if (nlen >= sizeof needle) return;
    memcpy(needle, spec, nlen);
    needle[nlen] = '\0';
    if (!strstr(p, needle)) return;
    snprintf(mode_buf, 16, "%s", colon + 1);
    *slot_fd = fd;
    *budget = atoi(mode_buf + 5) > 0 ? atoi(mode_buf + 5) : 0;
}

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

/* /proc/kallsyms and /proc/meminfo are exact-path remaps: a prefix rule
 * would swallow unrelated /proc files the host tests legitimately read,
 * and no rule at all lets the loaders read the HOST kernel's symbol
 * table and memory figures (kptr_restrict=2 masked it until now). */
static const char *remap(const char *path) {
    static char buf[1024];
    const char *r = root();
    if (!r) return path;
    if (!strncmp(path, "/sys/", 5) || !strncmp(path, "/proc/sys/", 10) ||
        !strncmp(path, "/proc/self/attr/", 16) ||
        !strncmp(path, "/data/local/tmp/", 16) ||
        !strcmp(path, "/proc/kallsyms") || !strcmp(path, "/proc/meminfo")) {
        snprintf(buf, sizeof buf, "%s%s", r, path);
        return buf;
    }
    return path;
}

static int ko_suffix(const char *p) {
    size_t n = strlen(p);
    return n >= 3 && !strcmp(p + n - 3, ".ko");
}

static int insmod_path(const char *p) {
    return !strcmp(p, "/vendor/bin/insmod") ||
           !strcmp(p, "/system/bin/insmod");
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

/* Same sink, caller-named file: affinity and non-module syscalls must
 * not shift the lines the FAKE_CAPTURE pins count and order. */
static void capture_write_to(const char *env_name, const char *s) {
    const char *cap = getenv(env_name);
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
        ko_suffix(p)) {
        static char swap[1024];
        snprintf(swap, sizeof swap, "%s/swap.ko", root() ? root() : ".");
        p = swap;
    }
    if (getenv("FAKE_KO_SWAP_LATE") && (flags & O_ACCMODE) == O_RDONLY &&
        ko_suffix(p)) {
        static int ko_opens;
        static char swap[1024];
        if (++ko_opens > 1) {
            snprintf(swap, sizeof swap, "%s/swap.ko", root() ? root() : ".");
            p = swap;
        }
    }
    if (getenv("FAKE_KO_PIN_MODE") &&
        !strcmp(getenv("FAKE_KO_PIN_MODE"), "reopenfail") &&
        (flags & O_ACCMODE) == O_RDONLY && ko_suffix(p)) {
        errno = EIO;
        return -1;
    }
    {
        int is_ko = ko_suffix(p);
        int fd = (flags & (O_CREAT | O_TMPFILE)) ? __real_open(p, flags, mode)
                                                 : __real_open(p, flags);
        if (fd >= 0 && is_ko && getenv("FAKE_KO_PIN_MODE")) {
            if ((flags & O_ACCMODE) == O_RDONLY) {
                ko_rdonly_fd = fd;
            } else if ((flags & O_ACCMODE) == O_RDWR) {
                ko_writer_fd = fd;
                /* A forked vendor child inherits the parent's rdonly fd
                 * number; the writer open can reuse it, and perturbing
                 * the writer's "before" snapshot by the same field would
                 * cancel the mismatch. Clear until the reopen. */
                ko_rdonly_fd = -1;
            }
        }
        if (fd >= 0) {
            const char *cfsub = getenv("FAKE_CLOSEFAIL_SUB");

            fault_arm("FAKE_WRITE_FAULT", fd, p, &fault_fd, fault_mode, &fault_budget);
            fault_arm("FAKE_READ_FAULT", fd, p, &rfault_fd, rfault_mode, &rfault_budget);
            if (cfsub && strstr(p, cfsub)) closefail_fd = fd;
            if (strstr(p, "/cpu") && strstr(p, "/online") &&
                !strstr(p, "cpu/online") &&
                (flags & O_ACCMODE) != O_RDONLY) {
                flip_fd = fd;
            }
            if (strstr(p, "/attr/current") &&
                (flags & O_ACCMODE) != O_RDONLY) {
                vendor_setcon_fd = fd;
            }
        }
        return fd;
    }
}

static ssize_t fopen_fail_read(void *cookie, char *buf, size_t size) {
    (void)cookie;
    (void)buf;
    (void)size;
    errno = EIO;
    return -1;
}

FILE *__wrap_fopen(const char *path, const char *mode) {
    const char *spec = getenv("FAKE_READ_FAULT");
    const char *p = remap(path);

    if (spec && mode && strchr(mode, 'r')) {
        const char *colon = strchr(spec, ':');
        if (colon && !strcmp(colon + 1, "fail")) {
            char needle[256];
            size_t nlen = (size_t)(colon - spec);
            if (nlen < sizeof needle) {
                static cookie_io_functions_t funcs = {
                    .read = fopen_fail_read,
                    .write = NULL,
                    .seek = NULL,
                    .close = NULL,
                };
                memcpy(needle, spec, nlen);
                needle[nlen] = '\0';
                if (strstr(p, needle) || strstr(path, needle)) {
                    return fopencookie(NULL, "r", funcs);
                }
            }
        }
    }
    return __real_fopen(p, mode);
}

int __wrap_stat(const char *path, struct stat *st) {
    if (strstr(path, "/sys/module/")) {
        if (marker_present()) {
            memset(st, 0, sizeof *st);
            st->st_mode = S_IFDIR | 0755;
            return 0;
        }
        errno = ENOENT;
        return -1;
    }
    return __real_stat(remap(path), st);
}

static const char *pin_mode(void) { return getenv("FAKE_KO_PIN_MODE"); }

int __wrap_fstat(int fd, struct stat *st) {
    const char *mode = pin_mode();
    int rc;

    if (mode && !strcmp(mode, "fstatfail") && fd == ko_writer_fd) {
        errno = EIO;
        return -1;
    }
    if (mode && !strcmp(mode, "afterfstatfail") && fd == ko_rdonly_fd) {
        errno = env_int("FAKE_KO_PIN_ERR", EIO);
        return -1;
    }
    rc = __real_fstat(fd, st);
    if (rc == 0 && mode && fd == ko_rdonly_fd) {
        if (!strcmp(mode, "dev")) {
            st->st_dev ^= 1;
        } else if (!strcmp(mode, "ino")) {
            st->st_ino++;
        } else if (!strcmp(mode, "size")) {
            st->st_size++;
        }
    }
    return rc;
}

static void close_clear_slots(int fd) {
    if (fd == closefail_fd) closefail_fd = -1;
    if (fd == ko_writer_fd) ko_writer_fd = -1;
    if (fd == ko_rdonly_fd) ko_rdonly_fd = -1;
    if (fd == fault_fd) fault_fd = -1;
    if (fd == rfault_fd) rfault_fd = -1;
    if (fd == flip_fd) flip_fd = -1;
    if (fd == vendor_setcon_fd) vendor_setcon_fd = -1;
}

int __wrap_close(int fd) {
    const char *mode = pin_mode();
    int fault_err = 0;

    if (mode && !strcmp(mode, "closefail") && fd == ko_writer_fd) {
        fault_err = EIO;
    } else if (fd == closefail_fd && closefail_fd >= 0) {
        fault_err = env_int("FAKE_CLOSEFAIL_ERR", EIO);
    }
    if (fault_err) {
        int rc = __real_close(fd);
        (void)rc;
        close_clear_slots(fd);
        errno = fault_err;
        return -1;
    }
    {
        int rc = __real_close(fd);
        if (rc == 0) close_clear_slots(fd);
        return rc;
    }
}

uid_t __wrap_getuid(void) {
    const char *v = getenv("FAKE_UID");

    return v ? (uid_t)atoi(v) : __real_getuid();
}

uid_t __wrap_geteuid(void) {
    const char *v = getenv("FAKE_EUID");

    return v ? (uid_t)atoi(v) : __real_geteuid();
}

static void cpu_aggregate_regen(void) {
    char agg[1024];
    char list[256];
    size_t pos = 0;
    int online[64];
    unsigned int cpu;
    int afd;

    for (cpu = 0; cpu < 64; cpu++) {
        char p[1024];
        int fd;
        char c = 0;
        ssize_t got;

        snprintf(p, sizeof p, "%s/sys/devices/system/cpu/cpu%u/online",
                 root() ? root() : ".", cpu);
        fd = __real_open(p, O_RDONLY);
        if (fd < 0) {
            online[cpu] = cpu == 0;
            continue;
        }
        got = __real_read(fd, &c, 1);
        __real_close(fd);
        online[cpu] = got == 1 && c == '1';
    }
    for (cpu = 0; cpu < 64;) {
        unsigned int start, end;
        if (!online[cpu]) {
            cpu++;
            continue;
        }
        start = cpu;
        while (cpu < 64 && online[cpu]) cpu++;
        end = cpu - 1;
        if (pos && pos + 1 < sizeof list) list[pos++] = ',';
        if (start == end) {
            pos += (size_t)snprintf(list + pos, sizeof list - pos, "%u",
                                    start);
        } else {
            pos += (size_t)snprintf(list + pos, sizeof list - pos, "%u-%u",
                                    start, end);
        }
        if (pos >= sizeof list) pos = sizeof list - 1;
    }
    snprintf(agg, sizeof agg, "%s/sys/devices/system/cpu/online",
             root() ? root() : ".");
    afd = __real_open(agg, O_WRONLY | O_TRUNC);
    if (afd >= 0) {
        if (pos == 0) {
            __real_write(afd, "\n", 1);
        } else {
            __real_write(afd, list, pos);
            __real_write(afd, "\n", 1);
        }
        __real_close(afd);
    }
}

ssize_t __wrap_write(int fd, const void *buf, size_t n) {
    ssize_t rc;

    if (fd >= 0 && fd == vendor_setcon_fd && buf && n >= 15) {
        const char *b = buf;
        size_t i;
        for (i = 0; i + 15 <= n; i++) {
            if (!memcmp(b + i, "vendor_modprobe", 15)) {
                vendor_setcon_done = 1;
                if (getenv("FAKE_VENDOR_SLEEP") && !vendor_sleep_done) {
                    struct timespec left = {3, 0};
                    vendor_sleep_done = 1;
                    while (nanosleep(&left, &left) != 0 && errno == EINTR) {
                    }
                }
                break;
            }
        }
    }
    if (fd == flip_fd && flip_fd >= 0) {
        const char *b = (const char *)buf;
        int valid = b && (n == 1 || (n == 2 && b[1] == '\n')) &&
                    (b[0] == '0' || b[0] == '1');
        if (!valid) {
            errno = EINVAL;
            return -1;
        }
    }
    if (fd == fault_fd && fault_fd >= 0) {
        if (!strcmp(fault_mode, "partial")) {
            return __real_write(fd, buf, n ? 1 : 0);
        }
        if (!strncmp(fault_mode, "eintr", 5)) {
            if (fault_budget > 0) {
                fault_budget--;
                errno = EINTR;
                return -1;
            }
        } else if (!strcmp(fault_mode, "fail")) {
            errno = EIO;
            return -1;
        } else if (!strcmp(fault_mode, "zero")) {
            return 0;
        }
    }
    if (fd == flip_fd && flip_fd >= 0 && n > 0 &&
        ((const char *)buf)[0] == '0' && getenv("FAKE_CPU_LIE")) {
        cpu_aggregate_regen();
        return (ssize_t)n;
    }
    rc = __real_write(fd, buf, n);
    if (rc > 0 && fd == flip_fd && flip_fd >= 0 && n > 0) {
        cpu_aggregate_regen();
        if (!vanish_done && getenv("FAKE_CPU_VANISH")) {
            char vp[1024];

            vanish_done = 1;
            snprintf(vp, sizeof vp, "%s/sys/devices/system/cpu/%s/online",
                     root() ? root() : ".", getenv("FAKE_CPU_VANISH"));
            unlink(vp);
        }
        if (!flip_done && ((const char *)buf)[0] == '0' &&
            getenv("FAKE_CPU_FLIP")) {
            flip_done = 1;
        }
        if (flip_done && getenv("FAKE_CPU_FLIP")) {
            const char *content = getenv("FAKE_CPU_FLIP");
            char agg[1024];
            int afd;

            snprintf(agg, sizeof agg,
                     "%s/sys/devices/system/cpu/online",
                     root() ? root() : ".");
            afd = __real_open(agg, O_WRONLY | O_TRUNC);
            if (afd >= 0) {
                __real_write(afd, content, strlen(content));
                __real_write(afd, "\n", 1);
                __real_close(afd);
            }
        }
    }
    return rc;
}

ssize_t __wrap_read(int fd, void *buf, size_t n) {
    if (getenv("FAKE_PIPE_READ_EINTR")) {
        struct stat st;

        if (pipe_read_budget < 0) {
            pipe_read_budget = env_int("FAKE_PIPE_READ_EINTR", 0);
        }
        if (pipe_read_budget > 0 && __real_fstat(fd, &st) == 0 &&
            S_ISFIFO(st.st_mode)) {
            pipe_read_budget--;
            errno = EINTR;
            return -1;
        }
    }
    if (fd == rfault_fd && rfault_fd >= 0) {
        if (!strcmp(rfault_mode, "partial")) {
            return __real_read(fd, buf, n ? 1 : 0);
        }
        if (!strncmp(rfault_mode, "eintr", 5)) {
            if (rfault_budget > 0) {
                rfault_budget--;
                errno = EINTR;
                return -1;
            }
        } else if (!strcmp(rfault_mode, "fail")) {
            errno = EIO;
            return -1;
        } else if (!strcmp(rfault_mode, "zero")) {
            return 0;
        }
    }
    return __real_read(fd, buf, n);
}

void *__wrap_mmap(void *addr, size_t len, int prot, int flags, int fd,
                  off_t off) {
    char line[160];
    void *result = __real_mmap(addr, len, prot, flags, fd, off);
    snprintf(line, sizeof line,
             "mmap len=%zu prot=%d flags=%d fd=%d off=%ld addr=%p\n",
             len, prot, flags, fd, (long)off, result);
    capture_write_to("FAKE_SYSCALL_FILE", line);
    return result;
}

int __wrap_sched_setaffinity(pid_t pid, size_t size, const cpu_set_t *set) {
    char line[256];
    int n = snprintf(line, sizeof line, "affinity pid=%d size=%zu cpus=",
                     (int)pid, size);
    size_t cpu;

    for (cpu = 0; cpu < CPU_SETSIZE && n > 0 &&
                  (size_t)n < sizeof line - 8; cpu++) {
        if (CPU_ISSET(cpu, set)) {
            n += snprintf(line + n, sizeof line - (size_t)n, "%s%zu",
                          n > 0 && line[n - 1] != '=' ? "," : "", cpu);
        }
    }
    if (n > 0 && (size_t)n < sizeof line - 1) {
        line[n++] = '\n';
        line[n] = '\0';
    }
    capture_write_to("FAKE_AFFINITY_FILE", line);
    if (pid != 0 && pid != getpid()) {
        errno = ESRCH;
        return -1;
    }
    {
        int any = 0;
        size_t i;
        for (i = 0; i < CPU_SETSIZE; i++) {
            if (set && CPU_ISSET(i, set)) {
                any = 1;
                break;
            }
        }
        if (!any) {
            errno = EINVAL;
            return -1;
        }
    }
    if (getenv("FAKE_AFFINITY_ERR")) {
        errno = env_int("FAKE_AFFINITY_ERR", EPERM);
        return -1;
    }
    return 0;
}

__attribute__((weak)) pid_t __wrap_fork(void) {
    fork_count++;
    /* First fork == step-3 fork: steps 1-2 never fork, and the step-4
     * fork in the same parent is the second call. */
    if (getenv("FAKE_STEP3_FORK_FAIL") && fork_count == 1) {
        errno = EAGAIN;
        return -1;
    }
    return __real_fork();
}

int __wrap_execve(const char *path, char *const argv[], char *const envp[]) {
    char line[1024];
    int n = snprintf(line, sizeof line, "exec path=%s argv=", path);
    int i;

    for (i = 0; argv && argv[i] && n > 0 && (size_t)n < sizeof line - 2; i++) {
        n += snprintf(line + n, sizeof line - (size_t)n, "%s%s",
                      i ? "," : "", argv[i]);
    }
    if (n > 0 && (size_t)n < sizeof line - 8) {
        n += snprintf(line + n, sizeof line - (size_t)n, " envp=");
        for (i = 0; envp && envp[i] && n > 0 &&
                    (size_t)n < sizeof line - 2; i++) {
            n += snprintf(line + n, sizeof line - (size_t)n, "%s%s",
                          i ? "," : "", envp[i]);
        }
    }
    if (n > 0 && (size_t)n < sizeof line - 1) {
        line[n++] = '\n';
        line[n] = '\0';
    }
    capture_write_to("FAKE_SYSCALL_FILE", line);
    if (getenv("FAKE_INSMOD_FLOOD") && insmod_path(path)) {
        char chunk[1024];
        int left = 200 * 1024;

        memset(chunk, 'x', sizeof chunk);
        while (left > 0) {
            ssize_t w = __real_write(STDOUT_FILENO, chunk, sizeof chunk);

            if (w < 0 && errno == EINTR) continue;
            if (w <= 0) break;
            left -= (int)w;
        }
    }
    if (getenv("FAKE_INSMOD_SLEEP") && insmod_path(path)) {
        /* Hold the insmod child at execve (after its capture line):
         * the step-4 parent-death case kills the loader here and
         * asserts the marker never lands. */
        struct timespec left = {3, 0};

        while (nanosleep(&left, &left) != 0 && errno == EINTR) {
        }
    }
    if (getenv("FAKE_INSMOD_SIGNAL_AFTER_LOAD") && insmod_path(path)) {
        /* Loaded first, then killed: SIGKILL by default (cannot be
         * caught/blocked); SIG_DFL reset keeps any signo WIFSIGNALED. */
        int sig = env_int("FAKE_INSMOD_SIGNAL", SIGKILL);
        marker_set();
        signal(sig, SIG_DFL);
        raise(sig);
        _exit(126); /* a blocked/ignored signal must not look like success */
    }
    if (getenv("FAKE_INSMOD_SIGNAL") && insmod_path(path)) {
        raise(env_int("FAKE_INSMOD_SIGNAL", SIGKILL));
        _exit(126); /* a blocked/ignored signal must not look like success */
    }
    if (getenv("FAKE_INSMOD_EXIT") && insmod_path(path)) {
        _exit(env_int("FAKE_INSMOD_EXIT", 1));
    }
    if (getenv("FAKE_INSMOD_FAILS") && insmod_path(path)) {
        /* Failing prefix across the child's execve attempts (file-backed
         * like .finit-count): FAKE_INSMOD_ERRNO says with what. */
        char p[1024];
        char buf[32] = {0};
        int count = 0;
        int fd;
        if (root()) {
            snprintf(p, sizeof p, "%s/.insmod-count", root());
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
            }
        }
        if (count <= env_int("FAKE_INSMOD_FAILS", 0)) {
            errno = env_int("FAKE_INSMOD_ERRNO", ENOENT);
            return -1;
        }
    }
    if (getenv("FAKE_INSMOD_OK") && insmod_path(path)) {
        marker_set();
        _exit(0);
    }
    /* Never fall through to the real execve: a host /vendor/bin/insmod
     * (or any other path the loaders name) must not run. ENOENT is what
     * a phone without that insmod reports, and load.c retries the
     * second path on exactly that. */
    errno = ENOENT;
    return -1;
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
        char tail[32];
        snprintf(head, sizeof head, "finit accmode=%d params=", acc);
        capture_write(head);
        capture_write(params ? params : "(null)");
        snprintf(tail, sizeof tail, " flags=%ld\n", a3);
        capture_write(tail);
        /* finit-validation */
        if ((a3 & ~7L) != 0) {
            errno = EINVAL;
            return -1;
        }
        {
            struct stat fst;
            if (__real_fstat(fd, &fst) != 0) return -1;
            if (!S_ISREG(fst.st_mode) || fst.st_size <= 0) {
                errno = EINVAL;
                return -1;
            }
        }
        if (acc != O_RDONLY) {
            errno = ETXTBSY;
            return -1;
        }
        /* /finit-validation */
        if (vendor_setcon_done && getenv("FAKE_STEP3_SIGNAL")) {
            /* Step-3 child: setcon already ran, marker not yet set. */
            int sig = env_int("FAKE_STEP3_SIGNAL", SIGKILL);
            signal(sig, SIG_DFL);
            raise(sig);
            _exit(126);
        }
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
        char hex[40] = "";
        const unsigned char *img = (const unsigned char *)a1;
        unsigned long i;

        for (i = 0; i < len && i < 16; i++) {
            snprintf(hex + 2 * i, sizeof hex - 2 * i, "%02x", img[i]);
        }
        snprintf(head, sizeof head, "init len=%lu params=", len);
        capture_write(head);
        capture_write(params ? params : "(null)");
        capture_write(" head=");
        capture_write(hex);
        capture_write("\n");
        if (len < 4 || memcmp(img, "\177ELF", 4) != 0) {
            errno = ENOEXEC;
            return -1;
        }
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
        if (!marker_present()) {
            errno = ENOENT;
            return -1;
        }
        marker_clear();
        return 0;
    }
    if (n == SYS_syslog) {
        char *buf = (char *)a2;
        long len = a3;
        const char *file = getenv("FAKE_SYSLOG_FILE");
        char line[64];
        snprintf(line, sizeof line, "syslog type=%ld len=%ld\n", a1, len);
        capture_write_to("FAKE_SYSCALL_FILE", line);
        if (len < 0) {
            errno = EINVAL;
            return -1;
        }
        if (len == 0) return 0;
        if (file) {
            int fd = __real_open(file, O_RDONLY);
            ssize_t got;
            if (fd < 0) return -1;
            got = read(fd, buf, (size_t)len);
            if (got < 0) {
                int e = errno;
                close(fd);
                errno = e;
                return -1;
            }
            close(fd);
            if (got == 0) errno = 0;
            return got;
        }
        errno = env_int("FAKE_SYSLOG_ERR", EPERM);
        return -1;
    }
    /* Never fall through to the real syscall table: the loaders only
     * issue the four numbers handled above, so anything else reaching
     * here is a host-test bug, and ENOSYS says so without asking the
     * host kernel to do it. */
    {
        char line[64];
        snprintf(line, sizeof line, "syscall n=%ld\n", n);
        capture_write_to("FAKE_SYSCALL_FILE", line);
    }
    errno = ENOSYS;
    return -1;
}
