#include <metal_stdlib>

#include "metal/shaders/render/present.h"
#include "metal/shaders/shared/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);

// --- [MODELS] --------------------------------------------------------------------------

struct Present_vertex {
    float4 position [[position]];
    float2 at;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] Present_vertex present_vertex(constant Present_uniforms& uniforms [[buffer(0)]], const uint id [[vertex_id]]) {
    const float2 corner = float2((id << 1U) & 2U, id & 2U);
    return {float4(corner.x * 2.0F - 1.0F, 1.0F - corner.y * 2.0F, 0.0F, 1.0F), float2(corner.x, uniforms.flipped != 0U ? 1.0F - corner.y : corner.y)};
}

[[fragment]] float4 present_fragment(const Present_vertex in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_uniforms& uniforms [[buffer(0)]]) {
    if (uniforms.opacity == 0.0F) {
        return float4(0.0F);
    }
    if (uniforms.software_linear == 0U) {
        return source.sample(linear, in.at) * uniforms.opacity;
    }
    const float2 extent = float2(source.get_width(), source.get_height());
    return bilinear(source, in.at * extent, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp) * uniforms.opacity;
}
