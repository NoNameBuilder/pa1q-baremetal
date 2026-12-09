obj-m := pa1q_el1.o
obj-m += pa1q_handoff.o

# 4.14 still builds with -std=gnu89; the shared window sources use C99 loops.
ccflags-y += -std=gnu11

pa1q_handoff-y := handoff.o window_kernel.o video_kernel.o screen_kernel.o dpu_kick.o enter.o

# pa1q_layout() carries the parsed Mach-O segment table (64 segments) on its
# stack: 2.9 KiB, past kbuild's 2 KiB warning but well inside the 16 KiB kernel
# stack. The host test runs the same function; only the limit differs.
CFLAGS_window_kernel.o := -Wframe-larger-than=4096

# kbuild does not see files a translation unit includes.
$(obj)/window_kernel.o: $(src)/../window/pa1q_window.c $(src)/../window/pa1q_window.h
$(obj)/video_kernel.o: $(src)/../window/pa1q_video.c $(src)/../window/pa1q_video.h
$(obj)/screen_kernel.o: $(src)/../window/pa1q_screen.c $(src)/../window/pa1q_screen.h
$(obj)/handoff.o: $(src)/stub_img.h $(src)/compat.h $(src)/dpu_kick.h $(src)/../window/pa1q_video.h $(src)/../window/pa1q_screen.h $(src)/../window/pa1q_window.h
$(obj)/dpu_kick.o: $(src)/dpu_kick.h
