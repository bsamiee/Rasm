#pragma once

#include <stdbool.h>

#include <libproc.h>
#include <mach/task.h>
#include <mach/task_info.h>
#include <os/base.h>
#include <sys/cdefs.h>
#include <sys/param.h>
#include <sys/proc_info.h>
#include <sys/wait.h>

__BEGIN_DECLS

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct {
    int code;
    bool exited;
} process_wait_status OS_SWIFT_NAME(ProcessWaitStatus);

// --- [VALUES] --------------------------------------------------------------------------

static const int process_path_capacity OS_SWIFT_NAME(processPathCapacity) = PROC_PIDPATHINFO_MAXSIZE;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] OS_SWIFT_NAME(copyAuditToken(of:into:)) static inline kern_return_t process_audit_token(task_name_t task, audit_token_t* _Nonnull OS_NOESCAPE token) {
    mach_msg_type_number_t count = TASK_AUDIT_TOKEN_COUNT;
    const kern_return_t result = task_info(task, TASK_AUDIT_TOKEN, (task_info_t)token, &count);
    return result == KERN_SUCCESS && count != TASK_AUDIT_TOKEN_COUNT ? KERN_FAILURE : result;
}

[[nodiscard, gnu::nothrow]] OS_SWIFT_NAME(waitStatus(_:)) static inline process_wait_status process_decode_wait_status(int status) {
    const bool exited = WIFEXITED(status);
    const process_wait_status decoded = {.code = exited ? (unsigned char)WEXITSTATUS(status) : WTERMSIG(status), .exited = exited};
    return decoded;
}

__END_DECLS
