#pragma once

#include <errno.h>

#include <os/base.h>
#include <spawn.h>
#include <sys/cdefs.h>
#include <sys/types.h>

__BEGIN_DECLS

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] __attribute__((swift_name("responsiblePID(for:)"))) static inline pid_t responsible_pid(pid_t pid) {
    [[clang::weak_import, gnu::nothrow]] extern pid_t responsibility_get_pid_responsible_for_pid(pid_t pid);
    errno = &responsibility_get_pid_responsible_for_pid != nullptr ? 0 : ENOSYS;
    return &responsibility_get_pid_responsible_for_pid != nullptr ? responsibility_get_pid_responsible_for_pid(pid) : -1;
}

[[nodiscard, gnu::nothrow]] OS_SWIFT_NAME(posix_spawnattr_setdisclaim(_:_:)) static inline int posix_spawnattr_set_disclaim(
    posix_spawnattr_t _Nullable* _Nonnull OS_NOESCAPE attributes, int disclaim) {
    [[clang::weak_import, gnu::nothrow]] extern int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t _Nullable* _Nonnull OS_NOESCAPE attributes, int disclaim);
    return &responsibility_spawnattrs_setdisclaim != nullptr ? responsibility_spawnattrs_setdisclaim(attributes, disclaim) : ENOSYS;
}

__END_DECLS
