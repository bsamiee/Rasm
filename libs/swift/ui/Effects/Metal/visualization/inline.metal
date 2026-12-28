#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "callable.h"
#include "comparison.h"
#include "graphics/effects/visualization.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/textures.h"
#include "visualization.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Gauge {
    shader_radial_gauge held;

    auto arc(const float2 local, const float turn, const float radius, const float sweep) const -> Shape_contour {
        const float distance = metal::length(local);
        const float2 start = local - radius * held.start_cap;
        const float2 end = local - radius * held.end_cap;
        const auto capped = [&] { return Shape_contour::around(metal::length_squared(start) < metal::length_squared(end) ? start : end, 0.5F * held.width); };
        return turn <= sweep ? Shape_contour{metal::abs(distance - radius) - 0.5F * held.width, safe_normalize(local), held.width} : capped();
    }

    auto ticked(const float2 local, const float turn) const -> Shape_contour {
        const float ticks = float(held.ticks);
        const auto frame = rotation(math_tau * (held.start + metal::round(turn * ticks) / ticks));
        const float2 point = local * frame - float2(held.radius + 0.5F * (held.width + held.tick_length), 0.0F);
        return Shape_contour::of(rounded_box(0.5F * float2(held.tick_length, held.tick_width), 0.0F), point).turned(frame);
    }

    auto operator()(const Site at) const -> float4 {
        const float2 local = at.centered();
        const float2 pixel(at.pixel);
        const float turn = metal::fract(metal::precise::atan2(local.y, local.x) / math_tau - held.start);
        const float2 sweep = metal::saturate(held.progress - float2(0.0F, 1.0F)) * float2(1.0F, held.inner_radius > 0.0F);
        const auto drawn = [&] {
            const Shape_contour none{INFINITY, float2(0.0F), 0.0F};
            const Shape_contour outer = sweep.x > 0.0F ? arc(local, turn, held.radius, sweep.x) : none;
            const Shape_contour inner = sweep.y > 0.0F ? arc(local, turn, held.inner_radius, sweep.y) : none;
            const bool second = inner.distance < outer.distance;
            const Shape_contour active = second ? inner : outer;
            const float radius = second ? held.inner_radius : held.radius;
            const float turns = second ? sweep.y : sweep.x;
            const float seam = metal::min((0.5F * held.width + at.pixel) / metal::max(math_tau * radius, at.pixel), 0.5F);
            const float whole = metal::mix(1.0F, turn, metal::smoothstep(0.0F, seam, turn));
            const float partly = metal::select(metal::min(turn, turns), 0.0F, turn > 0.5F * (1.0F + turns));
            const float place = float(second) + (turns >= 1.0F ? whole : partly);
            const float glow = held.glow_radius > 0.0F ? held.glow_opacity * metal::exp2(-held.glow_falloff * metal::max(active.distance, 0.0F) / held.glow_radius) : 0.0F;
            const float4 lit = ramp_sample(at.colors, 2U, held.colors, 0.0F, place / metal::max(held.progress, 1.0F)) * metal::max(active.area(pixel), sweep.x > 0.0F ? glow : 0.0F);
            const float4 ticks = held.ticks > 0U ? float4(at.colors[1]) * ticked(local, turn).area(pixel) : float4(0.0F);
            const float4 track =
                float4(at.colors[0]) * (held.track_opacity * Shape_contour{metal::abs(metal::length(local) - held.radius) - 0.5F * held.width, safe_normalize(local), held.width}.area(pixel));
            return source_over(source_over(source_over(at.color, ticks), track), lit);
        };
        return held.width > 0.0F ? drawn() : at.color;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("radial_gauge", Gauge);
INSTANTIATE_NAMED_EFFECT("image_radial_gauge", Gauge);

[[stitchable]] auto glyph_reveal(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device void* const lines,
    const int,
    const device void* const slots,
    const int) -> half4 {
    const auto unchanged = [&] { return layer.sample(position); };
    return load_record<shader_glyph_reveal>(record, size, unchanged, [&](const shader_glyph_reveal reveal) {
        const device shader_reveal_line* const rows = static_cast<const device shader_reveal_line*>(lines);
        const device shader_reveal_slot* const glyphs = static_cast<const device shader_reveal_slot*>(slots);
        const float2 local = position - bounds.xy;
        const float2 axes = reveal.vertical != 0U ? local.yx : local;
        const float2 transverse = reveal.vertical != 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
        const uint row = partition_point(0U, reveal.lines, [&](const uint index) { return rows[index].end <= axes.y; });
        const auto lined = [&] {
            const shader_reveal_line line = rows[row];
            const uint slot = partition_point(line.first, line.last, [&](const uint index) { return glyphs[index].end <= axes.x; });
            const auto shown = [&] {
                const float phase = smootherstep(metal::saturate((reveal.elapsed - reveal.stagger * glyphs[slot].rank) / reveal.duration));
                const float left = 1.0F - phase;
                const auto tap = [&](const float shift) {
                    const float offset = shift - reveal.rise * left;
                    const float place = axes.y + offset;
                    return place >= line.start && place < line.end ? layer.sample(position + transverse * offset) : half4(0.0H);
                };
                return swept(tap, reveal.blur * left) * half(reveal_opacity(local, phase, reveal.grain, reveal.softness));
            };
            return slot < line.last && axes.x >= glyphs[slot].start ? shown() : unchanged();
        };
        return row < reveal.lines && axes.y >= rows[row].start ? lined() : unchanged();
    });
}

[[stitchable]] auto glyph_reveal_group(const float2 position, const SwiftUI::Layer layer, const device void* const record, const int size) -> half4 {
    return load_record<shader_group_reveal>(
        record,
        size,
        [&] { return layer.sample(position); },
        [&](const shader_group_reveal reveal) {
            const float2 transverse = reveal.vertical != 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
            return swept([&](const float shift) { return layer.sample(position + transverse * shift); }, reveal.blur) * half(reveal_opacity(position, reveal.phase, reveal.grain, reveal.softness));
        });
}

[[stitchable]] auto image_compare_layer(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> candidate) -> half4 {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    return load_record<shader_image_comparison>(
        record,
        size,
        [&] { return layer.sample(position); },
        [&](const shader_image_comparison held) {
            const Comparison comparison{held};
            const float pixel = swiftui_pixel_width(position);
            const float2 at = (position - bounds.xy) / metal::max(bounds.zw, float2(1e-4F));
            const float2 other = comparison.aligned(at);
            const auto compared = [&] {
                const auto encoding = swiftui_display_encoding(palette[0], palette[1]);
                const float2 texel = 1.0F / float2(texture_extent(candidate));
                const auto first = [&](const float2 shift) { return oklab_premultiplied(float4(layer.sample(position + shift * pixel)), encoding); };
                const auto second = [&](const float2 shift) { return oklab_premultiplied(float4(candidate.sample(lookup, other + shift * texel)), encoding); };
                return half4(ramp_sample(palette, 2U, held.colors, 0.0F, comparison.level(first, second)));
            };
            const auto divided = [&] { return metal::mix(layer.sample(position), candidate.sample(lookup, other), half(comparison.behind(at, pixel / bounds.zw))); };
            return held.mode == shader_comparison_mode_split ? divided() : compared();
        });
}
