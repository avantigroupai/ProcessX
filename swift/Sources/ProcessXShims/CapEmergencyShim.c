#include "CapEmergencyShim.h"

#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/*
 * Double-buffered, lock-free, async-signal-safe emergency SIGCONT table.
 * Writers (Capper.queue) populate the inactive slot, publish its count, and
 * flip g_active with release semantics. Signal handlers only read the active
 * slot with acquire semantics and issue kill(2) — zero Swift runtime, zero
 * heap allocation, zero locks.
 */
static pid_t g_pids[2][PX_CAP_EMERGENCY_CAPACITY];
static _Atomic size_t g_counts[2] = {0, 0};
static _Atomic int g_active = 0;

void px_cap_emergency_set(const pid_t *pids, size_t count) {
    int cur = atomic_load_explicit(&g_active, memory_order_relaxed);
    int next = 1 - cur;
    size_t n = count > PX_CAP_EMERGENCY_CAPACITY ? PX_CAP_EMERGENCY_CAPACITY : count;
    for (size_t i = 0; i < n; i++) {
        g_pids[next][i] = (pids && pids[i] > 0) ? pids[i] : 0;
    }
    atomic_store_explicit(&g_counts[next], n, memory_order_release);
    atomic_store_explicit(&g_active, next, memory_order_release);
}

void px_cap_emergency_resume_all(void) {
    int saved_errno = errno;
    int active = atomic_load_explicit(&g_active, memory_order_acquire) & 1;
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
        SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP, SIGSYS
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
