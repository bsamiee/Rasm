#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct CellParameters {
    float Spacing;
    float Density;
    float Size;
    float Variation;
    float Spread;
    float Softness;
    float Randomness;
    float Largest;
    IrisParameters Disc;
} CellParameters;

typedef struct ParticleParameters {
    NoiseSourceParameters Wind;
    NoiseSourceParameters Glint;
    CellParameters Cells;
    IrisParameters Iris;
    SeedParameters Seed;
    packed_float2 Velocity;
    float Time;
    float Shutter;
    float Depth;
    float Focal;
    float Defocus;
    float Turbulence;
    float Eddy;
    float Evolution;
    float Radiance;
    float Incandescence;
    float Fade;
    float Fringe;
    float Twinkle;
    float TwinkleRate;
    uint32_t Band;
    uint32_t Covering;
} ParticleParameters;

typedef struct DustField {
    ParticleParameters Particles;
    uint32_t Width;
    uint32_t Height;
} DustField;

typedef struct ParticleLayer {
    ParticleParameters Particles;
} ParticleLayer;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto cell_draw(const CellParameters cells, const float4 draw) -> float2 { return float2(cells.Size * (1.0F - cells.Variation * draw.y) * cells.Largest, metal::exp2(-cells.Spread * draw.z)); }

inline auto point_disc(const CellParameters cells, const float2 point, const float side, const uint field, const float white, const TableTexture rule) -> float2 {
    const uint sites = branch(field, 0U);
    const uint colors = branch(field, 1U);
    const float width = 1.0F / (cells.Spacing * side);
    const float2 at = point / cells.Spacing;
    const int2 low = int2(metal::floor(at - width / 2.0F - cells.Randomness - cells.Largest));
    const int2 high = int2(metal::floor(at + width / 2.0F + cells.Largest));
    float2 disc = float2(0.0F);
    for (int line = low.y; line <= high.y; ++line) {
        for (int column = low.x; column <= high.x; ++column) {
            const int4 cell = int4(column, line, 0, 0);
            const float4 draw = uniforms(cell, colors);
            if (!(draw.x < cells.Density)) {
                continue;
            }
            const float2 drawn = cell_draw(cells, draw);
            const float2 site = float2(column, line) + uniforms(cell, sites).xy * cells.Randomness;
            const float4 box = float4(at - width / 2.0F - site, at + width / 2.0F - site);
            const float weight = drawn.x > 0.0F ? metal::min(iris_mass(cells.Disc, drawn.x, cells.Softness * drawn.x, box, rule) * drawn.y / (width * width), 1.0F) : 0.0F;
            disc = float2(disc.x + weight * (1.0F - disc.x), metal::mix(disc.y, draw.x / cells.Density < white ? 1.0F : 0.0F, weight));
        }
    }
    return disc;
}
#endif
