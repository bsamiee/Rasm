#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Cell_parameters {
    float spacing;
    float density;
    float size;
    float variation;
    float spread;
    float softness;
    float randomness;
    float largest;
    rasm_metal_iris_parameters disc;
} Cell_parameters;

typedef struct Particle_parameters {
    rasm_metal_noise_source_parameters wind;
    rasm_metal_noise_source_parameters glint;
    Cell_parameters cells;
    rasm_metal_iris_parameters iris;
    rasm_metal_seed_parameters seed;
    packed_float2 velocity;
    float time;
    float shutter;
    float depth;
    float focal;
    float defocus;
    float turbulence;
    float eddy;
    float evolution;
    float radiance;
    float incandescence;
    float fade;
    float fringe;
    float twinkle;
    float twinkle_rate;
    uint32_t band;
    uint32_t covering;
    uint32_t colors_count;
    uint32_t coating_count;
    uint32_t glow_count;
} Particle_parameters;

typedef struct Dust_field {
    Particle_parameters particles;
    uint32_t width;
    uint32_t height;
} Dust_field;

typedef struct Particle_layer {
    Particle_parameters particles;
} Particle_layer;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto cell_draw(const Cell_parameters cells, const float4 draw) -> float2 { return float2(cells.size * (1.0F - cells.variation * draw.y) * cells.largest, metal::exp2(-cells.spread * draw.z)); }
#endif
