#pragma once

#include <spawn.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] const char* _Nullable rasm_quarantine_xattr_name_get();

[[gnu::nothrow]] int32_t rasm_responsibility_pid_get(int32_t pid);

[[gnu::nothrow]] int32_t rasm_responsibility_spawnattrs_disclaim_set(posix_spawnattr_t _Nullable* _Nonnull attributes, bool disclaim);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
