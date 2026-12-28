#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [REVEALS]

typedef struct shader_reveal_line {
    float start;
    float end;
    uint32_t first;
    uint32_t last;
} shader_reveal_line;

typedef struct shader_reveal_slot {
    float start;
    float end;
    float rank;
} shader_reveal_slot;

typedef struct shader_glyph_reveal {
    float elapsed;
    float stagger;
    float duration;
    float grain;
    float rise;
    float blur;
    float softness;
    uint32_t vertical;
    uint32_t lines;
} shader_glyph_reveal;

typedef struct shader_group_reveal {
    float phase;
    float blur;
    float grain;
    float softness;
    uint32_t vertical;
} shader_group_reveal;

static_assert(sizeof(shader_reveal_line) == 16U && alignof(shader_reveal_line) == 4U);
static_assert(sizeof(shader_reveal_slot) == 12U && alignof(shader_reveal_slot) == 4U);
static_assert(sizeof(shader_glyph_reveal) == 36U && alignof(shader_glyph_reveal) == 4U);
static_assert(sizeof(shader_group_reveal) == 20U && alignof(shader_group_reveal) == 4U);
