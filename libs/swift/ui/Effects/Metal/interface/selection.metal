#include <metal_stdlib>

#include "graphics/effects/interface_effects.h"
#include "graphics/effects/pair.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void interface_selection_ants_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> distance [[texture(1)]],
    const metal::texture2d<float> source [[texture(2)]],
    constant shader_interface_effect_uniforms& uniforms [[buffer(0)]],
    const uint2 at [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 point = float2(at) + 0.5F;
    const float2 uv = point / extent;
    const float encoded = distance.sample(linear, uv).r;
    const float field = uniforms.timing.x > 0.0F ? (2.0F * encoded - 1.0F) * uniforms.timing.x : encoded;
    const float4 backdrop = metal::is_null_texture(source) ? float4(0.0F) : source.sample(linear, uv);
    output.write(pair_over(interface_selection_edge(point, field, uniforms), backdrop), at);
}
