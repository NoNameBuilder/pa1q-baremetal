// SPDX-License-Identifier: GPL-2.0
#ifndef PA1Q_DPU_KICK_H
#define PA1Q_DPU_KICK_H

/* Map the display processor from the live tree and learn which pipes the
 * panel's CTL is fetching. Must be called before the CPUs are parked (it may
 * sleep). 0: a kick is ready. */
int pa1q_dpu_open(void);

/* Flush the pipes so the DPU re-fetches the scanout at the next TE. No sleep,
 * no lock: safe after stop_cpus(). A video-mode CTL already scans the buffer,
 * takes no commit, and returns 0. Returns 0 when the DPU took the commit,
 * -ENODEV when no CTL drives the panel, -ETIMEDOUT when the flush never
 * cleared. Does nothing and returns -ENODEV until pa1q_dpu_open() wins. */
int pa1q_dpu_kick(void);

void pa1q_dpu_close(void);

#endif
