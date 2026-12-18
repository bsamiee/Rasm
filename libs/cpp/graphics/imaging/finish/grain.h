#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct metal_noise_window {
    packed_float2 start;
    float short_side;
} metal_noise_window;

typedef struct Photon_noise_parameters {
    metal_scatter_parameters hot;
    float size;
    float row;
    float shot;
    float read;
    packed_float4 mix;
    packed_float3 luminance;
    metal_seed_parameters seed;
    packed_float4 defect_weights;
    float defect_crosstalk;
    float defect_softness;
    metal_noise_window window;
} Photon_noise_parameters;

typedef struct Grain_parameters {
    metal_table_texture draws;
    packed_float4 mix;
    packed_float3 luminance;
    float shadows;
    float midtones;
    float highlights;
    packed_float2 slopes;
    float onset;
    packed_float3 sizes;
    metal_seed_parameters seed;
    metal_noise_window window;
} Grain_parameters;

static_assert(sizeof(metal_noise_window) == 12U && alignof(metal_noise_window) == 4U);
static_assert(sizeof(Photon_noise_parameters) == 216U && alignof(Photon_noise_parameters) == 8U);
static_assert(sizeof(Grain_parameters) == 96U && alignof(Grain_parameters) == 8U);
#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto noise_window(const metal_noise_window window, const uint2 extent) -> metal_noise_window {
    return window.short_side > 0.0F ? window
                                   : metal_noise_window{packed_float2(-0.5F * float2(extent)), float(metal::min(extent.x, extent.y))};
}

static inline auto emulsion(const float2 point, const float radius, const uint field) -> float4 {
    const float2 p = point / metal::max(2.0F * radius, 1.0F);
    const float altitude = metal::fast::sqrt(0.75F);
    const float2 lattice = float2(p.x - 0.5F * p.y / altitude, p.y / altitude);
    const int2 base = int2(metal::floor(lattice));
    const float2 local = lattice - float2(base);
    const int2 corner = int2(local.x + local.y > 1.0F);
    const float3 x = local.x - float3(float(corner.x), 1.0F, 0.0F);
    const float3 y = local.y - float3(float(corner.y), 0.0F, 1.0F);
    const float3 fall = metal::max(0.75F - (x * x + x * y + y * y), 0.0F);
    const float3 weights = metal::fast::normalize(fall * fall);
    const auto draw = [&](const int2 delta) { return normal_draws(int4(base + delta, 0, 0), field); };
    return weights.x * draw(corner) + weights.y * draw(int2(1, 0)) + weights.z * draw(int2(0, 1));
}

static inline auto film_grain(const float4 color, const uint2 position, const uint2 extent, const Grain_parameters parameters) -> float4 {
    const float level = metal::max(metal::dot(float3(parameters.luminance), unpremultiply_translucent(color).rgb), 0.0F);
    const float2 passed = metal::smoothstep(0.0F, 1.0F, (level - float2(0.0F, parameters.onset)) * float2(parameters.slopes));
    const float3 zones = float3(1.0F - passed.x, passed.x - passed.y, passed.y);
    const float weight = metal::dot(zones, float3(parameters.shadows, parameters.midtones, parameters.highlights));
    const bool scanned = !metal::is_null_texture(parameters.draws);
    const metal_noise_window window = noise_window(parameters.window, extent);
    const float3 sizes = float3(parameters.sizes) * window.short_side;
    const auto drawn = [&] {
        const uint field = seeded(parameters.seed);
        const float2 point = float2(position) + 0.5F + float2(window.start);
        const float4 common = emulsion(point, sizes.y, field);
        constexpr float2 turn_red{0.93969262F, 0.34202014F};
        constexpr float2 turn_blue{0.93969262F, -0.34202014F};
        const auto rotated = [&](const float2 basis) { return float2(point.x * basis.x - point.y * basis.y, point.x * basis.y + point.y * basis.x); };
        const float red = parameters.mix.x == 0.0F ? common.x : emulsion(rotated(turn_red), sizes.x, branch(field, 1U)).x;
        const float blue = parameters.mix.z == 0.0F ? common.z : emulsion(rotated(turn_blue), sizes.z, branch(field, 2U)).z;
        return float4(red, common.y, blue, common.w);
    };
    const auto exposed = [&] {
        const float3 footprint = scanned ? float3(1.0F) : metal::saturate(2.0F * sizes);
        const float4 deviation = weight * float4(parameters.mix) * float4(footprint, footprint.y);
        const float4 draws = scanned ? parameters.draws.read(position) : drawn();
        const float4 changes = deviation * (draws - 0.5F * deviation);
        return float4(color.rgb * metal::fast::exp(changes.xyz + changes.w), color.a);
    };
    return weight == 0.0F ? color : exposed();
}
#endif
