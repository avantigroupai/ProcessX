#include "CapEmergencyShim.h"

#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/*
 * 4-slot wait-free, async-signal-safe emergency SIGCONT table.
 * Readers (signal handler / atexit) increment g_slot_readers[active] after
 * confirming g_active == active, preventing the writer (Capper.queue) from
 * reusing a slot while any reader is walking it. Zero Swift runtime, zero
 * heap allocation, zero locks.
 */
#define PX_CAP_EMERGENCY_SLOTS 4

_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "atomic int must be lock-free for async-signal-safety");

static pid_t g_pids[PX_CAP_EMERGENCY_SLOTS][PX_CAP_EMERGENCY_CAPACITY];
static _Atomic size_t g_counts[PX_CAP_EMERGENCY_SLOTS] = {0, 0, 0, 0};
static _Atomic int g_slot_readers[PX_CAP_EMERGENCY_SLOTS] = {0, 0, 0, 0};
static _Atomic int g_active = 0;

void px_cap_emergency_set(const pid_t *pids, size_t count) {
    int cur = atomic_load_explicit(&g_active, memory_order_relaxed) % PX_CAP_EMERGENCY_SLOTS;
    int next = -1;
    for (int i = 0; i < PX_CAP_EMERGENCY_SLOTS; i++) {
        if (i == cur) continue;
        if (atomic_load_explicit(&g_slot_readers[i], memory_order_acquire) == 0) {
            next = i;
            break;
        }
    }
    if (next < 0) {
        /* All non-active slots have concurrent readers; skip rather than clobber. */
        return;
    }
    size_t n = count > PX_CAP_EMERGENCY_CAPACITY ? PX_CAP_EMERGENCY_CAPACITY : count;
    for (size_t i = 0; i < n; i++) {
        g_pids[next][i] = (pids && pids[i] > 0) ? pids[i] : 0;
    }
    atomic_store_explicit(&g_counts[next], n, memory_order_release);
    atomic_store_explicit(&g_active, next, memory_order_release);
}

void px_cap_emergency_resume_all(void) {
    int saved_errno = errno;
    int active;
    for (;;) {
        active = atomic_load_explicit(&g_active, memory_order_acquire) % PX_CAP_EMERGENCY_SLOTS;
        atomic_fetch_add_explicit(&g_slot_readers[active], 1, memory_order_acq_rel);
        if ((atomic_load_explicit(&g_active, memory_order_acquire) % PX_CAP_EMERGENCY_SLOTS) == active) {
            break;
        }
        atomic_fetch_sub_explicit(&g_slot_readers[active], 1, memory_order_release);
    }
    size_t n = atomic_load_explicit(&g_counts[active], memory_order_acquire);
    if (n > PX_CAP_EMERGENCY_CAPACITY) {
        n = PX_CAP_EMERGENCY_CAPACITY;
    }
    for (size_t i = 0; i < n; i++) {
        pid_t p = g_pids[active][i];
        if (p > 0) {
            (void)kill(p, SIGCONT);
        }
    }
    atomic_fetch_sub_explicit(&g_slot_readers[active], 1, memory_order_release);
    errno = saved_errno;
}

static void px_cap_emergency_handler(int sig) {
    px_cap_emergency_resume_all();
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = SIG_DFL;
    sigemptyset(&sa.sa_mask);
    sigaction(sig, &sa, NULL);
    raise(sig);
}

void px_cap_emergency_install(void) {
    static const int fatal_sigs[] = {
        SIGTERM, SIGINT, SIGHUP, SIGQUIT,
        SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGSYS
    };
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = px_cap_emergency_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESETHAND;
    for (size_t i = 0; i < sizeof(fatal_sigs) / sizeof(fatal_sigs[0]); i++) {
        sigaction(fatal_sigs[i], &sa, NULL);
    }
    atexit(px_cap_emergency_resume_all);
}
