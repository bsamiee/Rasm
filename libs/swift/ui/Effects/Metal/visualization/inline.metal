#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "visualization/comparison.h"
#include "visualization/visualization.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto reveal_slot(const device float* const slots, const int columns, const int2 limits, const float axis) -> int {
    const auto find = [&](const auto& self, const int2 span) -> int {
        const int middle = span.x + (span.y - span.x) / 2;
        return span.x == span.y ? span.x : self(self, axis < slots[columns * middle + 1] ? int2(span.x, middle) : int2(middle + 1, span.y));
    };
    return find(find, limits);
}

[[stitchable]] auto glyph_reveal(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device float* const slots,
    const int count,
    const device float* const lines,
    const int line_count,
    const float4 timing,
    const float4 styling) -> half4 {
    const float2 local = position - bounds.xy;
    const bool vertical = styling.z > 0.5F;
    const float2 axes = vertical ? local.yx : local;
    const float2 transverse = vertical ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
    const int row = reveal_slot(lines, 4, int2(0, line_count / 4), axes.y);
    const auto line = [&]() {
        const float2 span = float2(lines[4 * row], lines[4 * row + 1]);
        const int2 limits = metal::min(int2(float2(lines[4 * row + 2], lines[4 * row + 3])), count / 3);
        const int index = reveal_slot(slots, 3, limits, axes.x);
        const auto shade = [&]() {
            const float rank = slots[3 * index + 2];
            const float t = metal::saturate((timing.x - timing.y * rank) / timing.z);
            const float eased = smootherstep(0.0F, 1.0F, t);
            const float offset = -styling.x * (1.0F - eased);
            const float radius = styling.y * (1.0F - eased);
            const auto tap = [&](const float step) {
                const float shifted = offset + step;
                const float v = axes.y + shifted;
                return v >= span.x && v < span.y ? layer.sample(position + transverse * shifted) : half4(0.0H);
            };
            return glyph_reveal_sample<half>(tap, radius) * half(glyph_reveal_opacity(local, eased, timing.w * styling.w));
        };
        return index < limits.y && axes.x >= slots[3 * index] ? shade() : layer.sample(position);
    };
    return row < line_count / 4 && axes.y >= lines[4 * row] ? line() : layer.sample(position);
}

[[stitchable]] auto glyph_reveal_group(const float2 position, const SwiftUI::Layer layer, const float4 controls) -> half4 {
    const float2 transverse = controls.w > 0.5F ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
    const auto tap = [&](const float step) { return layer.sample(position + transverse * step); };
    return glyph_reveal_sample<half>(tap, controls.y) * half(glyph_reveal_opacity(position, controls.x, controls.z));
}

static inline auto ramped(const device half4* const colors, const int count, const float level) -> half4 {
    const float ramp = level * float(count - 1);
    const int lo = int(metal::floor(ramp));
    return count > 0 ? metal::mix(colors[lo], colors[metal::min(lo + 1, count - 1)], half(metal::fract(ramp))) : half4(0.0H);
}

static inline auto gauge_arc(const float2 local, const float distance, const float angle, const float start, const float radius, const float sweep, const float half_width) -> float {
    const float2 end_angles = start + float2(0.0F, sweep);
    const float2 turns = 2.0F * end_angles;
    const float start_cap = metal::length_squared(local - radius * float2(metal::cospi(turns.x), metal::sinpi(turns.x)));
    const float end_cap = metal::length_squared(local - radius * float2(metal::cospi(turns.y), metal::sinpi(turns.y)));
    return (angle <= sweep ? metal::abs(distance - radius) : metal::fast::sqrt(metal::min(start_cap, end_cap))) - half_width;
}

[[stitchable]] auto radial_gauge(const float2 position,
    const half4 content,
    const float4 bounds,
    const float4 ring,
    const float4 decorations,
    const half4 track,
    const half4 ticks,
    const device half4* const colors,
    const int count) -> half4 {
    const float2 local = position - bounds.xy - bounds.zw * 0.5F;
    const float distance = metal::fast::length(local);
    const float band = decorations.w;
    const float available = metal::max(0.0F, metal::min(bounds.z, bounds.w) * 0.5F - decorations.y - metal::max(band, decorations.z));
    const float half_width = metal::min(ring.y * 0.5F, available * (ring.x > 1.0F ? 0.22F : 0.5F));
    const float radius = available - half_width;
    const float inner = metal::max(0.0F, radius - 2.0F * half_width - metal::min(band, half_width * 0.5F));
    const float angle = metal::fract(metal::precise::atan2(local.y, local.x) * (0.5F * M_1_PI_F) - ring.z);
    const float first = metal::saturate(ring.x);
    const float second = inner > 0.0F ? metal::saturate(ring.x - 1.0F) : 0.0F;
    const float outer_distance = gauge_arc(local, distance, angle, ring.z, radius, first, half_width);
    const float inner_distance = gauge_arc(local, distance, angle, ring.z, inner, second, half_width);
    const float tick_angle = metal::abs(metal::fract(angle * metal::max(decorations.x, 1.0F) + 0.5F) - 0.5F);
    const float tick_distance =
        metal::max(tick_angle * (2.0F * M_PI_F * radius) / metal::max(decorations.x, 1.0F) - band * 0.5F, metal::abs(distance - radius - half_width - decorations.y * 0.5F) - decorations.y * 0.5F);
    const float seam = metal::min(0.25F, (half_width + band) / metal::max(2.0F * M_PI_F * radius, band));
    const float phase = first >= 1.0F ? metal::mix(1.0F, angle, metal::smoothstep(0.0F, seam, angle)) : angle > first && angle > 0.5F ? 0.0F : metal::min(angle, first);
    const float progress = (inner_distance < outer_distance && second > 0.0F ? 1.0F + metal::min(angle, second) : phase) / metal::max(1.0F, ring.x);
    const half4 tint = ramped(colors, count, metal::saturate(progress));
    const float active_distance = metal::min(first > 0.0F ? outer_distance : INFINITY, second > 0.0F ? inner_distance : INFINITY);
    const half glow = half(decorations.z > 0.0F ? metal::fast::exp2(-3.0F * metal::max(0.0F, active_distance) / decorations.z) * ring.w : 0.0F);
    const half4 base = track * half(sdf_aa_fill(metal::abs(distance - radius) - half_width, band) * (second > 0.0F ? 0.7F : 1.0F));
    const half4 marked = ticks * half(decorations.x > 0.0F ? sdf_aa_fill(tick_distance, band) : 0.0F);
    const half4 lit = tint * metal::max(half(sdf_aa_fill(active_distance, band)), glow);
    const half4 shadowed = blend_normal_premul(blend_normal_premul(content, marked), base);
    return available > 0.0F && half_width > 0.0F ? blend_normal_premul(shadowed, lit) : content;
}

[[stitchable]] auto image_compare_layer(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const metal::texture2d<half> reference,
    const float4 alignment,
    const float4 geometry,
    const float4 style,
    const device half4* const colors,
    const int count) -> half4 {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    const float2 extent = metal::max(bounds.zw, float2(geometry.z));
    const float2 at = (position - bounds.xy) / extent;
    const float2 other = float2(metal::dot(alignment.xy, at), metal::dot(alignment.zw, at)) + geometry.xy;
    const half4 a = layer.sample(position);
    const half4 b = reference.sample(lookup, other);
    const uint traits = uint(geometry.w);
    const auto mode = static_cast<shader_comparison_mode>(traits & 3U);
    const auto difference = [&]() {
        const float2 texel = 1.0F / float2(reference.get_width(), reference.get_height());
        const auto first = [&](const float2 shift) { return float4(layer.sample(position + shift * geometry.z)); };
        const auto second = [&](const float2 shift) { return float4(reference.sample(lookup, other + shift * texel)); };
        const float2 measure = compare_magnitude(first, second, int(traits >> 3U), true);
        const float energy = metal::saturate((measure.x - style.z) * style.w);
        return ramped(colors, count, mode == shader_comparison_mode_signed_lightness ? 0.5F + metal::copysign(0.5F * energy, measure.y) : energy);
    };
    const bool vertical = (traits & 4U) != 0U;
    const float distance = (vertical ? at.y : at.x) - style.x;
    const float band = geometry.z / (vertical ? extent.y : extent.x);
    switch (mode) {
    case shader_comparison_mode_split:
        return metal::mix(a, b, half(metal::smoothstep(-0.5F * band, 0.5F * band, distance)));
    case shader_comparison_mode_blink:
        return style.y < 0.5F ? a : b;
    case shader_comparison_mode_perceptual:
    case shader_comparison_mode_signed_lightness:
        return difference();
    }
}
