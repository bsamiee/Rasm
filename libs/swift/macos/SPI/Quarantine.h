#pragma once

#include <spawn.h>
#include <stdbool.h>
#include <sys/cdefs.h>

__BEGIN_DECLS

// --- [OPERATIONS] ----------------------------------------------------------------------

pid_t responsibility_get_pid_responsible_for_pid(pid_t process);
int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t _Nullable* _Nonnull attributes, bool disclaim);

__END_DECLS
