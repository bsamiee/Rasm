#pragma once

#include "../shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct scheduling_pace {
    float command PARAMETER("s", 0.0F, 0.1F, "Longest time one command holds the GPU, met by measuring the ones before and cutting what divides. 0 takes the shared pace") USUAL(0.002F, 0.016F);
    float share PARAMETER("1", 0.05F, 1.0F, "Part of the time this work may hold the GPU. The rest is left to the screen and other programs");
    float patience PARAMETER("s", 0.1F, 60.0F, "Time after which a command that has not ended is reported in place of waited for");
} scheduling_pace;

static_assert(sizeof(scheduling_pace) == 12U && alignof(scheduling_pace) == 4U);

// --- [PRESETS] -------------------------------------------------------------------------

PRESET scheduling_pace scheduling_pace_shared = {.command = 0.008F, .share = 0.5F, .patience = 3.0F};
PRESET scheduling_pace scheduling_pace_frame = {.command = 0.008F, .share = 1.0F, .patience = 1.0F};
