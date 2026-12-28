#pragma once

#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct scheduling_pace {
    float command PARAMETER("s", 0.0F, 0.1F, "Target maximum GPU time per command. The scheduler uses prior timings to partition divisible work. Zero selects the shared pace.") USUAL(0.002F, 0.016F);
    float share PARAMETER("1", 0.05F, 1.0F, "Fraction of GPU time available to this work.");
    float patience PARAMETER("s", 0.1F, 60.0F, "Timeout for the oldest outstanding command.");
} scheduling_pace;

static_assert(sizeof(scheduling_pace) == 12U && alignof(scheduling_pace) == 4U);

// --- [PRESETS]

PRESET scheduling_pace scheduling_pace_shared = {.command = 0.008F, .share = 0.5F, .patience = 3.0F};
PRESET scheduling_pace scheduling_pace_frame = {.command = 0.008F, .share = 1.0F, .patience = 1.0F};
