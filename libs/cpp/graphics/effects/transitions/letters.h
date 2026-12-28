#pragma once

#include "graphics/shading/parameter.h"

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
    float rank MEANING("Place in the order the slots change in, and the draw of its random choices");
} effect_text_slot;

typedef struct effect_text_transition {
    float elapsed;
    float stagger;
    float duration;
    float rise MEANING("Points a letter stands aside, below or to the right of its place, before it has come");
    float blur MEANING("Points its motion spreads it to each side");
    float grain MEANING("Points of a grain of ink it comes by, 0 for an even fade");
    float softness;
    uint32_t vertical;
    uint32_t leaving;
    uint32_t lines MEANING("Lines searched for the slot of a place. 0 where the layer holds the letter of the first slot alone, whose ink may reach past it");
} effect_text_transition;

static_assert(sizeof(effect_text_line) == 20U && alignof(effect_text_line) == 4U);
static_assert(sizeof(effect_text_slot) == 12U && alignof(effect_text_slot) == 4U);
static_assert(sizeof(effect_text_transition) == 40U && alignof(effect_text_transition) == 4U);
