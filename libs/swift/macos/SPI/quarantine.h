#pragma once

#include <spawn.h>
#include <stdbool.h>
#include <sys/cdefs.h>

__BEGIN_DECLS

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const char _qtn_xattr_name[];
static const char* const _Nonnull qtn_xattr_name = _qtn_xattr_name;

// --- [OPERATIONS] ----------------------------------------------------------------------

pid_t responsibility_get_pid_responsible_for_pid(pid_t process);
int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t _Nullable* _Nonnull attributes, bool disclaim);

__END_DECLS
