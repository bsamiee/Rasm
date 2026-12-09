#include <metal_stdlib>

#include "metal/shaders/render/present.h"
#include "metal/shaders/shared/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);

// --- [MODELS] --------------------------------------------------------------------------

struct PresentVertex {
    float4 Position [[position]];
    float2 At;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] PresentVertex present_vertex(constant PresentUniforms& uniforms [[buffer(0)]], const uint id [[vertex_id]]) {
    const float2 corner = float2((id << 1U) & 2U, id & 2U);
    return {float4(corner.x * 2.0F - 1.0F, 1.0F - corner.y * 2.0F, 0.0F, 1.0F), float2(corner.x, uniforms.Flipped != 0U ? 1.0F - corner.y : corner.y)};
}

[[fragment]] float4 present_fragment(const PresentVertex in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant PresentUniforms& uniforms [[buffer(0)]]) {
    if (uniforms.Opacity == 0.0F) {
        return float4(0.0F);
    }
    if (uniforms.SoftwareLinear == 0U) {
        return source.sample(linear, in.At) * uniforms.Opacity;
    }
    const float2 extent = float2(source.get_width(), source.get_height());
    return bilinear(source, in.At * extent, WrapModeCodeClamp, WrapModeCodeClamp) * uniforms.Opacity;
}
