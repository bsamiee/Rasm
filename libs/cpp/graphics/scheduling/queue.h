#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"

#ifdef __OBJC__
#import <Metal/MTLFunctionStitching.h>
#import <Metal/MTLHeap.h>
#import <Metal/MTLTexture.h>
#import <objc/NSObject.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

#define SCHEDULING_ERROR_DOMAIN "SchedulingStatus"
#define SCHEDULING_ERROR_OPERATION_KEY "SchedulingOperation"
#define SCHEDULING_ERROR_ROLE_KEY "SchedulingRole"
#define SCHEDULING_ERROR_CONTROL_KEY "SchedulingControl"
#define SCHEDULING_ERROR_ROW_KEY "SchedulingRow"
#define SCHEDULING_ERROR_VALUE_KEY "SchedulingValue"
#define SCHEDULING_ERROR_LEAST_KEY "SchedulingLeast"
#define SCHEDULING_ERROR_MOST_KEY "SchedulingMost"

enum : uint32_t { scheduling_color_limit = 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE SENDABLE graphics_session graphics_session;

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

// --- [OPENING]

typedef struct scheduling_shaders {
    const char* _Nullable path MEANING("File of a compiled shader library, null to read bytes");
    const void* _Nullable bytes MEANING("Compiled shader library in memory, read before the call returns");
    size_t size;
} scheduling_shaders;

typedef struct scheduling_memory {
    uint64_t (*_Nullable room MEANING("Asked before an allocation of bytes, from any thread. Frees what the caller keeps for reuse where that is needed, and answers how many bytes may be allocated "
                                      "now. Null for the working set "
                                      "the device recommends, less what it has allocated"))(void* _Nullable context, uint64_t bytes);
    void* _Nullable context;
} scheduling_memory;

typedef struct scheduling_opening {
    const char* _Nullable archives MEANING("Folder for pipelines missing from the shipped archives. Null to compile those again on each opening");
    const char* _Nullable shipped MEANING("Optional archive to read before the .mtl4archive beside each shader file or the library that embeds it. Only the cache folder takes writes");
    const char* _Nullable script MEANING("File that takes the script metal-tt compiles such a file from, written after each call that built a pipeline. No stored pipeline is read then, so the script "
                                         "names every one. Null to write none");
    uint64_t kept MEANING("Bytes of prepared resources and scratch memory kept between calls, the ones used longest ago given up first. 0 for what the library usually keeps");
    scheduling_memory memory;
} scheduling_opening;

typedef struct scheduling_usage {
    double longest MEANING("Seconds the longest command held the GPU");
    double seconds MEANING("Seconds all commands held it");
    uint64_t peak MEANING("Most bytes the commands of one call kept in GPU memory at once");
} scheduling_usage;

// --- [LENT_COMMANDS]

typedef struct scheduling_attachments {
    uint32_t color_formats MEANING("MTLPixelFormat of each color attachment, 0 where there is none. Draws write the first and leave the others")[scheduling_color_limit];
    uint32_t depth_format MEANING("MTLPixelFormat of the depth attachment of a Metal 3 pass, 0 for none");
    uint32_t stencil_format MEANING("MTLPixelFormat of the stencil attachment of a Metal 3 pass, 0 for none");
    uint32_t sample_count MEANING("0 counts as 1");
} scheduling_attachments;

typedef void* _Nullable (*scheduling_continuation)(void* _Nullable context, double seconds);

#ifdef __OBJC__
#define METAL_OBJECT(Protocol) __unsafe_unretained id<Protocol>
#else
#define METAL_OBJECT(Protocol) void*
#endif

typedef struct scheduling_commands {
    METAL_OBJECT(NSObject)
    current MEANING("Command buffer, compute encoder or render encoder of the caller, Metal 3 or Metal 4. It may already hold work, and a command buffer comes back with no encoder open");
    const scheduling_attachments* _Nullable attachments MEANING("Formats of the pass of a render encoder, which draws go into in place of the targets they name. Null for other commands");
    scheduling_continuation _Nullable next MEANING("Called where the work in the buffer, predicted to take these seconds, fills a command, and between the parts of a pass longer than that. Commits "
                                                   "that buffer and returns the next one, or for an encoder ends it first and returns one in the next. Null stops the recording as cancelled, while "
                                                   "the buffers before still use what the caller supplied. No function here keeps all work in one");
    void* _Nullable context;
    double longest PARAMETER(parameter_unit_second, 0.0F, 1.0F, "GPU time one buffer may take. 0 takes the longest command a pace allows") USUAL(0.004F, 0.1F);
    double seconds MEANING("Set by the call: predicted GPU time of what the last buffer took");
} scheduling_commands;

static_assert(sizeof(scheduling_opening) == 48U && sizeof(scheduling_attachments) == 44U && sizeof(scheduling_commands) == 48U && alignof(scheduling_commands) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Borrowed placement heap of a mapped sparse texture, or null. Keep the texture alive and include the heap in the residency set of commands that use it")
#ifdef __OBJC__
id<MTLHeap> _Nullable scheduling_placement_heap(id<MTLTexture> texture);
#else
void* _Nullable scheduling_placement_heap(const void* texture);
#endif

[[gnu::nothrow]] MEANING("Whether a file holds a whole Metal archive header with its table of slices, which Metal expects of any archive it opens") bool scheduling_archive_readable(const char* path);

#ifdef __OBJC__
[[gnu::nothrow]] MEANING("Graph that hands its first input through the steps in order. Each step takes the inputs between as they are, and the last one after advance has moved it on, but for the "
                         "first step. Null without steps or inputs")
MTLFunctionStitchingGraph* _Nullable scheduling_stitching_graph(NSString* name, NSArray<NSString*>* steps, NSString* _Nullable advance, NSUInteger inputs);
#endif

static inline void scheduling_request_cancellation(uint32_t* flag) {
    uint32_t* const shared = flag;
    __atomic_store_n(shared, 1U, __ATOMIC_RELAXED);
}

static inline double scheduling_read_progress(const double* share) {
    double value = 0.0;
    __atomic_load(share, &value, __ATOMIC_RELAXED);
    return value;
}

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
