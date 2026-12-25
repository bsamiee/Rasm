#pragma once

#include <spawn.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[clang::weak_import, gnu::nothrow]] pid_t responsibility_get_pid_responsible_for_pid(pid_t pid);

[[clang::weak_import, gnu::nothrow]] int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t _Nullable* _Nonnull attributes, int disclaim);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
