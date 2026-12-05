#pragma once

#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/cdefs.h>
#include <sys/types.h>
#include <xpc/xpc.h>

__BEGIN_DECLS

// --- [OPERATIONS] ----------------------------------------------------------------------

xpc_object_t _Nullable xpc_pipe_create_from_port(mach_port_t port, uint64_t flags) XPC_RETURNS_RETAINED;
int _xpc_pipe_interface_routine(xpc_object_t _Nonnull pipe, uint64_t routine, xpc_object_t _Nonnull message, xpc_object_t _Nullable XPC_GIVES_REFERENCE* _Nonnull reply, uint64_t flags);
const char* _Nonnull xpc_strerror(int error);
int _vproc_pid_is_managed(pid_t pid);

__END_DECLS
