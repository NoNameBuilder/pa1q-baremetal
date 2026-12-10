// SPDX-License-Identifier: GPL-2.0
#ifndef PA1Q_DPU_KICK_H
#define PA1Q_DPU_KICK_H

/* Map the display processor from the live tree and learn which pipes the
 * panel's CTL is fetching. Must be called before the CPUs are parked (it may
 * sleep). 0: the MDSS is mapped and the pipes are learned. That is NOT a
 * promise a kick is ready: no CTL may drive a DSI interface yet (panel off
 * at open time), in which case pa1q_dpu_kick() re-picks and returns -ENODEV
 * at kick time. Callers must handle kick failure separately, as handoff.c
 * does; the deliberate late pick is what lets a panel that comes up between
 * open and kick still be kicked. */
int pa1q_dpu_open(void);

/* Flush the pipes so the DPU re-fetches the scanout at the next TE. No sleep,
 * no lock: safe after stop_cpus(). A video-mode CTL already scans the buffer,
 * takes no commit, and returns 0. Returns 0 when the DPU took the commit,
 * -ENODEV when no CTL drives the panel, -ETIMEDOUT when the flush never
 * cleared. Does nothing and returns -ENODEV until pa1q_dpu_open() wins. */
int pa1q_dpu_kick(void);

void pa1q_dpu_close(void);

#endif
