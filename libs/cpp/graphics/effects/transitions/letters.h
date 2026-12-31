#pragma once

#include "data/parameters/parameter.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_text_line {
    float start;
    float end;
    float side MEANING("Length of its height, which every length of the picture transition is measured against");
    uint32_t first;
    uint32_t last;
} effect_text_line;

typedef struct effect_text_slot {
    float start;
    float end;
    float time MEANING("Share of its change that has passed, from 0 to 1 before easing");
    uint32_t seed MEANING("Draw of its random choices, the low 32 bits of its place in the order the slots change in");
} effect_text_slot;

typedef struct SUBJECT(motion) effect_text_transition {
    float elapsed PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Time since the first letter set out") USUAL(0.0F, 5.0F);
    float stagger PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time each letter waits after the one before it") USUAL(0.0F, 0.2F);
    float duration PARAMETER(parameter_unit_second, 1.0e-6F, __FLT_MAX__, "Time one letter takes") USUAL(0.1F, 2.0F);
    float rise PARAMETER(parameter_unit_drawing, -__FLT_MAX__, __FLT_MAX__, "Points a letter stands aside, below or to the right of its place, before it has come") USUAL(-40.0F, 40.0F);
    float blur PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Points its motion spreads it to each side") USUAL(0.0F, 20.0F);
    float grain PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Points of a grain of ink it comes by, 0 for an even fade") USUAL(0.0F, 8.0F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Half the share of a letter's change that one grain takes to come. 0 sets each grain down at once");
    uint32_t vertical;
    uint32_t leaving;
    uint32_t lines MEANING("Lines searched for the slot of a place. 0 where the layer holds the letter of the first slot alone, whose ink may reach past it");
} effect_text_transition;

static_assert(sizeof(effect_text_line) == 20U && alignof(effect_text_line) == 4U);
static_assert(sizeof(effect_text_slot) == 16U && alignof(effect_text_slot) == 4U && __builtin_offsetof(effect_text_slot, time) == 8U);
static_assert(sizeof(effect_text_transition) == 40U && alignof(effect_text_transition) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("How much of a letter shows at a share of its change, eased at both ends and falling where the text leaves") MEMBER(effect_text_transition, shown(self:at:)) METAL_INLINE float
effect_text_shown(const effect_text_transition text, const float time) {
    const float phase = time * time * time * (time * (6.0F * time - 15.0F) + 10.0F);
    return text.leaving != 0U ? 1.0F - phase : phase;
}
