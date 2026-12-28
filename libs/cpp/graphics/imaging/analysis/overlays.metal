#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/lines.h"
#include "graphics/shading/fields/signed_distance.h"
#include "overlays.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto inked(const float4 color, const metal_table_texture ink, const float opacity) -> float4 {
    return opacity > 0.0F ? blend_normal_premul(color, metal::saturate(opacity) * ink.read(uint2(0U))) : color;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto overlay(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr float longest_footprint = 0x1p24F;
    const Overlay drawn = parameters_of<Overlay>(step);
    const float2 point = shading::sample_position(position);
    const float3 weights(drawn.luminance);
    const auto level = [&](const float2 at) {
        const float4 held = drawn.field.sample(linear, at / float2(extent));
        return drawn.reference > 0.0F ? metal::log2(metal::max(metal::dot(unpremultiply_translucent(held).rgb, weights), FLT_MIN) / drawn.reference) : held.r;
    };
    const float value = level(point);
    const float4 dimmed(drawn.dim * metal::mix(float3(metal::dot(color.rgb, weights)), color.rgb, drawn.saturation), color.a);
    const auto hatched = [&] {
        const float2 wave(drawn.hatch_wave);
        const float place = metal::dot(point, wave) + drawn.hatch_phase - 0.5F * drawn.hatch_duty;
        return shading::strip_coverage(place, metal::min(drawn.hatch_filter * metal::dot(metal::abs(wave), float2(1.0F)), longest_footprint), drawn.hatch_duty);
    };
    const auto lined = [&](const float4 under) {
        const float nearest = metal::rint(safe_div(value - drawn.origin, drawn.spacing)) * drawn.spacing;
        const float width = nearest == 0.0F ? drawn.origin_width : drawn.line_width;
        const float reach = metal::max(0.5F * width, 1.0F);
        const auto rise = [&](const float2 offset) { return metal::max(metal::abs(level(point + offset) - value), metal::abs(level(point - offset) - value)); };
        const float slope = metal::length(float2(rise(float2(reach, 0.0F)), rise(float2(0.0F, reach)))) / reach;
        const float line = slope > 0.0F ? outline_coverage(value - drawn.origin - nearest, width * slope, slope) : 0.0F;
        return nearest > 0.0F ? inked(under, drawn.above, drawn.above_opacity * line) : inked(under, drawn.below, drawn.below_opacity * line);
    };
    const float4 base = value < drawn.kept_from ? dimmed : color;
    const float4 marked = value >= drawn.hatched_from && drawn.hatch_opacity > 0.0F ? inked(base, drawn.hatch, drawn.hatch_opacity * hatched()) : base;
    return drawn.above_opacity > 0.0F || drawn.below_opacity > 0.0F ? lined(marked) : marked;
}
