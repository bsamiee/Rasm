#pragma once

#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Glitch_offsets {
    metal_scatter_parameters blocks;
    packed_float2 shift;
    float aspect;
    float jitter;
    float tear;
    float tear_period;
} Glitch_offsets;

typedef struct Glitch_corruption {
    metal_scatter_parameters blocks;
    float aspect;
    float luma;
    float chroma;
    float stops;
} Glitch_corruption;

static_assert(sizeof(Glitch_offsets) == 144U && alignof(Glitch_offsets) == 8U);
static_assert(sizeof(Glitch_corruption) == 136U && alignof(Glitch_corruption) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
inline auto glitch_block(const metal_scatter_parameters blocks, const float2 point, const Read read, const float2 footprint = float2(0.0F)) -> float4 {
    const float2 half_pixel = footprint * 0.5F;
    const bool integrate = metal::any(footprint > 0.0F);
    const auto reach = [&](const float size, const float, const Scatter_lattice) { return size + metal::max(half_pixel.x, half_pixel.y); };
    const float4 found = scatter_fold(blocks, point, reach, 0.0F, read, float4(0.0F), [&](const float4 held, const Scattered element, const float2 offset, const Scatter_lattice) {
        const float2 overlap = metal::min(offset + half_pixel, element.size) - metal::max(offset - half_pixel, -element.size);
        const float2 covered = safe_div(metal::max(overlap, 0.0F), footprint, float2(metal::abs(offset) <= element.size));
        const float coverage = metal::saturate(covered.x * covered.y * element.share);
        const float share = coverage * element.gain;
        const auto layered = [&] {
            const float3 signal = metal::fma(held.xyz, float3(1.0F - coverage), float3(element.draw.xy, 1.0F) * share);
            return float4(signal, metal::max(held.w, element.magnitude));
        };
        const bool strongest = held.z == 0.0F || element.magnitude > held.w;
        const float4 selected = share > 0.0F && strongest ? float4(element.draw.xy, share, element.magnitude) : held;
        return integrate && share > 0.0F ? layered() : selected;
    });
    return integrate && found.z > 0.0F ? float4(found.xy / found.z, found.zw) : found;
}

inline auto glitch_block(const metal_scatter_parameters blocks, const float aspect, const float2 point, const float2 extent) -> float4 {
    const float2 scale = float2(aspect, 1.0F) * metal::min(extent.x, extent.y);
    const auto read = [&](const metal_varying_parameters number, const float2 site) { return varied(number, metal::fma(site, scale / extent, float2(0.5F))); };
    return glitch_block(blocks, point / scale, read, 1.0F / scale);
}

inline auto glitch_offsets_at(const float2 point, const float2 extent, const Glitch_offsets parameters) -> float4 {
    const auto displaced = [&] {
        const float4 block = glitch_block(parameters.blocks, parameters.aspect, point, extent);
        return float2(parameters.shift) * (2.0F * block.xy - 1.0F) * block.z;
    };
    const bool tears = parameters.tear != 0.0F && parameters.tear_period > 0.0F;
    const float2 frame =
        tears || parameters.jitter != 0.0F ? metal::simd_broadcast_first(metal::simd_is_first() ? unit_draws(int4(0), branch(seeded(parameters.blocks.seed), 3U)).xy : float2(0.0F)) : float2(0.0F);
    const auto torn = [&] {
        const float period = parameters.tear_period;
        const float phase = metal::fract(coordinate_remainder(point.y, period) / period + frame.x);
        const float reach = 0.5F / period;
        const auto integral = [](const float at) {
            const float fraction = metal::fract(at);
            return fraction * (fraction - 1.0F);
        };
        const float band = phase >= reach && phase <= 1.0F - reach ? phase - 0.5F : (integral(phase + reach) - integral(phase - reach)) * (0.5F * period);
        return parameters.tear * band;
    };
    const float tear = tears ? torn() : 0.0F;
    const float2 moved = metal::any(float2(parameters.shift) != 0.0F) ? displaced() : float2(0.0F);
    return float4(-moved - float2(tear, 0.0F), metal::mix(1.0F, 2.0F * frame.y - 1.0F, parameters.jitter), 1.0F);
}

inline auto glitch_bent(const float4 signal, const float4 block, const Glitch_corruption parameters) -> float4 {
    const auto bent = [&] {
        const float3 range(1.0F, 0.5F, 0.5F);
        const float3 power = metal::fast::exp2(parameters.stops * (block.yx - 0.5F)).xyy;
        const float3 magnitude = metal::abs(signal.xyz);
        const float3 unit = metal::min(magnitude, range) / range;
        const float3 curve = metal::fma(metal::max(magnitude - range, 0.0F), power, range * metal::fast::powr(unit, power));
        const float3 change = metal::copysign(curve, signal.xyz);
        const float3 amount = float3(parameters.luma, parameters.chroma, parameters.chroma) * block.z;
        return float4(metal::select(signal.xyz, metal::mix(signal.xyz, change, amount), amount != 0.0F), signal.w);
    };
    return block.z > 0.0F ? bent() : signal;
}
#endif
