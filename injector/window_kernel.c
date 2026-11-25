// The window layout, compiled into the kernel module.
//
// It is the same file the host tests run (window/pa1q_window.c): the parse, the
// placement and the boot_args bytes are proven on the host and then used here,
// not rewritten. The header switches <stdint.h> for <linux/types.h> under
// __KERNEL__, which is the only difference.
#include "../window/pa1q_window.c"
