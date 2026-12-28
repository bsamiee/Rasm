#pragma once

#include <stddef.h>

#include "graphics/scheduling/pace.h"
#include "graphics/shading/parameter.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum simulation_status : uint32_t {
    simulation_status_done,
    simulation_status_failed,
    simulation_status_invalid,
    simulation_status_unsupported,
    simulation_status_missing,
    simulation_status_out_of_memory,
    simulation_status_stalled MEANING("GPU work may still be using the supplied resources. Reuse must wait for completion"),
    simulation_status_diverged
} simulation_status;

typedef struct simulation_usage {
    double longest MEANING("Seconds the longest command held the GPU");
    double seconds MEANING("Seconds all commands held it");
    uint64_t peak MEANING("Most bytes one command kept in GPU memory");
} simulation_usage;

typedef struct simulation_error simulation_error;

typedef struct simulation_library simulation_library;

typedef struct simulation_shaders {
    const char* _Nullable path MEANING("File of a compiled shader library, null to read bytes");
    const void* _Nullable bytes MEANING("Compiled shader library in memory, read before the call returns");
    size_t size;
} simulation_shaders;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] const char* simulation_error_message_read(const simulation_error* _Nullable error);

[[gnu::nothrow]] void simulation_error_destroy(const simulation_error* _Nullable error);

[[gnu::nothrow]] uint64_t simulation_library_interface_digest();

[[gnu::nothrow]] MEANING(
    "Makes the one queue all work runs on. Work a caller gave other queues on a texture or buffer has ended before a call takes it, and has not begun before the call returns") simulation_status
    simulation_library_open(uint64_t interface_digest,
        void* device,
        const scheduling_pace* pace,
        const simulation_shaders* shaders,
        size_t count,
        simulation_library* _Nullable* _Nonnull library,
        const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] simulation_usage simulation_library_usage_read(const simulation_library* library);

[[gnu::nothrow]] void simulation_library_destroy(simulation_library* _Nullable library);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
