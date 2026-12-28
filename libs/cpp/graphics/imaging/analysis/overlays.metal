#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/parameter.h"
#include "overlays.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto inked(const float4 color, const metal_table_texture ink, const float opacity) -> float4 { return opacity > 0.0F ? source_over(color, metal::saturate(opacity) * ink.read(uint2(0U))) : color; }

auto overlaid(const float4 color, const uint2 position, const uint2 extent, const thread imaging_overlay& drawn) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr float longest_footprint = 0x1p24F;
    const float2 point = shading::sample_position(position);
    const auto steepest = [](const auto field, const float2 at, const float reach) {
        const float middle = field(at);
        const auto rise = [&](const float2 offset) { return metal::max(metal::abs(field(at + offset) - middle), metal::abs(field(at - offset) - middle)); };
        return metal::length(float2(rise(float2(reach, 0.0F)), rise(float2(0.0F, reach)))) / reach;
    };
    const auto read = [&](const float2 at) {
        const float value = measured(drawn.measure, drawn.light, straight_color(drawn.field.sample(linear, at / float2(extent)), drawn.alpha));
        return drawn.reference > 0.0F ? metal::log2(metal::max(value, FLT_MIN) / drawn.reference) : value;
    };
    const auto level = [&](const float2 at) { return drawn.detail != 0U ? steepest(read, at, 1.0F) : read(at); };
    const float value = level(point);
    const float4 dimmed(drawn.dim * metal::mix(float3(drawn.light(color.rgb)), color.rgb, drawn.saturation), color.a);
    const auto scaled = [&](const float4 under) {
        const float share = (value - drawn.scale_low) / (drawn.scale_high - drawn.scale_low);
        const uint inks = drawn.scale.get_width();
        return share >= 0.0F && share < 1.0F ? source_over(under, metal::saturate(drawn.scale_opacity) * drawn.scale.read(uint2(metal::min(uint(share * float(inks)), inks - 1U), 0U))) : under;
    };
    const auto hatched = [&] {
        const float2 wave(drawn.hatch_wave);
        const float place = metal::dot(point, wave) + drawn.hatch_phase - 0.5F * drawn.hatch_duty;
        return shading::strip_coverage(place, metal::min(drawn.hatch_filter * metal::dot(metal::abs(wave), float2(1.0F)), longest_footprint), drawn.hatch_duty);
    };
    const auto lined = [&](const float4 under) {
        const float nearest = metal::rint(safe_div(value - drawn.origin, drawn.spacing)) * drawn.spacing;
        const float width = nearest == 0.0F ? drawn.origin_width : drawn.line_width;
        const float slope = steepest(level, point, metal::max(0.5F * width, 1.0F));
        const float line = slope > 0.0F ? outline_coverage(value - drawn.origin - nearest, width * slope, slope) : 0.0F;
        return nearest > 0.0F ? inked(under, drawn.above, drawn.above_opacity * line) : inked(under, drawn.below, drawn.below_opacity * line);
    };
    const auto laid = [&] {
        const bool struck = value >= drawn.hatched_from && (drawn.hatched_span <= 0.0F || value < drawn.hatched_from + drawn.hatched_span);
        const float4 base = value < drawn.kept_from ? dimmed : color;
        const float4 tinted = drawn.scale_opacity > 0.0F ? scaled(base) : base;
        const float4 marked = struck && drawn.hatch_opacity > 0.0F ? inked(tinted, drawn.hatch, drawn.hatch_opacity * hatched()) : tinted;
        return drawn.above_opacity > 0.0F || drawn.below_opacity > 0.0F ? lined(marked) : marked;
    };
    return present(value) ? laid() : color;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto imaging_overlaid(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const imaging_overlay drawn = parameters_of<imaging_overlay>(step);
    return overlaid(color, position, extent, drawn);
}

[[stitchable]] auto overlay(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Overlay held = parameters_of<Overlay>(step);
    const imaging_overlay drawn{
        .field = held.field,
        .above = held.above,
        .below = held.below,
        .hatch = held.hatch,
        .scale = held.hatch,
        .alpha = metal_pixel_alpha_premultiplied,
        .measure = held.reference > 0.0F ? imaging_measure_light : imaging_measure_red,
        .light = {.rgb = held.luminance},
        .reference = held.reference,
        .detail = 0U,
        .origin = held.origin,
        .spacing = held.spacing,
        .origin_width = held.origin_width,
        .line_width = held.line_width,
        .above_opacity = held.above_opacity,
        .below_opacity = held.below_opacity,
        .kept_from = held.kept_from,
        .saturation = held.saturation,
        .dim = held.dim,
        .hatched_from = held.hatched_from,
        .hatched_span = 0.0F,
        .hatch_opacity = held.hatch_opacity,
        .hatch_phase = held.hatch_phase,
        .hatch_duty = held.hatch_duty,
        .hatch_filter = held.hatch_filter,
        .hatch_wave = held.hatch_wave,
        .scale_low = 0.0F,
        .scale_high = 0.0F,
        .scale_opacity = 0.0F
    };
    return overlaid(color, position, extent, drawn);
}
