#include <metal_stdlib>

#include "graphics/effects/warp.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint liquify_most_strokes = 1U << 16U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void field_zero(metal::texture2d<float, metal::access::write> output [[texture(0)]], const uint2 gid [[thread_position_in_grid]]) { output.write(float4(0.0F), gid); }

[[kernel]] void field_copy(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(input.read(gid), gid);
}

[[kernel]] void field_liquify_render(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> displaced [[texture(1)]],
    metal::texture2d<float, metal::access::read> displacement [[texture(2)]],
    metal::texture2d<float, metal::access::sample> source [[texture(3)]],
    const device shader_liquify* const strokes [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent = float2(output.get_width(), output.get_height());
    const auto mirrored = [&](const float2 point) {
        const auto fold = [&] { return float2(folded(metal_wrap_mode_code_mirror, point.x, extent.x, 0.0F).x, folded(metal_wrap_mode_code_mirror, point.y, extent.y, 0.0F).x); };
        return metal::all(point >= 0.5F) && metal::all(point <= extent - 0.5F) ? point : metal::clamp(fold(), 0.5F, extent - 0.5F);
    };
    const float2 p = float2(gid) + 0.5F;
    const auto origin = [&](const float2 at, const shader_liquify stroke) __attribute__((always_inline)) {
        const auto warped = [&] {
            const float2 previous = brushed(at, stroke.center, stroke.travel, stroke.radius, stroke.pressure, stroke.turn, stroke.falloff);
            return metal::all(metal::isfinite(previous)) ? mirrored(previous) : at;
        };
        return metal::all(metal::abs(at - stroke.center) < stroke.radius) ? warped() : at;
    };
    const float2 start = fold(Steps<liquify_most_strokes>(count), p, [&](const uint index, const float2 at) { return origin(at, strokes[count - 1U - index]); });
    const auto interpolated = [&] {
        constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
        const float2 texel = start - 0.5F;
        const int2 first = int2(metal::floor(texel));
        const float2 phase = metal::fract(texel);
        const auto [upper_left, upper_right] = displacement.block_read<2, 1>(edge, first);
        const auto [lower_left, lower_right] = displacement.block_read<2, 1>(edge, first, int2(0, 1));
        return metal::mix(metal::mix(upper_left.xy, upper_right.xy, phase.x), metal::mix(lower_left.xy, lower_right.xy, phase.x), phase.y);
    };
    const float2 history = metal::all(start == p) ? displacement.read(gid).xy : interpolated();
    displaced.write(float4(start - p + history, 0.0F, 1.0F), gid);
    output.write(source.sample(linear, mirrored(start + history)), gid);
}
