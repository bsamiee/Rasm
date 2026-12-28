#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/status.h"
#include "graphics/shading/parameter.h"
#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_library simulation_library;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Done where the digest is that of the headers this library was built from") scheduling_status simulation_interface_verify(uint64_t digest);

[[gnu::nothrow]] MEANING("Opens on the caller's queue. Each call waits for all earlier work on that queue and holds back all later work, so a texture or buffer needs no event between the caller and "
                         "a solver. Work on another queue does") scheduling_status simulation_library_open(METAL_OBJECT(MTL4CommandQueue) queue,
    const scheduling_shaders* shaders,
    size_t count,
    const char* _Nullable archives MEANING("Folder of compiled pipelines the library owns, null to compile them each time"),
    scheduling_memory memory MEANING("How the solvers ask the caller for memory. All zeros take what the device recommends"),
    simulation_library* _Nullable* _Nonnull library,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] scheduling_usage simulation_library_usage_read(const simulation_library* library);

[[gnu::nothrow]] void simulation_library_destroy(simulation_library* _Nullable library);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
