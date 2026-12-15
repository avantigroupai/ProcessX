#include "CapEmergencyShim.h"

#include <errno.h>
#include <pthread.h>
#include <pthread/introspection.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/*
 * Emergency SIGCONT table: 4 slots, lock-free readers, serialized writers.
 *
 * Readers (the fatal-signal handler, atexit, the self-test snapshot) never block
 * and never allocate. A reader pins a slot by incrementing g_slot_readers[slot]
 * and then re-checking that the slot is still the active one; the writer never
 * reuses a slot whose reader count is non-zero. That reader-increment /
 * writer-publish pair is a Dekker (store-buffering) pattern: each side stores
 * one variable and then loads the other. C11 acquire/release does NOT forbid
 * both sides from missing each other's store there, so those four operations
 * are memory_order_seq_cst.
 *
 * The reader's retry loop is lock-free, not wait-free: it retries only when a
 * writer published in between. A writer may also skip an update when every
 * non-active slot is pinned by a reader — which only happens while the process
 * is already dying in the handler.
 *
 * Writers are serialized by a spin flag so concurrent px_cap_emergency_set calls
 * cannot pick the same slot and tear it. Production has a single writer (the
 * Capper queue); the flag makes the precondition enforced rather than assumed.
 * Writers must never run in signal context.
 */
#define PX_CAP_EMERGENCY_SLOTS 4

_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "atomic int must be lock-free for async-signal-safety");

static pid_t g_pids[PX_CAP_EMERGENCY_SLOTS][PX_CAP_EMERGENCY_CAPACITY];
static _Atomic size_t g_counts[PX_CAP_EMERGENCY_SLOTS] = {0, 0, 0, 0};
static _Atomic int g_slot_readers[PX_CAP_EMERGENCY_SLOTS] = {0, 0, 0, 0};
static _Atomic int g_active = 0;
static atomic_flag g_writer = ATOMIC_FLAG_INIT;

void px_cap_emergency_set(const pid_t *pids, size_t count) {
    while (atomic_flag_test_and_set_explicit(&g_writer, memory_order_acquire)) {
        /* spin: writers are short and never run in signal context */
    }
    int cur = atomic_load_explicit(&g_active, memory_order_relaxed) % PX_CAP_EMERGENCY_SLOTS;
    int next = -1;
    for (int i = 0; i < PX_CAP_EMERGENCY_SLOTS; i++) {
        if (i == cur) continue;
        if (atomic_load_explicit(&g_slot_readers[i], memory_order_seq_cst) == 0) {
            next = i;
            break;
        }
    }
    if (next >= 0) {
        size_t n = count > PX_CAP_EMERGENCY_CAPACITY ? PX_CAP_EMERGENCY_CAPACITY : count;
        for (size_t i = 0; i < n; i++) {
            g_pids[next][i] = (pids && pids[i] > 0) ? pids[i] : 0;
        }
        atomic_store_explicit(&g_counts[next], n, memory_order_release);
        atomic_store_explicit(&g_active, next, memory_order_seq_cst);
    }
    /* else: every non-active slot is pinned by a reader (the process is dying
       in the handler); skip rather than clobber a slot being read. */
    atomic_flag_clear_explicit(&g_writer, memory_order_release);
}

static int px_pin_active_slot(void) {
    int active;
    for (;;) {
        active = atomic_load_explicit(&g_active, memory_order_seq_cst) % PX_CAP_EMERGENCY_SLOTS;
        atomic_fetch_add_explicit(&g_slot_readers[active], 1, memory_order_seq_cst);
        if ((atomic_load_explicit(&g_active, memory_order_seq_cst) % PX_CAP_EMERGENCY_SLOTS) == active) {
            return active;
        }
        atomic_fetch_sub_explicit(&g_slot_readers[active], 1, memory_order_release);
    }
}

static size_t px_slot_count(int slot) {
    size_t n = atomic_load_explicit(&g_counts[slot], memory_order_acquire);
    return n > PX_CAP_EMERGENCY_CAPACITY ? PX_CAP_EMERGENCY_CAPACITY : n;
}

void px_cap_emergency_resume_all(void) {
    int saved_errno = errno;
    int active = px_pin_active_slot();
    size_t n = px_slot_count(active);
    for (size_t i = 0; i < n; i++) {
        pid_t p = g_pids[active][i];
        if (p > 0) {
            (void)kill(p, SIGCONT);
        }
    }
    atomic_fetch_sub_explicit(&g_slot_readers[active], 1, memory_order_release);
    errno = saved_errno;
}

size_t px_cap_emergency_snapshot(pid_t *out, size_t cap) {
    int active = px_pin_active_slot();
    size_t n = px_slot_count(active);
    size_t m = n < cap ? n : cap;
    for (size_t i = 0; i < m; i++) {
        out[i] = g_pids[active][i];
    }
    atomic_fetch_sub_explicit(&g_slot_readers[active], 1, memory_order_release);
    return n;
}

/*
 * Fatal signals that end the process by default. SIGTRAP matters most on Apple
 * Silicon: every Swift runtime trap (force-unwrap of nil, bounds check, integer
 * overflow, precondition) is `brk` -> EXC_BREAKPOINT -> SIGTRAP. On x86_64 the
 * same traps are `ud2` -> SIGILL. A debugger takes EXC_BREAKPOINT at the Mach
 * exception port before any signal exists, so handling SIGTRAP does not
 * interfere with lldb.
 */
static const int px_fatal_sigs[] = {
    SIGTERM, SIGINT, SIGHUP, SIGQUIT,
    SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGSYS,
    SIGTRAP, SIGEMT, SIGXCPU, SIGXFSZ, SIGPIPE,
};
#define PX_NSIGS ((int)(sizeof(px_fatal_sigs) / sizeof(px_fatal_sigs[0])))

/* The disposition each signal had before we installed ours; restored and
   re-raised after the resume, so an earlier handler (or SIG_DFL) still runs. */
static struct sigaction g_old_actions[NSIG];
static _Atomic int g_installed = 0;

static void px_cap_emergency_handler(int sig) {
    px_cap_emergency_resume_all();
    if (sig > 0 && sig < NSIG) {
        sigaction(sig, &g_old_actions[sig], NULL);
    } else {
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = SIG_DFL;
        sigemptyset(&sa.sa_mask);
        sigaction(sig, &sa, NULL);
    }
    /* Blocked until this handler returns; then delivered with the restored
       disposition. A synchronous fault re-executes and re-faults either way. */
    raise(sig);
}

int px_cap_emergency_thread_has_altstack(void) {
    stack_t cur;
    if (sigaltstack(NULL, &cur) != 0) return 0;
    if (cur.ss_flags & SS_DISABLE) return 0;
    return cur.ss_size >= (size_t)MINSIGSTKSZ ? 1 : 0;
}

int px_cap_emergency_thread_altstack(void) {
    if (px_cap_emergency_thread_has_altstack()) {
        return 0; /* this thread already has one */
    }
    size_t size = SIGSTKSZ > 65536 ? SIGSTKSZ : 65536;
    void *mem = malloc(size);
    if (!mem) return -1;
    stack_t ss;
    memset(&ss, 0, sizeof(ss));
    ss.ss_sp = mem;
    ss.ss_size = size;
    ss.ss_flags = 0;
    if (sigaltstack(&ss, NULL) != 0) {
        free(mem);
        return -1;
    }
    return 0; /* intentionally never freed: the thread may need it until exit */
}

/*
 * sigaltstack is per thread. Install on every thread ProcessX starts after
 * this hook is in place, including GCD workers created later. Chain the
 * previous hook first so a runtime hook already installed is not dropped.
 * malloc here is THREAD_START, not signal context.
 */
static pthread_introspection_hook_t g_prev_pthread_hook = NULL;
static _Atomic int g_pthread_hook_on = 0;

static void px_pthread_hook(unsigned int event, pthread_t thread, void *addr, size_t size) {
    pthread_introspection_hook_t prev = g_prev_pthread_hook;
    if (prev) prev(event, thread, addr, size);
    if (event == PTHREAD_INTROSPECTION_THREAD_START) {
        (void)px_cap_emergency_thread_altstack();
    }
}

static void px_install_pthread_hook(void) {
    int expected = 0;
    if (!atomic_compare_exchange_strong(&g_pthread_hook_on, &expected, 1)) return;
    g_prev_pthread_hook = pthread_introspection_hook_install(px_pthread_hook);
}

struct px_alt_probe { int has; };

static void *px_alt_probe_start(void *arg) {
    struct px_alt_probe *probe = arg;
    probe->has = px_cap_emergency_thread_has_altstack();
    return NULL;
}

int px_cap_emergency_probe_new_thread(void) {
    struct px_alt_probe probe;
    probe.has = 0;
    pthread_t thread;
    if (pthread_create(&thread, NULL, px_alt_probe_start, &probe) != 0) return -1;
    if (pthread_join(thread, NULL) != 0) return -1;
    return probe.has;
}

void px_cap_emergency_install(void) {
    (void)px_cap_emergency_thread_altstack();
    px_install_pthread_hook();
    int expected = 0;
    if (!atomic_compare_exchange_strong(&g_installed, &expected, 1)) {
        return;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = px_cap_emergency_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESETHAND | SA_ONSTACK;
    for (int i = 0; i < PX_NSIGS; i++) {
        int sig = px_fatal_sigs[i];
        struct sigaction old;
        if (sigaction(sig, NULL, &old) != 0) continue;
        /* Respect an explicit ignore (e.g. SIGPIPE set to SIG_IGN): replacing it
           with a handler that re-raises would turn a survivable event fatal. */
        if (old.sa_handler == SIG_IGN) continue;
        g_old_actions[sig] = old;
        sigaction(sig, &sa, NULL);
    }
    atexit(px_cap_emergency_resume_all);
}

/* Self-test only. Each frame keeps a live 4 KiB buffer and does work after the
   recursive call, so the compiler can neither shrink the frame nor turn the
   recursion into a loop. */
static int px_recurse(volatile char *prev, int depth) {
    volatile char buf[4096];
    buf[0] = (char)depth;
    buf[sizeof(buf) - 1] = prev ? prev[0] : 0;
    int r = px_recurse(buf, depth + 1);
    return r + buf[0] + buf[sizeof(buf) - 1];
}

void px_cap_test_stack_overflow(void) {
    (void)px_recurse(NULL, 0);
}
