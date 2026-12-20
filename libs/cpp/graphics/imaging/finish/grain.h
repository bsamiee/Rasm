#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#endif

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
    return window.short_side > 0.0F ? window : metal_noise_window{packed_float2(-0.5F * float2(extent)), float(metal::min(extent.x, extent.y))};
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
    const float3 support = metal::max(0.75F - metal::fma(x, x + y, y * y), 0.0F);
    const float3 weights = metal::normalize(support * support);
    const auto draw = [&](const int2 delta, const float weight) { return weight > 0.0F ? weight * normal_draws(int4(base + delta, 0, 0), field) : float4(0.0F); };
    return draw(corner, weights.x) + draw(int2(1, 0), weights.y) + draw(int2(0, 1), weights.z);
}

static inline auto film_grain(const float4 color, const uint2 position, const uint2 extent, const Grain_parameters parameters) -> float4 {
    const float level = metal::max(metal::dot(float3(parameters.luminance), unpremultiply_translucent(color).rgb), 0.0F);
    const float2 passed = metal::smoothstep(0.0F, 1.0F, (level - float2(0.0F, parameters.onset)) * float2(parameters.slopes));
    const float fades = metal::mix(metal::mix(parameters.shadows, parameters.midtones, passed.x), parameters.highlights, passed.y);
    const bool scanned = !metal::is_null_texture(parameters.draws);
    const metal_noise_window window = noise_window(parameters.window, extent);
    const float3 radii = float3(parameters.sizes) * window.short_side;
    const float3 resolved = scanned ? float3(1.0F) : metal::saturate(2.0F * radii);
    const float4 deviation = fades * float4(parameters.mix) * float4(resolved, resolved.y);
    const auto drawn = [&] {
        const uint field = seeded(parameters.seed);
        const float2 point = float2(position) + float2(window.start) + 0.5F;
        const float4 common = metal::any(deviation.yw != 0.0F) ? emulsion(point, radii.y, field) : float4(0.0F);
        constexpr float2 turn{0.93969262F, 0.34202014F};
        const auto layer = [&](const uint channel, const float facing, const uint stream) {
            return deviation[channel] != 0.0F ? emulsion(rotation(turn * float2(1.0F, facing)) * point, radii[channel], branch(field, stream))[channel] : 0.0F;
        };
        return float4(layer(0U, 1.0F, 1U), common.y, layer(2U, -1.0F, 2U), common.w);
    };
    const auto exposed = [&] {
        const float4 draws = scanned ? parameters.draws.read(position) : drawn();
        const float4 changes = deviation * metal::fma(deviation, float4(-0.5F), draws);
        return float4(color.rgb * metal::fast::exp(changes.xyz + changes.w), color.a);
    };
    return metal::any(deviation != 0.0F) ? exposed() : color;
}
#endif
