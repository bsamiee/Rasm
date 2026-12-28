#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "reference_lighting.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint most_highlights = 1U << 13U;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto glow(const float2 point, const float2 center, const float sharpness) -> float { return metal::fast::exp(-sharpness * metal::distance_squared(point, center)); }

auto dappled(const float2 point, const imaging_dapples dapples) -> float {
    const uint key = mixed_word(dapples.seed);
    return fold(Steps<uint(imaging_most_dapples)>(dapples.count), 0.0F, [&](const uint index, const float held) {
        const float4 drawn = 0x1p-24F * float4(mixed_word(key + 4U * index + uint4(0U, 1U, 2U, 3U)) >> 8U);
        return held + (dapples.intensity + dapples.intensity_spread * drawn.w) * glow(point, 2.0F * drawn.xy - 1.0F, dapples.sharpness + dapples.sharpness_spread * drawn.z);
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_reference_picture(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> highlights [[texture(1)]],
    constant imaging_reference_lighting& lighting [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 point = shading::clip_to_ndc(shading::sample_position(position), float2(texture_extent(output)));
    const float squared = metal::length_squared(point);
    const float even = lighting.level + 0.5F * metal::max(metal::dot(point + 1.0F, float2(lighting.gradient)), 0.0F);
    const float3 ambient = (even + dappled(point, lighting.dapples)) * float3(lighting.tint.color);
    const float3 light = fold(Steps<most_highlights>(highlights.get_width() / 2U), ambient, [&](const uint index, const float3 held) {
        const float4 shape = highlights.read(uint2(2U * index, 0U));
        return held + shape.w * glow(point, shape.xy, shape.z) * highlights.read(uint2(2U * index + 1U, 0U)).rgb;
    });
    const float phase = metal::fract(0.5F * point.y * lighting.blinds.slats);
    const float shade = lighting.blinds.slats > 0.0F && (phase >= 0.5F || phase <= 0.0F) ? lighting.blinds.shade : 1.0F;
    const float outside = metal::fast::sqrt(squared) - lighting.rim.radius;
    const float rim = outside > 0.0F ? lighting.rim.amount * metal::fast::powr(outside, lighting.rim.falloff) : 0.0F;
    output.write(float4((light * shade + rim * float3(lighting.rim.gel.color)) * (1.0F - metal::min(squared, 1.0F) * lighting.vignette), 1.0F), position);
}
