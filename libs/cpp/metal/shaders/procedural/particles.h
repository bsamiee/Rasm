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

inline auto point_disc(const Cell_parameters cells, const float2 point, const float side, const uint field, const float white, const rasm_metal_table_texture rule) -> float2 {
    const uint sites = branch(field, 0U);
    const uint colors = branch(field, 1U);
    const float width = 1.0F / (cells.spacing * side);
    const float2 at = point / cells.spacing;
    const int2 low = int2(metal::floor(at - width / 2.0F - cells.randomness - cells.largest));
    const int2 high = int2(metal::floor(at + width / 2.0F + cells.largest));
    float2 disc = float2(0.0F);
    for (int line = low.y; line <= high.y; ++line) {
        for (int column = low.x; column <= high.x; ++column) {
            const int4 cell = int4(column, line, 0, 0);
            const float4 draw = uniforms(cell, colors);
            if (!(draw.x < cells.density)) {
                continue;
            }
            const float2 drawn = cell_draw(cells, draw);
            const float2 site = float2(column, line) + uniforms(cell, sites).xy * cells.randomness;
            const float4 box = float4(at - width / 2.0F - site, at + width / 2.0F - site);
            const float weight = drawn.x > 0.0F ? metal::min(iris_mass(cells.disc, drawn.x, cells.softness * drawn.x, box, rule) * drawn.y / (width * width), 1.0F) : 0.0F;
            disc = float2(disc.x + weight * (1.0F - disc.x), metal::mix(disc.y, draw.x / cells.density < white ? 1.0F : 0.0F, weight));
        }
    }
    return disc;
}
#endif
