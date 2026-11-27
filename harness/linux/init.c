// Minimal init for the Linux-kernel harness. It is PID 1 in a throwaway
// initramfs: mount the filesystems pa1qgo reads, run the dry run (or the
// no-jump bar test when the kernel command line says pa1q_bar=1), then print
// the kernel records that matter and power the machine off.
//
// It is deliberately small and dependency-free: a static aarch64 binary, no
// shell, no busybox. The harness runs on the phone's own kernel image, so the
// fewer moving parts between the kernel and the module, the better.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#define KLOG_BYTES (1u << 20)

static void say(const char *text)
{
    (void)write(STDOUT_FILENO, text, strlen(text));
}

static void mount_one(const char *source, const char *target, const char *type)
{
    if (mkdir(target, 0755) < 0 && errno != EEXIST) {
        printf("harness: mkdir %s: %s\n", target, strerror(errno));
    }
    if (mount(source, target, type, 0, NULL) < 0) {
        printf("harness: mount %s: %s\n", target, strerror(errno));
    }
}

static int cmdline_has(const char *needle)
{
    char buffer[1024];
    ssize_t bytes;
    int fd = open("/proc/cmdline", O_RDONLY | O_CLOEXEC);
    int found;

    if (fd < 0) {
        return 0;
    }
    bytes = read(fd, buffer, sizeof buffer - 1);
    close(fd);
    if (bytes <= 0) {
        return 0;
    }
    buffer[bytes] = '\0';
    found = strstr(buffer, needle) != NULL;
    return found;
}

static unsigned long fb_pid;
static unsigned long fb_va;

// A normal anonymous mapping, not a dma-buf PFNMAP. The module's
// get_user_pages_remote() path is what resolves it; one page is enough to
// prove the path without depending on physical contiguity across pages.
static int map_fb(void)
{
    void *map = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);

    if (map == MAP_FAILED) {
        printf("harness: mmap fb: %s\n", strerror(errno));
        return -1;
    }
    memset(map, 0x5a, 4096);
    fb_pid = (unsigned long)getpid();
    fb_va = (unsigned long)map;
    return 0;
}

// A dma-buf PFNMAP mapping: a memfd exported through /dev/udmabuf. This is the
// same VMA shape the phone's scanout has -- VM_PFNMAP over System RAM pages,
// faulted in with vmf_insert_pfn() -- so the module must take its follow_pfn()
// walk, not get_user_pages_remote(). The page is written first so the PFN PTE
// exists when the module looks; the module only reads page tables.
struct pa1q_udmabuf_create {
    uint32_t memfd;
    uint32_t flags;
    uint64_t offset;
    uint64_t size;
};

#define PA1Q_UDMABUF_CREATE _IOW('u', 0x42, struct pa1q_udmabuf_create)

// The phone kernel has no devtmpfs, and the harness boots that kernel, so the
// misc device has no node. sysfs still publishes its dynamic major:minor, so
// init can make the node itself. This is what Android's ueventd does.
static int make_udmabuf_node(void)
{
    char buffer[64];
    unsigned int major;
    unsigned int minor;
    ssize_t bytes;
    int fd;

    fd = open("/sys/class/misc/udmabuf/dev", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        printf("harness: no udmabuf sysfs node: %s\n", strerror(errno));
        return -1;
    }
    bytes = read(fd, buffer, sizeof buffer - 1);
    close(fd);
    if (bytes <= 0) {
        printf("harness: read udmabuf dev: %s\n",
               bytes < 0 ? strerror(errno) : "empty");
        return -1;
    }
    buffer[bytes] = '\0';
    if (sscanf(buffer, "%u:%u", &major, &minor) != 2) {
        printf("harness: bad udmabuf dev '%s'\n", buffer);
        return -1;
    }
    (void)unlink("/dev/udmabuf");
    if (mknod("/dev/udmabuf", S_IFCHR | 0600, makedev(major, minor)) < 0) {
        printf("harness: mknod /dev/udmabuf: %s\n", strerror(errno));
        return -1;
    }
    return 0;
}

static int map_fb_pfnmap(void)
{
    struct pa1q_udmabuf_create create;
    void *map;
    int memfd;
    int udmabuf;
    int dmabuf;

    if (make_udmabuf_node() != 0) {
        return -1;
    }
    memfd = memfd_create("pa1q-fb", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    if (memfd < 0) {
        printf("harness: memfd_create: %s\n", strerror(errno));
        return -1;
    }
    if (ftruncate(memfd, 4096) < 0) {
        printf("harness: ftruncate fb: %s\n", strerror(errno));
        return -1;
    }
    // udmabuf refuses a memfd that can still shrink or be written through.
    if (fcntl(memfd, F_ADD_SEALS, F_SEAL_SHRINK) < 0) {
        printf("harness: seal fb: %s\n", strerror(errno));
        return -1;
    }
    udmabuf = open("/dev/udmabuf", O_RDWR | O_CLOEXEC);
    if (udmabuf < 0) {
        printf("harness: open /dev/udmabuf: %s\n", strerror(errno));
        return -1;
    }
    create.memfd = (uint32_t)memfd;
    create.flags = 0;
    create.offset = 0;
    create.size = 4096;
    dmabuf = ioctl(udmabuf, PA1Q_UDMABUF_CREATE, &create);
    if (dmabuf < 0) {
        printf("harness: UDMABUF_CREATE: %s\n", strerror(errno));
        return -1;
    }
    map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, dmabuf, 0);
    if (map == MAP_FAILED) {
        printf("harness: mmap udmabuf: %s\n", strerror(errno));
        return -1;
    }
    memset(map, 0x5a, 4096);
    fb_pid = (unsigned long)getpid();
    fb_va = (unsigned long)map;
    return 0;
}

static int run_loader(int bar)
{
    pid_t pid = fork();
    int status = 0;

    if (pid < 0) {
        printf("harness: fork: %s\n", strerror(errno));
        return -1;
    }
    if (pid == 0) {
        char pid_arg[32];
        char va_arg[32];
        char *const dry[] = {
            "/pa1qgo", "--image", "/kernel.macho", "--adt", "/pa1q.adt", NULL,
        };
        // A framebuffer inside QEMU's RAM: the phone's splash address is not
        // backed here. The module still takes the same paint path.
        char *const paint[] = {
            "/pa1qgo", "--image", "/kernel.macho", "--adt", "/pa1q.adt",
            "--fb", "0x50000000", "--bar", NULL,
        };
        // --bar with no --fb: the module must report and write nothing. This
        // is the phone's default path, and the one that froze the phone on
        // 2026-11-26 when it still painted the tree's splash region.
        char *const report[] = {
            "/pa1qgo", "--image", "/kernel.macho", "--adt", "/pa1q.adt",
            "--bar", NULL,
        };
        // Geometry that wraps 64 bits: 2^32 x 2^32 at a 2^32 stride. The
        // module must refuse it before it maps or paints anything.
        char *const huge[] = {
            "/pa1qgo", "--image", "/kernel.macho", "--adt", "/pa1q.adt",
            "--fb", "0x50000000", "--fb-row", "0x100000000",
            "--fb-height", "0x100000000", "--bar", NULL,
        };
        // A stride shorter than 1080 pixels: the bar would be skewed, so this
        // is a wrong geometry, not a narrow screen.
        char *const shortrow[] = {
            "/pa1qgo", "--image", "/kernel.macho", "--adt", "/pa1q.adt",
            "--fb", "0x50000000", "--fb-row", "1024", "--bar", NULL,
        };
        // The framebuffer is init's normal anonymous mapping, not a PFNMAP.
        // The module must resolve it through get_user_pages_remote(), see one
        // System RAM page, and then take the ordinary dry-run path.
        snprintf(pid_arg, sizeof pid_arg, "%lu", fb_pid);
        snprintf(va_arg, sizeof va_arg, "0x%lx", fb_va);
        char *const gup[] = {
            "/pa1qgo", "--image", "/kernel.macho", "--adt", "/pa1q.adt",
            "--fb-pid", pid_arg, "--fb-va", va_arg,
            "--fb-row", "16", "--fb-width", "4", "--fb-height", "1",
            "--fb-depth", "32", NULL,
        };
        char *const *argv = bar == 1   ? paint
                            : bar == 2 ? report
                            : bar == 3 ? huge
                            : bar == 4 ? shortrow
                            : bar == 5 ? gup
                            : bar == 6 ? gup
                                       : dry;
        char *const envp[] = { "PATH=/", "HOME=/", NULL };

        execve(argv[0], argv, envp);
        printf("harness: exec %s: %s\n", argv[0], strerror(errno));
        _exit(127);
    }
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            printf("harness: waitpid: %s\n", strerror(errno));
            return -1;
        }
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return -1;
}

// SYSLOG_ACTION_READ_ALL (3) copies the ring buffer without clearing it, so a
// failed run still leaves the records for a later pstore/console read.
static void dump_klog(void)
{
    static char buffer[KLOG_BYTES];
    long bytes = syscall(SYS_syslog, 3, buffer, sizeof(buffer) - 1);
    char *line;

    if (bytes < 0) {
        printf("harness: syslog: %s\n", strerror(errno));
        return;
    }
    buffer[bytes] = '\0';
    say("harness: klog begin\n");
    for (line = buffer; line && *line; ) {
        char *newline = strchr(line, '\n');

        if (newline) {
            *newline = '\0';
        }
        if (strstr(line, "pa1q") || strstr(line, "Kernel panic") ||
            strstr(line, "BUG:") || strstr(line, "kernel BUG at") ||
            strstr(line, "KASAN") ||
            strstr(line, "Call trace") || strstr(line, "WARNING") ||
            strstr(line, "Oops") || strstr(line, "Internal error")) {
            printf("klog: %s\n", line);
        }
        line = newline ? newline + 1 : NULL;
    }
    say("harness: klog end\n");
}

int main(void)
{
    int bar;
    int rc;

    say("harness: init\n");
    mount_one("proc", "/proc", "proc");
    mount_one("sysfs", "/sys", "sysfs");
    mount_one("devtmpfs", "/dev", "devtmpfs");

    bar = cmdline_has("pa1q_bar=6") ? 6
          : cmdline_has("pa1q_bar=5") ? 5
          : cmdline_has("pa1q_bar=4") ? 4
          : cmdline_has("pa1q_bar=3") ? 3
          : cmdline_has("pa1q_bar=2") ? 2
          : cmdline_has("pa1q_bar=1") ? 1
                                      : 0;
    if (bar == 5 && map_fb() != 0) {
        printf("harness: cannot create the normal framebuffer mapping\n");
        return 1;
    }
    if (bar == 6 && map_fb_pfnmap() != 0) {
        printf("harness: cannot create the PFNMAP framebuffer mapping\n");
        return 1;
    }
    say(bar == 1   ? "harness: bar test begins\n"
        : bar == 2 ? "harness: bar report test begins\n"
        : bar == 3 ? "harness: bad geometry test begins\n"
        : bar == 4 ? "harness: short stride test begins\n"
        : bar == 5 ? "harness: normal mapping test begins\n"
        : bar == 6 ? "harness: PFNMAP mapping test begins\n"
                   : "harness: dry run begins\n");
    rc = run_loader(bar);
    printf("harness: pa1qgo rc=%d\n", rc);
    dump_klog();
    say("harness: done\n");

    sync();
    reboot(RB_POWER_OFF);
    // If the poweroff did not take, do not spin in a way that looks like a
    // pass: say so and let the harness timeout kill QEMU.
    say("harness: poweroff failed\n");
    for (;;) {
        pause();
    }
}
