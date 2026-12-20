#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Match_apply {
    float strength;
    float tone;
    float color;
    float neutral_protection;
    float skin_protection;
} Match_apply;

static_assert(sizeof(Match_apply) == 20U && alignof(Match_apply) == 4U);

#ifdef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto match_strength(const Match_apply settings) -> float2 {
    return settings.strength * float2(settings.tone, settings.color);
}
#endif
