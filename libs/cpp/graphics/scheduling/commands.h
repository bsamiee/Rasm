#pragma once

#ifdef __OBJC__
#import <objc/NSObject.h>
#endif

#include "graphics/shading/parameter.h"
#include "status.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef void* _Nullable (*scheduling_continuation)(void* _Nullable context, double seconds);

typedef struct scheduling_commands {
    METAL_OBJECT(NSObject) current MEANING("Command buffer or compute encoder of the caller, Metal 3 or Metal 4. It may already hold work, and a command buffer comes back with no encoder open");
    scheduling_continuation _Nullable next MEANING(
        "Called where the work in the buffer, predicted to take these seconds, fills a command. Commits that buffer and returns the next one, or null to stop. Null here keeps all work in one");
    void* _Nullable context;
    double longest PARAMETER(parameter_unit_second, 0.0F, 1.0F, "GPU time one buffer may take. 0 takes the longest command a pace allows") USUAL(0.004F, 0.1F);
    double seconds MEANING("Set by the call: predicted GPU time of what the last buffer took");
} scheduling_commands;

static_assert(sizeof(scheduling_commands) == 40U && alignof(scheduling_commands) == 8U);

#pragma clang assume_nonnull end
