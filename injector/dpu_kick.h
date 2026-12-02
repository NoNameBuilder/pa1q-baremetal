// SPDX-License-Identifier: GPL-2.0
#ifndef PA1Q_DPU_KICK_H
#define PA1Q_DPU_KICK_H

/* Map the display processor from the live tree and learn which pipes the
 * panel's CTL is fetching. Must be called before the CPUs are parked (it may
 * sleep). 0: a kick is ready. */
int pa1q_dpu_open(void);

/* Flush the pipes so the DPU re-fetches the scanout at the next TE. No sleep,
 * no lock: safe after stop_cpus(). Does nothing until pa1q_dpu_open() wins. */
void pa1q_dpu_kick(void);

void pa1q_dpu_close(void);

#endif
