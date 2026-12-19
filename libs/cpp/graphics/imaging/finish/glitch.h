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
inline auto glitch_block(const metal_scatter_parameters blocks, const float2 point, const Read read) -> float4 {
    const auto reach = [](const float size, const float, const Scatter_lattice) { return size; };
    return scatter_fold(blocks, point, reach, 0.0F, read, float4(0.0F), [](const float4 held, const Scattered element, const float2 offset, const Scatter_lattice) {
        return metal::all(metal::abs(offset) <= element.size) && (held.z == 0.0F || element.magnitude > held.w) ? float4(element.draw.xy, element.share * element.gain, element.magnitude) : held;
    });
}

inline auto glitch_block(const metal_scatter_parameters blocks, const float aspect, const float2 point, const float2 extent) -> float4 {
    const float2 scale = float2(aspect, 1.0F) * metal::min(extent.x, extent.y);
    return glitch_block(blocks, point / scale, [&](const metal_varying_parameters number, const float2 site) __attribute__((always_inline)) { return varied(number, site * scale / extent + 0.5F); });
}

inline auto glitch_offsets_at(const float2 point, const float2 extent, const Glitch_offsets parameters) -> float4 {
    const float2 shift = parameters.shift;
    const auto displaced = [&] {
        const float4 block = glitch_block(parameters.blocks, parameters.aspect, point, extent);
        return shift * (2.0F * block.xy - 1.0F) * block.z;
    };
    const bool fluctuates = parameters.tear != 0.0F || parameters.jitter != 0.0F;
    const float2 frame = fluctuates ? metal::simd_broadcast_first(metal::simd_is_first() ? unit_draws(int4(0), branch(seeded(parameters.blocks.seed), 3U)).xy : float2(0.0F)) : float2(0.0F);
    const float tear = parameters.tear != 0.0F ? parameters.tear * (metal::fract(point.y / parameters.tear_period + frame.x) - 0.5F) : 0.0F;
    const float2 moved = metal::any(shift != 0.0F) ? displaced() : float2(0.0F);
    return float4(-moved - float2(tear, 0.0F), metal::mix(1.0F, 2.0F * frame.y - 1.0F, parameters.jitter), 1.0F);
}

inline auto glitch_bent(const float4 signal, const float4 block, const Glitch_corruption parameters) -> float4 {
    const auto bent = [&] {
        const float3 reach = float3(1.0F, 2.0F, 2.0F);
        const float3 power = metal::fast::exp2(parameters.stops * (block.yx - 0.5F)).xyy;
        const float3 change = metal::copysign(metal::fast::powr(metal::abs(signal.xyz * reach), power), signal.xyz) / reach;
        const float3 amount = float3(parameters.luma, parameters.chroma, parameters.chroma) * block.z;
        return float4(metal::mix(signal.xyz, change, amount), signal.w);
    };
    return block.z > 0.0F ? bent() : signal;
}
#endif
