#pragma once

#ifdef __OBJC__
#import <objc/NSObject.h>
#endif

#include "graphics/shading/parameter.h"
#include "status.h"

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { scheduling_color_limit = 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct scheduling_attachments {
    uint32_t color_formats MEANING("MTLPixelFormat of each color attachment, 0 where there is none. Draws write the first and leave the others")[scheduling_color_limit];
    uint32_t depth_format MEANING("MTLPixelFormat of the depth attachment of a Metal 3 pass, 0 for none");
    uint32_t stencil_format MEANING("MTLPixelFormat of the stencil attachment of a Metal 3 pass, 0 for none");
    uint32_t sample_count MEANING("0 counts as 1");
} scheduling_attachments;

typedef void* _Nullable (*scheduling_continuation)(void* _Nullable context, double seconds);

typedef struct scheduling_commands {
    METAL_OBJECT(NSObject)
    current MEANING("Command buffer, compute encoder or render encoder of the caller, Metal 3 or Metal 4. It may already hold work, and a command buffer comes back with no encoder open");
    const scheduling_attachments* _Nullable attachments MEANING("Formats of the pass of a render encoder, which draws go into in place of the targets they name. Null for other commands");
    scheduling_continuation _Nullable next MEANING("Called where the work in the buffer, predicted to take these seconds, fills a command. Commits that buffer and returns the next one, or null to "
                                                   "stop. Null here keeps all work in one");
    void* _Nullable context;
    double longest PARAMETER(parameter_unit_second, 0.0F, 1.0F, "GPU time one buffer may take. 0 takes the longest command a pace allows") USUAL(0.004F, 0.1F);
    double seconds MEANING("Set by the call: predicted GPU time of what the last buffer took");
} scheduling_commands;

static_assert(sizeof(scheduling_attachments) == 44U && sizeof(scheduling_commands) == 48U && alignof(scheduling_commands) == 8U);

#pragma clang assume_nonnull end
