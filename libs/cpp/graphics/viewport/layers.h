#pragma once

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_most_layers = 4U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct viewport_layers {
    packed_float4 tint MEANING("Multiplies the color and the opacity of every surface");
    float facing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its opacity a surface keeps where it faces the eye. 1 for the same at every angle");
    float rim PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Power that draws the opacity toward the edge of a shape") USUAL(1.0F, 8.0F);
    uint32_t focus MEANING("First part that keeps all of its opacity");
    uint32_t focused MEANING("Parts from that one on that keep it too");
    float others PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its opacity every other part keeps");
    float hidden PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its opacity a surface keeps just behind the scene");
    float fade PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance behind the scene at which a surface is gone, infinity for never");
    float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its distance a surface may lie behind the scene and still count as in front") USUAL(0.0F, 0.05F);
    float stain PARAMETER(
        parameter_unit_meter, 0.0F, INFINITY, "Thickness of a solid that colors what is seen through it as its surface is colored, infinity for sheets that color nothing behind them");
    uint32_t ordered PARAMETER(parameter_unit_one, 0U, viewport_most_layers, "Nearest surfaces laid over one another in order. All others mix by their density");
    float falloff PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Loss of weight in that mix with distance from the eye") USUAL(0.0F, 4.0F);
    float rest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its opacity that mix keeps");
    uint32_t colors MEANING("Colors bound by the number of a material, linear with their opacity apart. 0 for white");
} viewport_layers;

static_assert(sizeof(viewport_layers) == 68U && alignof(viewport_layers) == 4U && __builtin_offsetof(viewport_layers, facing) == 16U);
