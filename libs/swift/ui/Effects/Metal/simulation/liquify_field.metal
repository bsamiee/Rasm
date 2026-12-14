#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Liquify_stroke {
    float2 center;
    float2 translation;
    float radius;
    float radial_strength;
    float rotation;
};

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
    const device Liquify_stroke* const strokes [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(relaxed)
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 last = float2(output.get_width(), output.get_height()) - 0.5F;
    const float2 p = float2(gid) + 0.5F;
    const auto origin = [&](const float2 at, const device Liquify_stroke& stroke) {
        const float2 radial = at - stroke.center;
        const float falloff = metal::saturate(1.0F - metal::length_squared(radial / metal::max(stroke.radius, 0.5F)));
        const float weight = falloff * falloff;
        const float2 turned = rotation(-stroke.rotation * weight) * radial;
        return metal::clamp(stroke.center + turned * metal::fast::exp2(metal::clamp(stroke.radial_strength * weight, -16.0F, 16.0F)) - stroke.translation * weight, 0.5F, last);
    };
    const auto traced = [&](const auto& self, const uint remaining, const float2 at) -> float2 { return remaining > 0U ? self(self, remaining - 1U, origin(at, strokes[remaining - 1U])) : at; };
    const float2 start = traced(traced, count, p);
    const float2 offset = start - p + displacement.sample(linear, start).xy;
    displaced.write(float4(offset, 0.0F, 1.0F), gid);
    output.write(source.sample(linear, p + offset), gid);
}
