#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/shading/parameter.h"

// --- [VALUES] --------------------------------------------------------------------------

#define SCHEDULING_ERROR_DOMAIN "SchedulingStatus"
#define SCHEDULING_ERROR_OPERATION_KEY "SchedulingOperation"
#define SCHEDULING_ERROR_ROLE_KEY "SchedulingRole"
#define SCHEDULING_ERROR_CONTROL_KEY "SchedulingControl"
#define SCHEDULING_ERROR_ROW_KEY "SchedulingRow"
#define SCHEDULING_ERROR_VALUE_KEY "SchedulingValue"
#define SCHEDULING_ERROR_LEAST_KEY "SchedulingLeast"
#define SCHEDULING_ERROR_MOST_KEY "SchedulingMost"

#ifdef __OBJC__
#define METAL_OBJECT(Protocol) __unsafe_unretained id<Protocol>
#else
#define METAL_OBJECT(Protocol) void*
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct graphics_session graphics_session;

typedef enum __attribute__((enum_extensibility(closed))) scheduling_status : uint32_t {
    scheduling_status_done,
    scheduling_status_failed,
    scheduling_status_invalid,
    scheduling_status_missing,
    scheduling_status_unsupported,
    scheduling_status_out_of_memory,
    scheduling_status_timed_out MEANING("The GPU may still be using what the caller supplied. A queue that refuses new work stays unavailable"),
    scheduling_status_diverged MEANING("The numbers of a solver grew without bound"),
    scheduling_status_cancelled MEANING("The caller stopped the work. Nothing it supplied is in use any longer"),
    scheduling_status_interrupted MEANING("Other work held the GPU past the wait, or stopped it with this work on it. Nothing the caller supplied is in use any longer, and the work can run again")
} scheduling_status;

typedef struct scheduling_shaders {
    const char* _Nullable path MEANING("File of a compiled shader library, null to read bytes");
    const void* _Nullable bytes MEANING("Compiled shader library in memory, read before the call returns");
    size_t size;
} scheduling_shaders;

typedef struct scheduling_memory {
    uint64_t (*_Nullable room MEANING(
        "Asked before an allocation of bytes, from any thread. Frees what the caller keeps for reuse where that is needed, and answers how many bytes may be allocated now. Null for the working set "
        "the device recommends, less what it has allocated"))(void* _Nullable context, uint64_t bytes);
    void* _Nullable context;
} scheduling_memory;

typedef struct scheduling_usage {
    double longest MEANING("Seconds the longest command held the GPU");
    double seconds MEANING("Seconds all commands held it");
    uint64_t peak MEANING("Most bytes the commands in flight kept in GPU memory at once");
} scheduling_usage;
