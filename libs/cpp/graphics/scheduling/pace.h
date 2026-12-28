#pragma once

#include <stdint.h>

#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct scheduling_pace {
    float command PARAMETER(parameter_unit_second, 0.0F, 0.1F, "Longest a command should hold the GPU. Work is cut to it by what the same kernel took before. 0 takes the shared pace")
        USUAL(0.002F, 0.016F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the GPU's time this work may take. 0 takes the shared pace") USUAL(0.05F, 1.0F);
    float timeout PARAMETER(parameter_unit_second, 0.0F, 60.0F, "Wait for the oldest command before it is reported. 0 takes the shared pace") USUAL(0.1F, 60.0F);
} scheduling_pace;

static_assert(sizeof(scheduling_pace) == 12U && alignof(scheduling_pace) == 4U);

// --- [PRESETS]

PRESET scheduling_pace scheduling_pace_shared = {.command = 0.004F, .share = 0.5F, .timeout = 3.0F};
PRESET scheduling_pace scheduling_pace_frame = {.command = 0.008F, .share = 1.0F, .timeout = 1.0F};
PRESET scheduling_pace scheduling_pace_least = {.command = 0.0F, .share = 0.05F, .timeout = 0.1F};
PRESET scheduling_pace scheduling_pace_most = {.command = 0.1F, .share = 1.0F, .timeout = 60.0F};
