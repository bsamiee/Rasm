#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/visualization.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "visualization/comparison.h"
#include "visualization/visualization.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int Fields>
static inline auto reveal_slot(const device float* const slots, const int2 limits, const float axis) -> int {
    const auto find = [&](const auto& self, const int2 span) -> int {
        const int middle = span.x + (span.y - span.x) / 2;
        return span.x == span.y ? span.x : self(self, axis < slots[Fields * middle + 1] ? int2(span.x, middle) : int2(middle + 1, span.y));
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
    const int line_total = line_count / 4;
    const int row = reveal_slot<4>(lines, int2(0, line_total), axes.y);
    const auto line = [&]() {
        const device float* const record = lines + 4 * row;
        const float2 span(record[0], record[1]);
        const int2 limits = metal::min(int2(float2(record[2], record[3])), count / 3);
        const int index = reveal_slot<3>(slots, limits, axes.x);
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
            return glyph_reveal_sample<half>(tap, radius) * half(glyph_reveal_opacity(local, eased, float2(timing.w, styling.w)));
        };
        return index < limits.y && axes.x >= slots[3 * index] ? shade() : layer.sample(position);
    };
    return row < line_total && axes.y >= lines[4 * row] ? line() : layer.sample(position);
}

[[stitchable]] auto glyph_reveal_group(const float2 position, const SwiftUI::Layer layer, const float4 controls, const float softness) -> half4 {
    const float2 transverse = controls.w > 0.5F ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
    const auto tap = [&](const float step) { return layer.sample(position + transverse * step); };
    return glyph_reveal_sample<half>(tap, controls.y) * half(glyph_reveal_opacity(position, controls.x, float2(controls.z, softness)));
}

static inline auto ramped(const device half4* const colors, const int count, const float level) -> half4 {
    const float ramp = level * float(count - 1);
    const int lo = int(metal::floor(ramp));
    return count > 0 ? metal::mix(colors[lo], colors[metal::min(lo + 1, count - 1)], half(metal::fract(ramp))) : half4(0.0H);
}

static inline auto gauge_arc(const float2 local, const float distance, const float angle, const float4 caps, const float radius, const float sweep, const float half_width) -> float {
    const float start_cap = metal::length_squared(local - radius * caps.xy);
    const float end_cap = metal::length_squared(local - radius * caps.zw);
    return (angle <= sweep ? metal::abs(distance - radius) : metal::fast::sqrt(metal::min(start_cap, end_cap))) - half_width;
}

struct Gauge {
    metal::float4x4 geometry;

    auto operator()(const Site at) const -> half4 {
        const float4 ring = geometry[0];
        const float4 decorations = geometry[1];
        const float4 style = geometry[2];
        const float4 caps = geometry[3];
        const float2 local = at.centered();
        const float distance = metal::fast::length(local);
        const float band = at.pixel;
        const float half_width = ring.y;
        const float radius = style.x;
        const float angle = metal::fract(metal::precise::atan2(local.y, local.x) * (0.5F * M_1_PI_F) - ring.z);
        const float first = metal::saturate(ring.x);
        const float second = style.y > 0.0F ? metal::saturate(ring.x - 1.0F) : 0.0F;
        const float outer = first > 0.0F ? gauge_arc(local, distance, angle, caps, radius, first, half_width) : INFINITY;
        const float inner = second > 0.0F ? gauge_arc(local, distance, angle, caps, style.y, second, half_width) : INFINITY;
        const float ticks = metal::max(decorations.x, 1.0F);
        const float tick_angle = metal::abs(metal::fract(angle * ticks + 0.5F) - 0.5F);
        const float tick_distance = metal::max(tick_angle * math_tau * radius / ticks - band * 0.5F, metal::abs(distance - radius - half_width - decorations.y * 0.5F) - decorations.y * 0.5F);
        const float seam = metal::min(0.25F, (half_width + band) / metal::max(math_tau * radius, band));
        const float phase = first >= 1.0F ? metal::mix(1.0F, angle, metal::smoothstep(0.0F, seam, angle)) : angle > first && angle > 0.5F ? 0.0F : metal::min(angle, first);
        const float progress = (inner < outer ? 1.0F + metal::min(angle, second) : phase) / metal::max(1.0F, ring.x);
        const half4 tint = ramped(at.colors + 2, int(decorations.w), metal::saturate(progress));
        const float active = metal::min(outer, inner);
        const half glow = half(first > 0.0F && decorations.z > 0.0F && style.w > 0.0F ? metal::fast::exp2(-style.w * metal::max(0.0F, active) / decorations.z) * ring.w : 0.0F);
        const half4 base = at.colors[0] * half(sdf_aa_fill(metal::abs(distance - radius) - half_width, band) * style.z);
        const half4 marked = at.colors[1] * half(decorations.x > 0.0F ? sdf_aa_fill(tick_distance, band) : 0.0F);
        const half4 lit = tint * metal::max(half(sdf_aa_fill(active, band)), glow);
        const half4 shadowed = blend_normal_premul(blend_normal_premul(at.color, marked), base);
        return half_width > 0.0F ? blend_normal_premul(shadowed, lit) : at.color;
    }
};

INSTANTIATE_EFFECT("radial_gauge", color_effect, Gauge);
INSTANTIATE_KERNEL("image_radial_gauge", image_effect, Gauge);

[[stitchable]] auto image_compare_layer(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const metal::texture2d<half> reference,
    const float4 alignment,
    const float4 geometry,
    const float4 style,
    const half4 gray,
    const half4 red,
    const device half4* const colors,
    const int count) -> half4 {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    const float2 extent = metal::max(bounds.zw, float2(geometry.z));
    const float2 at = (position - bounds.xy) / extent;
    const float2 other = float2(metal::dot(alignment.xy, at), metal::dot(alignment.zw, at)) + geometry.xy;
    const uint traits = uint(geometry.w);
    const auto mode = static_cast<shader_comparison_mode>(traits & 3U);
    const auto difference = [&]() {
        const float2 texel = 1.0F / float2(reference.get_width(), reference.get_height());
        const auto first = [&](const float2 shift) { return float4(layer.sample(position + shift * geometry.z)); };
        const auto second = [&](const float2 shift) { return float4(reference.sample(lookup, other + shift * texel)); };
        const float2 measure = compare_magnitude(first, second, int(traits >> 3U), swiftui_display_encoding(gray, red));
        const float energy = metal::saturate((measure.x - style.z) * style.w);
        return ramped(colors, count, mode == shader_comparison_mode_signed_lightness ? 0.5F + metal::copysign(0.5F * energy, measure.y) : energy);
    };
    const bool vertical = (traits & 4U) != 0U;
    const float distance = (vertical ? at.y : at.x) - style.x;
    const float band = geometry.z / (vertical ? extent.y : extent.x);
    switch (mode) {
    case shader_comparison_mode_split:
        return metal::mix(layer.sample(position), reference.sample(lookup, other), half(metal::smoothstep(-0.5F * band, 0.5F * band, distance)));
    case shader_comparison_mode_blink:
        return style.y < 0.5F ? layer.sample(position) : reference.sample(lookup, other);
    case shader_comparison_mode_perceptual:
    case shader_comparison_mode_signed_lightness:
        return difference();
    }
}
