#pragma once

#include <spawn.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] __attribute__((swift_name("quarantineExtendedAttributeName()"))) static inline const char* _Nullable quarantine_xattr_name_get(void) {
    [[clang::weak_import]] extern const char quarantine_xattr_name[] __asm__("__qtn_xattr_name");
    return quarantine_xattr_name;
}

[[clang::weak_import, gnu::nothrow]] pid_t responsibility_get_pid_responsible_for_pid(pid_t pid);

[[clang::weak_import, gnu::nothrow]] int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t _Nullable* _Nonnull attributes, int disclaim);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
