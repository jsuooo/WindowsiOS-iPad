/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef WIN_GUEST_CPU_H
#define WIN_GUEST_CPU_H

#include "machine.h"

enum { WIN_CPU_MIN = 2, WIN_CPU_DEFAULT = 4 };

/* Leave scheduling room for the display and host work. This is a thread
   budget, not a request to pin guest threads to particular host cores. */
static inline int win_cpu_limit(unsigned long active) {
    if (active <= WIN_CPU_MIN) return WIN_CPU_MIN;
    return active > HV_MAX_CPUS ? HV_MAX_CPUS : (int)active - 1;
}

static inline int win_cpu_count(long requested, unsigned long active) {
    int limit = win_cpu_limit(active);
    if (requested < WIN_CPU_MIN || requested > HV_MAX_CPUS) requested = WIN_CPU_DEFAULT;
    return requested > limit ? limit : (int)requested;
}

#endif
