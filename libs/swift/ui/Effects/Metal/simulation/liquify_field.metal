#include <metal_stdlib>

#include "graphics/effects/warp.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/primitives.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_zero(metal::texture2d<float, metal::access::write> output [[texture(0)]], const uint2 gid [[thread_position_in_grid]]) { output.write(float4(0.0F), gid); }

[[kernel]] void field_copy(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(input.read(gid), gid);
}

[[kernel]] void field_liquify_render(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> displaced [[texture(1)]],
    metal::texture2d<float, metal::access::sample> displacement [[texture(2)]],
    metal::texture2d<float, metal::access::sample> source [[texture(3)]],
    const device shader_liquify* const strokes [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(relaxed)
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent = float2(output.get_width(), output.get_height());
    const auto mirrored = [&](const float2 point) {
        return metal::clamp(float2(folded(metal_wrap_mode_code_mirror, point.x, extent.x, 0.0F).x, folded(metal_wrap_mode_code_mirror, point.y, extent.y, 0.0F).x), 0.5F, extent - 0.5F);
    };
    const float2 p = float2(gid) + 0.5F;
    const auto origin = [&](const float2 at, const shader_liquify stroke) { return mirrored(brushed(at, stroke.center, stroke.travel, stroke.radius, stroke.pressure, stroke.turn, stroke.falloff)); };
    const auto traced = [&](const auto& self, const uint remaining, const float2 at) -> float2 { return remaining > 0U ? self(self, remaining - 1U, origin(at, strokes[remaining - 1U])) : at; };
    const float2 start = traced(traced, count, p);
    const float2 offset = start - p + displacement.sample(linear, start).xy;
    displaced.write(float4(offset, 0.0F, 1.0F), gid);
    output.write(source.sample(linear, mirrored(p + offset)), gid);
}
