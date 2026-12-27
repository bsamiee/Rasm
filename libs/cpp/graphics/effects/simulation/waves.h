#pragma once

#include "domain.h"
#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct wave_step {
    simulation_domain domain;
    float speed PARAMETER("m/s", 0.0F, __FLT_MAX__, "How fast a wave travels. Shallow water gives the root of gravity times depth");
    float damping PARAMETER("1/s", 0.0F, __FLT_MAX__, "Rate at which motion dies") USUAL(0.0F, 5.0F);
    float shore PARAMETER("m", 0.0F, __FLT_MAX__, "Width of the band before an open side that swallows waves not leaving straight through it");
    float interval PARAMETER("s", 0.0F, __FLT_MAX__, "Time one step covers");
} wave_step;

static_assert(sizeof(wave_step) == 52U && alignof(wave_step) == 4U && __builtin_offsetof(wave_step, speed) == 36U);
