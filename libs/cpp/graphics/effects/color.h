#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shader_working_space : uint32_t {
    shader_working_space_signal,
    shader_working_space_linear,
    shader_working_space_logarithmic,
    shader_working_space_scene
} shader_working_space;

typedef struct shader_color_view {
    shader_working_space space MEANING("Numbers the steps read: as stored, as light, as the logarithm of light, or as light the picture stores without a curve");
    float share MEANING("Share of the result mixed in light after the steps, or in stored values for signal");
} shader_color_view;

static_assert(sizeof(shader_color_view) == 8U && alignof(shader_color_view) == 4U);
