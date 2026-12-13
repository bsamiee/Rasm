#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_zero(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uint& initialized [[buffer(0)]], const uint2 gid [[thread_position_in_grid]]) {
    if (initialized == 0U) {
        output.write(float4(0.0F), gid);
    }
}

[[kernel]] void field_copy(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(input.read(gid), gid);
}

[[kernel]] void field_liquify(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> displacement [[texture(1)]],
    constant float2& center [[buffer(0)]],
    constant float2& translation [[buffer(1)]],
    constant float& radius [[buffer(2)]],
    constant float& radial_strength [[buffer(3)]],
    constant float& rotation [[buffer(4)]],
    const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(relaxed)
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 p = float2(gid) + 0.5F;
    const float2 radial = p - center;
    const float2 unit = radial / metal::max(radius, 0.5F);
    const float falloff = metal::saturate(1.0F - metal::length_squared(unit));
    const float weight = falloff * falloff;
    const float2 rotated = ::rotation(-rotation * weight) * radial;
    const float2 increment = rotated * metal::exp2(metal::clamp(radial_strength * weight, -16.0F, 16.0F)) - radial - translation * weight;
    const float2 sample_position = metal::clamp(p + increment, float2(0.5F), float2(output.get_width(), output.get_height()) - 0.5F);
    const float2 previous = displacement.sample(linear, sample_position).xy;
    output.write(float4(sample_position - p + previous, 0.0F, 1.0F), gid);
}

[[kernel]] void field_liquify_render(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> displacement [[texture(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(relaxed)
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    output.write(source.sample(linear, float2(gid) + 0.5F + displacement.read(gid).xy), gid);
}
