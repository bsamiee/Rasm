#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/shading/parameter.h"

// --- [VALUES] --------------------------------------------------------------------------

#define SCHEDULING_ERROR_DOMAIN "SchedulingStatus"

#ifdef __OBJC__
#define METAL_OBJECT(Protocol) __unsafe_unretained id<Protocol>
#else
#define METAL_OBJECT(Protocol) void*
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum scheduling_status : uint32_t {
    scheduling_status_done,
    scheduling_status_failed,
    scheduling_status_invalid,
    scheduling_status_missing,
    scheduling_status_unsupported,
    scheduling_status_out_of_memory,
    scheduling_status_timed_out MEANING("The GPU may still be using what the caller supplied. A queue that refuses new work stays unavailable"),
    scheduling_status_diverged MEANING("The numbers of a solver grew without bound"),
    scheduling_status_cancelled MEANING("The caller stopped the work. Nothing it supplied is in use any longer")
} scheduling_status;

typedef struct scheduling_shaders {
    const char* _Nullable path MEANING("File of a compiled shader library, null to read bytes");
    const void* _Nullable bytes MEANING("Compiled shader library in memory, read before the call returns");
    size_t size;
} scheduling_shaders;

typedef struct scheduling_usage {
    double longest MEANING("Seconds the longest command held the GPU");
    double seconds MEANING("Seconds all commands held it");
    uint64_t peak MEANING("Most bytes the commands in flight kept in GPU memory at once");
} scheduling_usage;
