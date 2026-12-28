#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [REVEALS]

typedef struct effect_reveal_line {
    float start;
    float end;
    uint32_t first;
    uint32_t last;
} effect_reveal_line;

typedef struct effect_reveal_slot {
    float start;
    float end;
    float rank;
} effect_reveal_slot;

typedef struct effect_glyph_reveal {
    float elapsed;
    float stagger;
    float duration;
    float grain;
    float rise;
    float blur;
    float softness;
    uint32_t vertical;
    uint32_t lines;
} effect_glyph_reveal;

typedef struct effect_group_reveal {
    float phase;
    float blur;
    float grain;
    float softness;
    uint32_t vertical;
} effect_group_reveal;

static_assert(sizeof(effect_reveal_line) == 16U && alignof(effect_reveal_line) == 4U);
static_assert(sizeof(effect_reveal_slot) == 12U && alignof(effect_reveal_slot) == 4U);
static_assert(sizeof(effect_glyph_reveal) == 36U && alignof(effect_glyph_reveal) == 4U);
static_assert(sizeof(effect_group_reveal) == 20U && alignof(effect_group_reveal) == 4U);
