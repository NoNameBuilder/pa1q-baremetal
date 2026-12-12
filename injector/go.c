/*
 * pa1qgo: the late-load loader.
 *
 * Maps the inputs read-only, hands their addresses and lengths to
 * pa1q_handoff.ko as module parameters, and loads the module in this process.
 * init_module then runs in this process's context, so the module can
 * copy_from_user the buffers before this process returns (it never does when
 * the handoff is armed).
 *
 *   pa1qgo --image kernel.macho --adt pa1q.adt                  # dry run
 *   pa1qgo --image kernel.macho --adt pa1q.adt --go             # the jump
 *
 * Dry run: the module lays the window out in a scratch buffer, prints the
 * addresses and every check, and unloads. Nothing is written over live RAM and
 * no CPU is parked.
 *
 * --go: this loader powers the other CPUs off through sysfs (the kernel's
 * own device_offline -> cpu_down -> PSCI CPU_OFF path), the module verifies
 * one CPU is left and refuses otherwise, writes the window, and branches to
 * the stub. The phone is XNU's from that point; only a reboot comes back.
 *
 * The loader does not exec: a module's init runs in the process that called
 * init_module, and that process's mm must still hold the buffers. A fork is
 * safe (the child shares the pages copy-on-write), so the last resort is the
 * probe's trick: set the child's SELinux label to vendor_modprobe and load
 * from there.
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>
#include <sched.h>
#include <signal.h>

#include "go_img.h"
#include "params.h"
#include "../window/pa1q_video.h"

#define MOD_NAME "pa1q_handoff"
#define KO_PATH "/data/local/tmp/pa1q_handoff.ko"

// Closes the writer fd and reopens KO_PATH read-only for finit_module.
// kernel_read_file() deny_write_access()s the inode, so finit_module on a
// still-open O_RDWR fd fails ETXTBSY (proven in harness/linux boot logs);
// the same fd cannot be finit'ed. The reopen is pinned by fstat: dev+ino
// must match the file just written and size must be want_len, so a path
// swapped for a different file in between is refused, not loaded.
// ponytail: an in-place rewrite of the same inode in the close/reopen gap
// is not excluded; the file is loader-owned 0644, upgrade only if the
// directory gains other writers. Takes ownership of wfd (closed always).
static int ko_read_fd(int wfd, size_t want_len)
{
    struct stat before, after;
    int error = 0;

    if (fstat(wfd, &before) != 0) {
        error = errno;
    }
    if (close(wfd) != 0 && !error) {
        error = errno;
    }
    if (error) {
        errno = error;
        return -1;
    }
    int fd = open(KO_PATH, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) {
        return -1;
    }
    error = EIO;
    if (fstat(fd, &after) == 0 &&
        after.st_dev == before.st_dev && after.st_ino == before.st_ino &&
        after.st_size == (off_t)want_len) {
        return fd;
    }
    if (fstat(fd, &after) != 0) {
        error = errno;
    }
    close(fd);
    errno = error;
    return -1;
}
#define CTX_VENDOR "u:r:vendor_modprobe:s0"

struct input {
    const char *path;
    void *base;
    size_t len;
};

static void usage(const char *program)
{
    fprintf(stderr,
            "usage: %s --image FILE --adt FILE [options]\n"
            "\n"
            "  --trust FILE        trust cache the tree names\n"
            "  --ramdisk FILE      dense ramdisk the tree names\n"
            "  --window ADDR       force a 2 MiB aligned window base\n"
            "  --ram-end ADDR      DRAM end (default: the kernel's System RAM)\n"
            "  --fb ADDR           framebuffer physical address to paint; only\n"
            "                      an address named here is written (default:\n"
            "                      none -- the tree's splash region is never\n"
            "                      painted, the display driver owns it)\n"
            "  --fb-pid N --fb-va ADDR\n"
            "                      resolve the framebuffer from a live mapping\n"
            "                      of process N (one physically contiguous\n"
            "                      run required; exclusive with --fb)\n"
            "  --fb-row N --fb-width N --fb-height N [--fb-depth N]\n"
            "  --cmdline STR       boot-args (default debug=0x14e)\n"
            "  --go                power the other CPUs off and enter the stub\n"
            "  --linux             Linux payload mode: --image is an arm64\n"
            "                      Image or a PA1QLIN1 packed blob (the\n"
            "                      linux/pack.py format)\n"
            "  --dtb FILE          device tree for a raw --linux Image;\n"
            "                      forbidden with a packed blob and in XNU\n"
            "                      mode. Milestone 1: the payload is\n"
            "                      validated, then refused -- the handoff\n"
            "                      module has no linux entry yet\n"
            "  --bar               paint the --fb region and return; no window,\n"
            "                      no CPU parked, no jump (no reboot)\n"
            "  --kick              after each painted frame, flush the DPU pipes\n"
            "                      so the command-mode panel re-fetches it\n"
            "  --wdt N             before the branch, call the Gunyah watchdog\n"
            "                      SMC (N=1, the default) or skip it (N=0). A\n"
            "                      platform without Gunyah traps the SMC, so\n"
            "                      the QEMU go harness passes 0\n"
            "  --kln-idmap ADDR --kln-clean ADDR [--kln-font ADDR]\n"
            "  [--kln-random ADDR]\n"
            "                      pass the kernel symbol addresses the\n"
            "                      module needs, so it skips the kprobe (the dry\n"
            "                      run prints them; /proc/kallsyms may hide them)\n",
            program);
}

static int read_input(const char *path, struct input *input)
{
    struct stat st;
    int fd = open(path, O_RDONLY | O_CLOEXEC);

    if (fd < 0) {
        fprintf(stderr, "%s: %s\n", path, strerror(errno));
        return -1;
    }
    if (fstat(fd, &st) != 0) {
        fprintf(stderr, "%s: %s\n", path, strerror(errno));
        close(fd);
        return -1;
    }
    if (st.st_size <= 0) {
        fprintf(stderr, "%s: not a file with bytes\n", path);
        close(fd);
        return -1;
    }
    input->path = path;
    input->len = (size_t)st.st_size;
    input->base = mmap(NULL, input->len, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (input->base == MAP_FAILED) {
        fprintf(stderr, "%s: mmap: %s\n", path, strerror(errno));
        input->base = NULL;
        return -1;
    }
    return 0;
}

static unsigned long number(const char *text)
{
    char *end;
    unsigned long value;

    // A malformed value used to become 0 silently: --wdt x left the watchdog
    // armed and --fb x jumped with no framebuffer. Refuse at the parser.
    // Leading space counts as malformed too: strtoul skips it, so " -1" would
    // negate to a huge value and " 0" would silently skip the watchdog.
    errno = 0;
    value = strtoul(text, &end, 0);
    if (text[0] == '\0' || text[0] == '-' || text[0] == '+' ||
        isspace((unsigned char)text[0]) || *end != '\0' || errno != 0) {
        fprintf(stderr, "pa1qgo: not a number: %s\n", text);
        exit(2);
    }
    return value;
}

// Decimal-only twin for the geometry/pid/wdt values: number()'s base 0 reads
// a leading zero as octal, so --fb-pid 0100 named pid 64 and --fb-row 04352
// pitched the frame 2282 bytes. Addresses keep number(); these are counts.
static unsigned long number_dec(const char *text)
{
    char *end;
    unsigned long value;

    errno = 0;
    value = strtoul(text, &end, 10);
    if (text[0] == '\0' || text[0] == '-' || text[0] == '+' ||
        isspace((unsigned char)text[0]) || *end != '\0' || errno != 0) {
        fprintf(stderr, "pa1qgo: not a decimal number: %s\n", text);
        exit(2);
    }
    return value;
}

static int is_loaded(void)
{
    struct stat st;

    return stat("/sys/module/" MOD_NAME, &st) == 0;
}

static int read_text(const char *path, char *buf, size_t n)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    ssize_t done = 0;

    if (fd < 0) {
        return -1;
    }
    // Loop like load.c's read_file: one read() can short-read a proc file
    // or die on EINTR, which dropped the rest of meminfo or read back as
    // a missing SELinux context in the refusal diagnostics.
    while ((size_t)done + 1 < n) {
        ssize_t step = read(fd, buf + done, n - 1 - (size_t)done);

        if (step < 0 && errno == EINTR) {
            continue;
        }
        if (step < 0) {
            // A read error is not EOF: returning success with whatever
            // partial bytes landed made describe() print an empty context
            // instead of "?", and would have printed truncated meminfo.
            close(fd);
            return -1;
        }
        if (step == 0) {
            break;
        }
        done += step;
    }
    close(fd);
    buf[done] = 0;
    while (done > 0 && (buf[done - 1] == '\n' || buf[done - 1] == '\r')) {
        buf[--done] = 0;
    }
    return 0;
}

static void describe(char *out, size_t n)
{
    char ctx[128] = "?";
    char disabled[32] = "?";

    if (read_text("/proc/self/attr/current", ctx, sizeof ctx) != 0 ||
        ctx[0] == '\0') {
        strcpy(ctx, "?");
    }
    if (read_text("/proc/sys/kernel/modules_disabled", disabled,
                  sizeof disabled) != 0 || disabled[0] == '\0') {
        strcpy(disabled, "?");
    }
    snprintf(out, n, "uid=%d euid=%d ctx=%s modules_disabled=%s",
             (int)getuid(), (int)geteuid(), ctx, disabled);
}

static int write_text(const char *path, const char *text)
{
    size_t len = strlen(text);
    size_t done = 0;
    int fd = open(path, O_WRONLY | O_CLOEXEC);

    if (fd < 0) {
        return -errno;
    }
    // One write is the norm for these tiny proc/sysfs strings, but an
    // EINTR or short write must not read back as a failed cpu toggle.
    while (done < len) {
        ssize_t step = write(fd, text + done, len - done);

        if (step < 0 && errno == EINTR) {
            continue;
        }
        if (step < 0) {
            int error = errno;

            close(fd);
            return error ? -error : -EIO;
        }
        if (step == 0) {
            close(fd);
            return -EIO;
        }
        done += (size_t)step;
    }
    if (close(fd) != 0) {
        // Preserve the close errno: reclaim()/cpu_set_online print
        // strerror(-status), so collapsing to EIO hid EPERM/EBUSY/EROFS.
        return errno ? -errno : -EIO;
    }
    return 0;
}

static void meminfo(const char *tag)
{
    char buf[8192];
    char *line;
    char *save = NULL;

    if (read_text("/proc/meminfo", buf, sizeof buf) != 0) {
        return;
    }
    printf("pa1qgo: %s", tag);
    for (line = strtok_r(buf, "\n", &save); line != NULL;
         line = strtok_r(NULL, "\n", &save)) {
        if (!strncmp(line, "MemFree:", 8) ||
            !strncmp(line, "MemAvailable:", 13) ||
            !strncmp(line, "CmaFree:", 8)) {
            printf(" %s", line);
        }
    }
    printf("\n");
}

// A dry run returns the bytes it took (the image plus headroom) to the buddy
// as order-0 pages, and Android keeps allocating. Compact and free page cache
// before the scan so the wet run does not need a fresh boot (and a fresh
// temporary root).
static void reclaim(void)
{
    int cache;
    int compact;

    sync();
    cache = write_text("/proc/sys/vm/drop_caches", "3\n");
    compact = write_text("/proc/sys/vm/compact_memory", "1\n");
    printf("pa1qgo: reclaim: drop_caches %s, compact_memory %s\n",
           cache ? strerror(-cache) : "ok",
           compact ? strerror(-compact) : "ok");
    meminfo("memory after:");
}

static int write_all(int fd, const void *buf, size_t len)
{
    size_t done = 0;

    while (done < len) {
        ssize_t step = write(fd, (const char *)buf + done, len - done);

        if (step < 0 && errno == EINTR) {
            continue;
        }
        if (step <= 0) {
            return -1;
        }
        done += (size_t)step;
    }
    return 0;
}

// The probe's last resort: a child that switches to vendor_modprobe and loads
// the module there. fork keeps this mm, so the parameter pointers stay valid.
// The child's errno travels back over a pipe, not the exit code: exit codes
// are 8 bits, so an errno at or past 128 (EKEYREJECTED, a signature refusal)
// collapsed to exit 1 and read back as EPERM, and the setup failures lost
// their errno entirely (an ENOSPC on the module write reported as EPERM).
static int load_as_vendor(const void *image, size_t image_len, const char *params)
{
    int pipefd[2];
    pid_t pid;
    int status = 0;
    int child_error = 0;
    size_t got = 0;

    if (pipe(pipefd) < 0) {
        return -errno;
    }
    pid_t parent_pid = getpid();
    pid = fork();
    if (pid < 0) {
        close(pipefd[0]);
        close(pipefd[1]);
        return -errno;
    }
    if (pid == 0) {
        int fd;
        int error;

        close(pipefd[0]);
        // A SIGTERM/timeout kills this loader (its handler restores the
        // CPUs and exits) but must not orphan the vendor child into
        // loading the module after the operator aborted: PDEATHSIG
        // kills the child with the parent, and the getppid recheck
        // closes the die-between-fork-and-prctl window. The parent pid
        // is this process's own getpid() read before the fork (in the
        // child, getpid() is the child itself).
        (void)!prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() != parent_pid) {
            _exit(1);
        }
        // ponytail: report-then-exit; the parent reads one int after waitpid.
#define VENDOR_FAIL(e) do { \
        int v = (e); \
        (void)!write(pipefd[1], &v, sizeof v); \
        _exit(1); \
    } while (0)
        // O_NOFOLLOW: a pre-planted symlink at KO_PATH must not redirect
        // the truncate/write onto its target. finit_module needs a
        // read-only fd (deny_write_access), so ko_read_fd closes the
        // writer and reopens pinned by dev+ino+size.
        fd = open(KO_PATH,
                  O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0644);
        if (fd < 0) {
            VENDOR_FAIL(errno);
        }
        // Write the image here, in this context: the parent reaches this
        // fallback exactly when its own finit_module was refused, and its
        // KO_PATH write may not have landed either. Opening the existing
        // file would load a stale or partial module under this name.
        if (write_all(fd, image, image_len) != 0) {
            VENDOR_FAIL(errno);
        }
        fd = ko_read_fd(fd, image_len);
        if (fd < 0) {
            VENDOR_FAIL(errno);
        }
        // write_text loops EINTR/short writes; the single write() here made
        // an interrupted last-resort load report its own setup failure.
        error = write_text("/proc/self/attr/current", CTX_VENDOR);
        if (error != 0) {
            VENDOR_FAIL(-error);
        }
        if (syscall(SYS_finit_module, fd, params, 0) != 0) {
            error = errno;
            close(fd);
            // Pass the kernel's errno back so the caller can tell EBUSY
            // (no window) from a real refusal and retry.
            VENDOR_FAIL(error);
        }
        close(fd);
        _exit(0);
    }
    close(pipefd[1]);
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            close(pipefd[0]);
            return -errno;
        }
    }
    while (got < sizeof child_error) {
        ssize_t step = read(pipefd[0], (char *)&child_error + got,
                            sizeof child_error - got);

        if (step < 0 && errno == EINTR) {
            continue;
        }
        if (step <= 0) {
            break;
        }
        got += (size_t)step;
    }
    close(pipefd[0]);
    if (got == sizeof child_error && child_error > 0) {
        return WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : -child_error;
    }
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) {
        return 0;
    }
    return -EPERM;
}

static int load_module(const void *image, size_t image_len, const char *params)
{
    int fd;
    int error;
    long result;

    // finit_module from this process: the parameter pointers are this mm's.
    // Only try it when the whole image landed in KO_PATH; a short write would
    // make the kernel load a stale or truncated module under this name.
    // O_NOFOLLOW on both opens: no symlink redirect onto a pre-planted
    // target, and ko_read_fd pins the reopen to the written inode.
    fd = open(KO_PATH,
              O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0644);
    if (fd >= 0) {
        if (write_all(fd, image, image_len) != 0) {
            close(fd);
            fd = -1;
        } else {
            fd = ko_read_fd(fd, image_len);
        }
    }
    if (fd >= 0) {
        errno = 0;
        result = syscall(SYS_finit_module, fd, params, 0);
        error = errno;
        close(fd);
        if (result == 0) {
            return 0;
        }
        // ETXTBSY is file state (a writer still holds KO_PATH), not a
        // verdict on the image: init_module from memory bypasses the
        // file entirely, so it falls through like load.c's ladder.
        if (error != EPERM && error != EACCES && error != ENOENT &&
            error != ENOSYS && error != ETXTBSY) {
            return -error;
        }
    }
    // init_module(image, params): same process, same mm, no file needed.
    errno = 0;
    result = syscall(SYS_init_module, image, (unsigned long)image_len, params);
    error = errno;
    if (result == 0) {
        return 0;
    }
    if (error != EPERM && error != EACCES) {
        return -error;
    }
    return load_as_vendor(image, image_len, params);
}

// Read the four addresses from /proc/kallsyms. The module needs
// kallsyms_lookup_name (not exported) only because these are not exported; if
// the addresses are readable here, it can skip the kprobe, which patches
// kernel text through stop_machine(). Addresses are hidden (all zero) when
// kptr_restrict says so; then all stay zero and the module falls back.
static void read_kallsyms(struct handoff_params *p)
{
    static const char *const want[4] = {
        "trans_pgd_idmap_page",
        "dcache_clean_inval_poc",
        "font_vga_8x16",
        "get_random_bytes",
    };
    unsigned long got[4] = {0, 0, 0, 0};
    char line[512];
    FILE *file;
    int i;

    file = fopen("/proc/kallsyms", "r");
    if (!file) {
        return;
    }
    while (fgets(line, sizeof line, file)) {
        unsigned long address;
        char type;
        char name[256];

        if (sscanf(line, "%lx %c %255s", &address, &type, name) != 3) {
            continue;
        }
        for (i = 0; i < 4; i++) {
            if (!got[i] && strcmp(name, want[i]) == 0) {
                got[i] = address;
            }
        }
    }
    // A read error is not EOF: discard the partial table and let the module
    // fall back to its kprobe rather than replay a half-filled set.
    if (ferror(file)) {
        fclose(file);
        return;
    }
    fclose(file);
    // The seed source is independent of the replay pair: keep it
    // even when kallsyms hides those, so a replay never has to fall back to
    // the tree's host-generated seed.
    if (!p->kln_random) {
        p->kln_random = got[3];
    }
    if (!got[0] || !got[1]) {
        return;
    }
    // Command-line values win; this fills the rest, including get_random_bytes
    // on a replay that names only the other symbols.
    if (!p->kln_idmap) {
        p->kln_idmap = got[0];
    }
    if (!p->kln_clean) {
        p->kln_clean = got[1];
    }
    if (!p->kln_font) {
        p->kln_font = got[2];
    }
}

// Power off every CPU but the first online one, through the kernel's own
// sysfs hotplug interface: drivers/base/core.c online_store() is
// device_offline(), i.e. remove_cpu()'s path (device_offline -> cpu_down ->
// migrate tasks/IRQs -> PSCI CPU_OFF), with the result returned to this
// process instead of BUG_ON inside the module. This process is pinned to
// the surviving CPU first, so the writes never run on a CPU going away.
// A failure puts back every CPU this call took down and refuses the load;
// the module independently refuses the jump unless exactly one CPU is
// online, so a loader that skipped this (direct insmod) cannot jump either.
#define PA1Q_CPU_DIR "/sys/devices/system/cpu"
#define PA1Q_MAX_CPU 64
static unsigned int offlined_cpus[PA1Q_MAX_CPU];
static int offlined_count;

static int cpu_set_online(unsigned int cpu, int on)
{
    char path[64];
    char value[2] = {on ? '1' : '0', '\0'};

    snprintf(path, sizeof path, PA1Q_CPU_DIR "/cpu%u/online", cpu);
    // write_text loops EINTR/short writes: a single write() here made a
    // signal landing during the offline sweep read as a refused hotplug,
    // restoring every CPU and aborting a load that would have worked.
    return write_text(path, value);
}

static void online_restore(void)
{
    while (offlined_count > 0) {
        unsigned int cpu = offlined_cpus[--offlined_count];
        int status = cpu_set_online(cpu, 1);

        if (status) {
            fprintf(stderr, "pa1qgo: could not bring cpu%u back (%s)\n", cpu,
                    strerror(-status));
        }
    }
}

static void die_restore(int sig)
{
    // Signal death after the offline sweep must not strand cores
    // offline until reboot. online_restore is not strictly
    // async-signal-safe; the alternative is stranded CPUs.
    online_restore();
    _exit(128 + sig);
}

static int offline_others(void)
{
    char path[sizeof PA1Q_CPU_DIR + 32];
    char online[64];
    unsigned int primary;
    unsigned int cpu;
    cpu_set_t set;
    FILE *file;
    size_t length;
    int status;

    snprintf(path, sizeof path, PA1Q_CPU_DIR "/online");
    file = fopen(path, "r");
    if (!file) {
        fprintf(stderr, "pa1qgo: cannot read %s: %s (sysfs mounted?)\n", path,
                strerror(errno));
        return -1;
    }
    length = fread(online, 1, sizeof online - 1, file);
    fclose(file);
    online[length] = '\0';
    if (sscanf(online, "%u", &primary) != 1 || primary >= PA1Q_MAX_CPU) {
        fprintf(stderr, "pa1qgo: cannot parse %s (%s)\n", path, online);
        return -1;
    }
    CPU_ZERO(&set);
    CPU_SET(primary, &set);
    if (sched_setaffinity(0, sizeof set, &set) != 0) {
        fprintf(stderr, "pa1qgo: cannot pin to cpu%u: %s\n", primary,
                strerror(errno));
        return -1;
    }
    for (cpu = 0; cpu < PA1Q_MAX_CPU; cpu++) {
        char one[4] = {0};
        int fd;

        if (cpu == primary) {
            continue;
        }
        snprintf(path, sizeof path, PA1Q_CPU_DIR "/cpu%u/online", cpu);
        fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
            continue; /* no such CPU */
        }
        {
            ssize_t got;

            do {
                got = read(fd, one, sizeof one - 1);
            } while (got < 0 && errno == EINTR);
            if (got <= 0) {
                // Error or EOF: the CPU's state is unknown. Writing 0 here
                // and recording it as ours could power a CPU back on at
                // restore that was never online. Refuse the sweep instead.
                fprintf(stderr, "pa1qgo: cannot read %s: %s\n", path,
                        got < 0 ? strerror(errno) : "empty");
                close(fd);
                online_restore();
                return -1;
            }
            if (one[0] == '0') {
                close(fd);
                continue; /* already off; not ours to bring back */
            }
        }
        close(fd);
        status = cpu_set_online(cpu, 0);
        if (status) {
            fprintf(stderr, "pa1qgo: cannot power off cpu%u: %s\n", cpu,
                    strerror(-status));
            // The write may have landed and only close() failed: this
            // CPU is then already off but not yet in the restore list,
            // and leaving it off strands a core. The pre-read proved
            // the CPU was online, so recording it for restore is safe
            // whether the write landed or not (device_online is
            // idempotent for an already-online CPU). A readback gate
            // missed the readback-open-failed case and stranded it.
            if (offlined_count < PA1Q_MAX_CPU) {
                offlined_cpus[offlined_count++] = cpu;
            }
            online_restore();
            return -1;
        }
        // Guard like the error path above: retry sweeps re-enter
        // without draining offlined_count, so duplicates could
        // overflow the 64-entry array on many-CPU machines.
        if (offlined_count < PA1Q_MAX_CPU) {
            offlined_cpus[offlined_count++] = cpu;
        }
        printf("pa1qgo: cpu%u off\n", cpu);
    }
    {
        char want[16];

        snprintf(want, sizeof want, "%u\n", primary);
        file = fopen(PA1Q_CPU_DIR "/online", "r");
        length = file ? fread(online, 1, sizeof online - 1, file) : 0;
        if (file) {
            fclose(file);
        }
        online[length] = '\0';
        if (strcmp(online, want) != 0) {
            fprintf(stderr, "pa1qgo: still online: %s (want %s)", online, want);
            online_restore();
            return -1;
        }
    }
    return 0;
}

/* --- Linux payload shapes (Milestone 1, loader side) -------------------
 *
 * Two accepted shapes for --image under --linux:
 *   raw: an arm64 Image (magic "ARM\x64" at offset 0x38) plus a separate
 *        --dtb file (FDT). Entry is the Image base; x0 is the DTB.
 *   packed blob: linux/pack.py's PA1QLIN1 format (128-byte little-endian
 *        header): header_size@8, version@12, image_offset@16,
 *        image_size@24, image_text_offset@32, image_span@40,
 *        dtb_offset@48, dtb_size@56, initrd_offset@64, initrd_size@72,
 *        total_size@80, align@88. Ranges are 8-aligned, inside the
 *        file, clear of the header and pairwise disjoint; the stored
 *        Image and DTB are re-checked (magic, text_offset, FDT limits)
 *        the way pack.py --verify checks them. The DTB lives inside
 *        the blob; --dtb refused.
 * An XNU macho (either byte order) is refused by name in both shapes.
 * Returns 0 when the shape is sound (and prints one summary line). */
static uint32_t get_be32(const unsigned char *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static uint32_t get_le32(const unsigned char *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t get_le64(const unsigned char *p)
{
    return (uint64_t)get_le32(p) | ((uint64_t)get_le32(p + 4) << 32);
}

static int fdt_check(const unsigned char *base, size_t len, const char *path)
{
    uint32_t total;
    uint32_t version;

    if (len < 40) {
        fprintf(stderr, "pa1qgo: %s is %zu bytes; an FDT header needs 40\n",
                path, len);
        return -1;
    }
    if (get_be32(base) != 0xd00dfeed) {
        fprintf(stderr, "pa1qgo: %s is not an FDT (bad magic)\n", path);
        return -1;
    }
    total = get_be32(base + 4);
    if (total > 2 * 1024 * 1024) {
        fprintf(stderr,
                "pa1qgo: %s FDT totalsize %u exceeds the 2 MiB boot limit\n",
                path, total);
        return -1;
    }
    if (total < 40 || total > len) {
        fprintf(stderr,
                "pa1qgo: %s FDT totalsize %u is outside its %zu bytes\n",
                path, total, len);
        return -1;
    }
    version = get_be32(base + 20);
    if (version < 16) {
        fprintf(stderr, "pa1qgo: %s FDT version %u predates v16\n",
                path, version);
        return -1;
    }
    return 0;
}

static int blob_range(const char *what, uint64_t off, uint64_t len,
                      uint64_t total, uint64_t min_off)
{
    if (len == 0 || off < min_off || (off & 7) || off > total ||
        len > total - off) {
        fprintf(stderr,
                "pa1qgo: packed blob %s range +%llu+%llu is outside the %llu-byte file or unaligned\n",
                what, (unsigned long long)off, (unsigned long long)len,
                (unsigned long long)total);
        return -1;
    }
    return 0;
}

static int ranges_disjoint(uint64_t a_off, uint64_t a_len,
                           uint64_t b_off, uint64_t b_len)
{
    return a_off + a_len <= b_off || b_off + b_len <= a_off;
}

/* The stored Image's own header, as pack.py check_image reads it:
 * magic at 56, little-endian flag clear, text_offset page-aligned and
 * inside the 2 MiB placement base. Caller guarantees >= 64 bytes. */
static int image_check(const unsigned char *b, const char *path)
{
    uint64_t text_offset = get_le64(b + 8);
    uint64_t flags = get_le64(b + 24);

    if (memcmp(b + 0x38, "ARM\x64", 4) != 0) {
        fprintf(stderr,
                "pa1qgo: %s has no arm64 Image magic at offset 56\n",
                path);
        return -1;
    }
    if (flags & 1) {
        fprintf(stderr,
                "pa1qgo: %s is a big-endian kernel; only little-endian is supported\n",
                path);
        return -1;
    }
    if ((text_offset & 0xfff) || text_offset >= 2 * 1024 * 1024) {
        fprintf(stderr,
                "pa1qgo: %s text_offset %llu is not a page-aligned offset inside 2 MiB\n",
                path, (unsigned long long)text_offset);
        return -1;
    }
    return 0;
}

static int linux_payload_check(const struct input *image,
                               const struct input *dtb)
{
    const unsigned char *b = image->base;
    int packed = image->len >= 8 && memcmp(b, "PA1QLIN1", 8) == 0;

    if (!packed && image->len >= 4) {
        uint32_t m = get_be32(b);

        if (m == 0xfeedface || m == 0xfeedfacf || m == 0xcefaedfe ||
            m == 0xcffaedfe) {
            fprintf(stderr,
                    "pa1qgo: %s is an XNU macho; --linux takes an arm64 Image or a PA1QLIN1 blob\n",
                    image->path);
            return -1;
        }
    }
    if (packed) {
        uint64_t image_off, image_len, dtb_off, dtb_len;
        uint64_t initrd_off, initrd_len, total_size;

        if (dtb->base) {
            fprintf(stderr,
                    "pa1qgo: the DTB is inside the PA1QLIN1 blob; --dtb is for a raw Image only\n");
            return -1;
        }
        if (image->len < 128) {
            fprintf(stderr,
                    "pa1qgo: %s is %zu bytes; a PA1QLIN1 header needs 128\n",
                    image->path, image->len);
            return -1;
        }
        if (get_le32(b + 8) != 128 || get_le32(b + 12) != 1) {
            fprintf(stderr,
                    "pa1qgo: %s is not a PA1QLIN1 v1 header (header_size/version)\n",
                    image->path);
            return -1;
        }
        if (get_le64(b + 88) != 8) {
            fprintf(stderr,
                    "pa1qgo: %s blob align is not 8\n", image->path);
            return -1;
        }
        total_size = get_le64(b + 80);
        if (total_size != image->len) {
            fprintf(stderr,
                    "pa1qgo: %s blob total_size %llu disagrees with its %zu bytes\n",
                    image->path, (unsigned long long)total_size,
                    image->len);
            return -1;
        }
        image_off = get_le64(b + 16);
        image_len = get_le64(b + 24);
        dtb_off = get_le64(b + 48);
        dtb_len = get_le64(b + 56);
        initrd_off = get_le64(b + 64);
        initrd_len = get_le64(b + 72);
        if (blob_range("image", image_off, image_len, image->len,
                       128) != 0 ||
            image_len < 64 ||
            blob_range("dtb", dtb_off, dtb_len, image->len, 128) != 0) {
            return -1;
        }
        if ((initrd_off == 0) != (initrd_len == 0) ||
            (initrd_len &&
             blob_range("initrd", initrd_off, initrd_len, image->len,
                        128) != 0)) {
            fprintf(stderr,
                    "pa1qgo: packed blob initrd offset/length must both be 0 or name an in-file range\n");
            return -1;
        }
        if (!ranges_disjoint(image_off, image_len, dtb_off, dtb_len) ||
            (initrd_len &&
             (!ranges_disjoint(image_off, image_len, initrd_off,
                               initrd_len) ||
              !ranges_disjoint(dtb_off, dtb_len, initrd_off,
                               initrd_len)))) {
            fprintf(stderr,
                    "pa1qgo: packed blob image/dtb/initrd ranges overlap\n");
            return -1;
        }
        if (fdt_check(b + dtb_off, (size_t)dtb_len, image->path) != 0) {
            return -1;
        }
        if (image_check(b + image_off, image->path) != 0) {
            return -1;
        }
        printf("pa1qgo: linux packed payload ok: image %llu bytes at +%llu, dtb %llu bytes at +%llu, initrd %llu bytes\n",
               (unsigned long long)image_len,
               (unsigned long long)image_off,
               (unsigned long long)dtb_len,
               (unsigned long long)dtb_off,
               (unsigned long long)initrd_len);
        return 0;
    }
    if (!dtb->base) {
        fprintf(stderr,
                "pa1qgo: --linux needs --dtb FILE for a raw Image (or a PA1QLIN1 packed blob as --image)\n");
        return -1;
    }
    if (image->len < 64) {
        fprintf(stderr,
                "pa1qgo: %s is %zu bytes; an arm64 Image header needs 64\n",
                image->path, image->len);
        return -1;
    }
    if (image_check(b, image->path) != 0) {
        return -1;
    }
    if (fdt_check(dtb->base, dtb->len, dtb->path) != 0) {
        return -1;
    }
    printf("pa1qgo: linux payload ok: raw arm64 Image %zu bytes, dtb %zu bytes\n",
           image->len, dtb->len);
    return 0;
}

int main(int argc, char **argv)
{
    // The device can go away mid-load (a kernel oops, a watchdog, a reboot),
    // and a pipe to adb is block-buffered: without this the last line the
    // phone printed before it died is lost, which is exactly the line that
    // says where it died.
    setvbuf(stdout, NULL, _IONBF, 0);

    struct input image = {0}, adt = {0}, trust = {0}, ramdisk = {0}, dtb = {0};
    unsigned long window = 0, ram_end = 0, fb = 0;
    unsigned long fb_pid = 0, fb_va = 0;
    unsigned long fb_row = 0, fb_width = 0, fb_height = 0;
    unsigned long fb_depth = 0;
    const char *cmdline = "debug=0x14e";
    int go = 0;
    int bar = 0;
    int kick = 0;
    int linux_mode = 0; /* not "linux": the toolchain predefines it */
    int cmdline_named = 0;
    unsigned long wdt = 1;
    unsigned long kln_idmap = 0, kln_clean = 0, kln_font = 0;
    unsigned long kln_random = 0;
    int status;
    int attempt;
    char params[PA1Q_CMDLINE_BYTES + 1024];
    int index;

    for (index = 1; index < argc; index++) {
        const char *arg = argv[index];
        const char *value = index + 1 < argc ? argv[index + 1] : NULL;

        if (!strcmp(arg, "--go")) {
            go = 1;
            continue;
        }
        if (!strcmp(arg, "--bar")) {
            bar = 1;
            continue;
        }
        if (!strcmp(arg, "--kick")) {
            kick = 1;
            continue;
        }
        if (!strcmp(arg, "--linux")) {
            linux_mode = 1;
            continue;
        }
        if (!value) {
            usage(argv[0]);
            return 2;
        }
        if (!strcmp(arg, "--image")) {
            if (read_input(value, &image) != 0) return 1;
        } else if (!strcmp(arg, "--adt")) {
            if (read_input(value, &adt) != 0) return 1;
        } else if (!strcmp(arg, "--trust")) {
            if (read_input(value, &trust) != 0) return 1;
        } else if (!strcmp(arg, "--ramdisk")) {
            if (read_input(value, &ramdisk) != 0) return 1;
        } else if (!strcmp(arg, "--dtb")) {
            if (read_input(value, &dtb) != 0) return 1;
        } else if (!strcmp(arg, "--window")) {
            window = number(value);
        } else if (!strcmp(arg, "--ram-end")) {
            ram_end = number(value);
        } else if (!strcmp(arg, "--fb")) {
            fb = number(value);
        } else if (!strcmp(arg, "--fb-pid")) {
            fb_pid = number_dec(value);
        } else if (!strcmp(arg, "--fb-va")) {
            fb_va = number(value);
        } else if (!strcmp(arg, "--fb-row")) {
            fb_row = number_dec(value);
        } else if (!strcmp(arg, "--fb-width")) {
            fb_width = number_dec(value);
        } else if (!strcmp(arg, "--fb-height")) {
            fb_height = number_dec(value);
        } else if (!strcmp(arg, "--fb-depth")) {
            fb_depth = number_dec(value);
        } else if (!strcmp(arg, "--cmdline")) {
            cmdline = value;
            cmdline_named = 1;
        } else if (!strcmp(arg, "--wdt")) {
            wdt = number_dec(value);
            if (wdt > 1) {
                fprintf(stderr, "pa1qgo: --wdt takes 0 or 1, not %lu\n", wdt);
                exit(2);
            }
        } else if (!strcmp(arg, "--kln-idmap")) {
            kln_idmap = number(value);
        } else if (!strcmp(arg, "--kln-clean")) {
            kln_clean = number(value);
        } else if (!strcmp(arg, "--kln-font")) {
            kln_font = number(value);
        } else if (!strcmp(arg, "--kln-random")) {
            kln_random = number(value);
        } else {
            usage(argv[0]);
            return 2;
        }
        index++;
    }
    if (!image.base || (!linux_mode && !adt.base)) {
        usage(argv[0]);
        return 2;
    }
    // Linux mode (Milestone 1): validate the payload shape here, then
    // refuse. handoff.c declares no linux/dtb module parameters yet, so
    // emitting them would load-fail (or worse, be ignored while the
    // module boots the blob as an XNU macho). The validation lattice
    // below is the contract the module side must grow into; see the
    // round report addendum. Nothing is swept, loaded or printed as a
    // banner on this path.
    if (linux_mode) {
        if (bar) {
            fprintf(stderr, "pa1qgo: --linux and --bar are exclusive\n");
            return 2;
        }
        if (adt.base) {
            fprintf(stderr, "pa1qgo: --adt names an XNU tree; --linux takes --dtb\n");
            return 2;
        }
        if (trust.base || ramdisk.base) {
            fprintf(stderr, "pa1qgo: --trust/--ramdisk are XNU inputs; a linux initrd rides in the packed blob\n");
            return 2;
        }
        if (fb || fb_pid || fb_va || fb_row || fb_width || fb_height ||
            fb_depth || kick) {
            fprintf(stderr, "pa1qgo: --linux takes no framebuffer arguments; the payload owns the display\n");
            return 2;
        }
        if (cmdline_named) {
            fprintf(stderr, "pa1qgo: --cmdline is XNU boot-args; linux bootargs come from the DTB\n");
            return 2;
        }
        if (window || ram_end) {
            fprintf(stderr, "pa1qgo: --window/--ram-end size the XNU window; linux placement belongs to the module\n");
            return 2;
        }
        if (linux_payload_check(&image, &dtb) != 0) {
            return 2;
        }
        fprintf(stderr, "pa1qgo: --linux payload validated, but this handoff module has no linux/dtb parameters yet; refusing to load\n");
        return 1;
    }
    if (dtb.base) {
        fprintf(stderr, "pa1qgo: --dtb needs --linux\n");
        return 2;
    }
    // The kernel's parameter parser splits the string on spaces only, so the
    // boot-args token is quoted when it holds any (params.h). A quote inside
    // cannot be escaped through that parser; a tab or newline would split too.
    if (cmdline[0] == '\0') {
        fprintf(stderr, "pa1qgo: --cmdline must not be empty\n");
        return 2;
    }
    if (strpbrk(cmdline, "\"'\t\n\v\f\r")) {
        fprintf(stderr, "pa1qgo: --cmdline must not contain quotes or whitespace other than space\n");
        return 2;
    }
    // The module refuses go+bar too (handoff.c:2081-2084), but only after
    // the offline sweep below; refuse here, before any CPU is powered off.
    if (go && bar) {
        fprintf(stderr, "pa1qgo: --go and --bar are exclusive\n");
        return 2;
    }
    if (!!fb_pid != !!fb_va) {
        fprintf(stderr, "pa1qgo: --fb-pid and --fb-va must be given together\n");
        return 2;
    }
    if (fb && fb_pid) {
        fprintf(stderr, "pa1qgo: --fb is exclusive with --fb-pid/--fb-va\n");
        return 2;
    }
    // The renderer writes 32-bit pixels; any other depth tells XNU a format the
    // fill does not produce.
    if (fb_depth && fb_depth != 32) {
        fprintf(stderr, "pa1qgo: --fb-depth must be 32\n");
        return 2;
    }
    // Geometry and --kick only mean something with a framebuffer; without one
    // the module runs headless and the flags are silently ignored.
    if (!fb && !fb_pid &&
        (fb_row || fb_width || fb_height || fb_depth || kick)) {
        fprintf(stderr, "pa1qgo: framebuffer geometry and --kick need --fb or --fb-pid\n");
        return 2;
    }
    // The module's bar path paints nothing without a framebuffer and
    // returns 0 (handoff.c:2629-2632): refuse here instead of exiting
    // the run "successfully" having painted nothing. With a framebuffer
    // but no --kick the bar is written to memory only and the panel is
    // never asked to re-fetch it (handoff.c:2676-2678): warn, do not
    // force kick=1 (the harness bar path has no DPU to kick).
    if (bar && !fb && !fb_pid) {
        fprintf(stderr, "pa1qgo: --bar needs --fb or --fb-pid; nothing would be painted\n");
        return 2;
    }
    if (bar && (fb || fb_pid) && !kick) {
        fprintf(stderr, "pa1qgo: warning: --bar without --kick; the panel will not show the memory-only paint\n");
    }
    // Mirror the module's late refusals here, for values this loader knows:
    // pa1q_video_setup's setup bounds (window/pa1q_video.c:42-64: dim
    // <=16384, row <=65536, row %4 == 0, row >= width*4, frame <=256 MiB)
    // refuse in every mode; the BootProgress subset (PA1Q_BP_* in
    // window/pa1q_video.h: w/h/dim/pitch/byte caps) refuses only a jump
    // (handoff.c:2586-2603, go-only; bar/dry warn) and zeroes boot_args
    // regardless (window/pa1q_video.c:123-131). Page alignment:
    // handoff.c:2606-2610 (fb), :716-719 (fb_va); window 2 MiB:
    // handoff.c:2685-2692. fb_pid: handoff.c:728 casts to pid_t, so over
    // INT_MAX it aliases. No DRAM/window-fit check: the loader cannot
    // know either.
    if (fb_pid > INT_MAX) {
        fprintf(stderr, "pa1qgo: --fb-pid %lu exceeds INT_MAX\n", fb_pid);
        return 2;
    }
    // --bar returns before any window work in the module (handoff.c:2628),
    // so alignment is ignored there, exactly like the ram-end check below.
    if (!bar && window && (window & ((2UL << 20) - 1))) {
        fprintf(stderr, "pa1qgo: --window %lx is not 2 MiB aligned\n", window);
        return 2;
    }
    // With a named --ram-end the module seeds the single bank
    // [memstart, ram_end) and a forced window must sit below its high end,
    // so window >= ram_end could only fail there with -ENOMEM. A lone tiny
    // --ram-end is not refused: the loader has no memstart to compare it
    // against. --bar returns before any window work in the module, so it
    // is exempt.
    if (!bar && window && ram_end && window >= ram_end) {
        fprintf(stderr, "pa1qgo: --window %lx must be below --ram-end %lx\n",
                window, ram_end);
        return 2;
    }
    if (fb && (fb & 4095UL)) {
        fprintf(stderr, "pa1qgo: --fb %lx is not 4096 aligned\n", fb);
        return 2;
    }
    if (fb_va && (fb_va & 4095UL)) {
        fprintf(stderr, "pa1qgo: --fb-va %lx is not 4096 aligned\n", fb_va);
        return 2;
    }
    if (fb || fb_pid) {
        unsigned long eff_width = fb_width ? fb_width : 1080;
        unsigned long eff_height = fb_height ? fb_height : 2340;
        unsigned long eff_row;
        unsigned long frame;

        // Setup bounds first, in the module's order (pa1q_video.c:42-64):
        // dimension bound before any multiply (the parsers accept up to
        // ULONG_MAX), then the row default/bounds, then the frame cap by
        // division so eff_row*eff_height can never overflow into a small
        // "frame" that passes. eff_row is nonzero past the row check
        // (row >= width*4 >= 4), so the division is safe.
        if (eff_width > 16384 || eff_height > 16384) {
            fprintf(stderr,
                    "pa1qgo: framebuffer geometry %lux%lu is outside the module limits\n",
                    eff_width, eff_height);
            return 2;
        }
        eff_row = fb_row ? fb_row : eff_width * 4;
        if (eff_row > 65536 || (eff_row & 3) || eff_row < eff_width * 4 ||
            eff_height > (256UL << 20) / eff_row) {
            fprintf(stderr,
                    "pa1qgo: framebuffer geometry %lux%lux%lu is outside the module limits\n",
                    eff_width, eff_height, eff_row);
            return 2;
        }
        frame = eff_row * eff_height;
        // BootProgress subset (handoff.c:2586-2603): refuse only a jump;
        // a bar/dry run writes no boot_args and never jumps, so warn and
        // paint anyway. Dry is neither --go nor --bar.
        if (eff_width < PA1Q_BP_MIN_WIDTH || eff_width > PA1Q_BP_MAX_DIM ||
            eff_height < PA1Q_BP_MIN_HEIGHT || eff_height > PA1Q_BP_MAX_DIM ||
            eff_row > PA1Q_BP_MAX_ROW || frame > PA1Q_BP_MAX_BYTES) {
            if (go) {
                fprintf(stderr,
                        "pa1qgo: framebuffer geometry %lux%lux%lu is outside the BootProgress limits\n",
                        eff_width, eff_height, eff_row);
                return 2;
            }
            fprintf(stderr,
                    "pa1qgo: warning: framebuffer geometry %lux%lux%lu (%lu bytes) is outside the BootProgress limits; a jump would refuse, this %s run paints anyway\n",
                    eff_width, eff_height, eff_row, frame, bar ? "bar" : "dry");
        }
        // The module refuses a frame whose end wraps the address space
        // (pa1q_video.c, handoff.c's fb_va span check), but only after
        // the --go offline sweep; refuse here instead. The setup checks
        // above bound the frame to <= 256 MiB, so this product cannot
        // overflow.
        if (fb && frame > ULONG_MAX - fb) {
            fprintf(stderr, "pa1qgo: --fb %lx + %lu bytes wraps\n", fb, frame);
            return 2;
        }
        if (fb_va) {
            unsigned long span = (frame + 4095UL) & ~4095UL;

            if (span > ULONG_MAX - fb_va) {
                fprintf(stderr, "pa1qgo: --fb-va %lx + %lu bytes wraps\n",
                        fb_va, span);
                return 2;
            }
        }
    }
    if (is_loaded()) {
        fprintf(stderr, "%s is already loaded; rmmod it first\n", MOD_NAME);
        return 1;
    }

    // The parameter string is read by the kernel's parser before init runs:
    // one key=value list separated by spaces, each value a number or (cmdline)
    // a bare word.
    {
        struct handoff_params p = {
            .image = (unsigned long)image.base,
            .image_len = image.len,
            .adt = (unsigned long)adt.base,
            .adt_len = adt.len,
            .trust = (unsigned long)trust.base,
            .trust_len = trust.len,
            .ramdisk = (unsigned long)ramdisk.base,
            .ramdisk_len = ramdisk.len,
            .window = window,
            .ram_end = ram_end,
            .fb = fb,
            .fb_pid = fb_pid,
            .fb_va = fb_va,
            .fb_row = fb_row,
            .fb_width = fb_width,
            .fb_height = fb_height,
            .fb_depth = fb_depth,
            .cmdline = cmdline,
            .go = (unsigned long)go,
            .bar = (unsigned long)bar,
            .kick = (unsigned long)kick,
            .wdt = wdt,
            .kln_idmap = kln_idmap,
            .kln_clean = kln_clean,
            .kln_font = kln_font,
            .kln_random = kln_random,
        };

        // Resolve the module's unexported symbols here, as root, so the module
        // does not have to register a kprobe. Values given on the command line
        // win: /proc/kallsyms hides them on this phone, so the dry run's kprobe
        // result can be replayed into the armed run. The seed address is filled
        // even when the others were replayed, because a replay that omits it
        // would silently keep the tree's fixture seed.
        read_kallsyms(&p);
        // A replay is both addresses or none (handoff.c:1949-1955), and on
        // this phone kallsyms is hidden so nothing completes a subset the
        // operator typed. Refuse after completion, before formatting;
        // kln_random alone is exempt (it seeds independently, :549).
        if ((p.kln_idmap || p.kln_clean || p.kln_font) &&
            !(p.kln_idmap && p.kln_clean)) {
            fprintf(stderr, "pa1qgo: incomplete --kln-* replay; missing:");
            if (!p.kln_idmap) {
                fprintf(stderr, " --kln-idmap");
            }
            if (!p.kln_clean) {
                fprintf(stderr, " --kln-clean");
            }
            fprintf(stderr, "\n");
            return 2;
        }
        if (p.kln_idmap && p.kln_clean) {
            printf("pa1qgo: symbols passed in: idmap %lx clean %lx font %lx random %lx\n",
                   p.kln_idmap, p.kln_clean, p.kln_font,
                   p.kln_random);
        } else {
            printf("pa1qgo: no symbol addresses; the module will use a kprobe\n");
        }

        if (handoff_params_format(params, sizeof params, &p) < 0) {
            fprintf(stderr, "pa1qgo: the parameter string does not fit\n");
            return 2;
        }
    }

    printf("pa1qgo: %s, image %zu bytes, adt %zu bytes%s\n", MOD_NAME, image.len,
           adt.len, go ? ", ARMED" : bar ? ", bar only" : ", dry run");
    fflush(stdout);

    {
        struct sigaction sa = {0};

        sa.sa_handler = die_restore;
        sigemptyset(&sa.sa_mask);
        sigaction(SIGTERM, &sa, NULL);
        sigaction(SIGINT, &sa, NULL);
        sigaction(SIGHUP, &sa, NULL);
    }
    if (go && offline_others() != 0) {
        fprintf(stderr, "pa1qgo: CPUs not powered off; refusing the jump\n");
        // offline_others' early returns skip its internal restore, and a
        // retry sweep can fail there with sweep-1 CPUs still recorded.
        // online_restore drains the list, so this is a no-op when the
        // sweep already restored.
        online_restore();
        return 1;
    }
    meminfo("memory before:");
    for (attempt = 0; attempt < 3; attempt++) {
        if (attempt != 0) {
            printf("pa1qgo: no window (%s), compacting and retrying\n",
                   strerror(-status));
            sleep(1);
            // EBUSY also covers a CPU coming back online or the
            // boot CPU moving (handoff.c rechecks), which reclaim()
            // cannot fix. Re-run the sweep and aggregate verify
            // before retrying the load.
            if (go && offline_others() != 0) {
                fprintf(stderr, "pa1qgo: CPUs not powered off; refusing the jump\n");
                online_restore();
                return 1;
            }
        }
        reclaim();
        printf("pa1qgo: loading the module (attempt %d)\n", attempt + 1);
        status = load_module(go_img, go_img_len, params);
        if (status == 0) {
            // With --go the module must branch into XNU and never return. A
            // successful load means init ran and returned, so nothing was
            // handed off; reporting success here would hide a failed jump.
            if (go) {
                fprintf(stderr, "pa1qgo: the module returned instead of jumping\n");
                online_restore();
                return 1;
            }
            printf("pa1qgo: module loaded; see dmesg, then rmmod it\n");
            return 0;
        }
        if (status != -EBUSY && status != -ENOMEM) {
            break;
        }
    }
    {
        char why[256];

        describe(why, sizeof why);
        fprintf(stderr, "pa1qgo: load failed: %s (%d); %s\n",
                strerror(-status), -status, why);
        if (geteuid() != 0) {
            fprintf(stderr, "pa1qgo: not root; run this under su\n");
        }
    }
    online_restore();
    return 1;
}
