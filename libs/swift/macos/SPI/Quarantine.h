#pragma once
#pragma clang system_header

#include <spawn.h>
#include <stdbool.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

pid_t responsibility_get_pid_responsible_for_pid(pid_t process);
int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t _Nullable* attributes, bool disclaim);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
