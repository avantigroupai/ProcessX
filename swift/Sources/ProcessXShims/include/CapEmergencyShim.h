#ifndef CAP_EMERGENCY_SHIM_H
#define CAP_EMERGENCY_SHIM_H

#include <stddef.h>
#include <sys/types.h>

#define PX_CAP_EMERGENCY_CAPACITY 4096

void px_cap_emergency_set(const pid_t *pids, size_t count);
void px_cap_emergency_resume_all(void);
void px_cap_emergency_install(void);

#endif /* CAP_EMERGENCY_SHIM_H */
