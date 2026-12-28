#pragma once

#include "graphics/shading/random/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/fields/scatter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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

static_assert(sizeof(metal_noise_window) == 12U && alignof(metal_noise_window) == 4U);
static_assert(sizeof(Photon_noise_parameters) == 400U && alignof(Photon_noise_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto noise_window(const metal_noise_window window, const uint2 extent) -> metal_noise_window {
    return window.short_side > 0.0F ? window : metal_noise_window{packed_float2(-0.5F * float2(extent)), float(metal::min(extent.x, extent.y))};
}

static inline auto sensel_noise(const float2 point, const float radius, const uint field) -> float4 {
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
#endif
