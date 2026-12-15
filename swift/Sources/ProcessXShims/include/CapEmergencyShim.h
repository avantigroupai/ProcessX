#ifndef CAP_EMERGENCY_SHIM_H
#define CAP_EMERGENCY_SHIM_H

#include <stddef.h>
#include <sys/types.h>

#define PX_CAP_EMERGENCY_CAPACITY 4096

/// Publish the pids the emergency path should SIGCONT. Lock-free for readers;
/// writers are serialized internally (a spin flag), so calling this from more
/// than one thread is safe, but it must never be called from a signal handler.
void px_cap_emergency_set(const pid_t *pids, size_t count);

/// SIGCONT every published pid. Async-signal-safe.
void px_cap_emergency_resume_all(void);

/// Copy the currently published table into `out` (at most `cap` entries) using
/// the same reader protocol as the signal handler, and return the published
/// count. Async-signal-safe. Exists so the self-test can check reader/writer
/// consistency without sending signals.
size_t px_cap_emergency_snapshot(pid_t *out, size_t cap);

/// Install the fatal-signal handlers (once per process; later calls are no-ops)
/// plus an alternate signal stack for the calling thread, and register the
/// atexit resume.
void px_cap_emergency_install(void);

/// Give the calling thread its own alternate signal stack, so a stack overflow
/// on that thread can still run the emergency handler. Idempotent per thread.
/// Returns 0 on success.
int px_cap_emergency_thread_altstack(void);

/// 1 when the calling thread already has an adequate alternate signal stack.
int px_cap_emergency_thread_has_altstack(void);

/// Self-test only: start a fresh pthread after the introspection hook is
/// installed and return 1 when that thread already has an alt stack (the hook
/// armed it) . Returns -1 if the thread could not be created.
int px_cap_emergency_probe_new_thread(void);

/// Self-test only: deliberately overflow the calling thread's stack.
void px_cap_test_stack_overflow(void);

#endif /* CAP_EMERGENCY_SHIM_H */
