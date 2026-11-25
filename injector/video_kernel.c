// The framebuffer decision, compiled into the kernel module.
//
// It is the same file the host test runs (window/pa1q_video.c): the defaults,
// the one-frame size and the window-overlap check are proven on the host and
// then used here, not rewritten. The header switches <stdint.h> for
// <linux/types.h> under __KERNEL__, which is the only difference.
#include "../window/pa1q_video.c"
