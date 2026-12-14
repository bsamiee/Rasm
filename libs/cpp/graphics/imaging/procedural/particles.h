#pragma once

#include "../../shading/aperture.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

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

typedef struct Particle_layer {
    rasm_metal_noise_source_parameters wind;
    rasm_metal_noise_source_parameters glint;
    Cell_parameters cells;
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
} Particle_layer;

typedef struct Dust_field {
    Particle_layer particles;
    uint32_t width;
    uint32_t height;
} Dust_field;

static_assert(sizeof(Cell_parameters) == 56U && alignof(Cell_parameters) == 4U);
static_assert(sizeof(Particle_layer) == 280U && alignof(Particle_layer) == 4U);
static_assert(sizeof(Dust_field) == 288U && alignof(Dust_field) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto cell_draw(const Cell_parameters cells, const float4 draw) -> float2 {
    return float2(cells.size * cells.largest * metal::fma(-cells.variation, draw.y, 1.0F), metal::fast::exp2(-cells.spread * draw.z));
}
#endif
