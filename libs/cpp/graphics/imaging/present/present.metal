#include <metal_stdlib>

#include "graphics/imaging/present/present.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear(metal::filter::linear);

// --- [MODELS] --------------------------------------------------------------------------

struct Present_vertex {
    float4 position [[position]];
    float2 at;
    float side [[clip_distance]];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] Present_vertex present_vertex(constant Present_uniforms& uniforms [[buffer(0)]], const uint id [[vertex_id]]) {
    const float2 corner = float2((id << 1U) & 2U, id & 2U);
    const float2 start = float2(uniforms.half_plane.start);
    const float2 along = float2(uniforms.half_plane.end) - start;
    return {
        float4(metal::fma(corner, float2(2.0F, -2.0F), float2(-1.0F, 1.0F)), 0.0F, 1.0F),
        float2(corner.x, uniforms.flipped != 0U ? 1.0F - corner.y : corner.y),
        metal::dot(float2(along.y, -along.x), corner - start)
    };
}

[[fragment]] float4 present_fragment(const Present_vertex in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_uniforms& uniforms [[buffer(0)]]) {
    return uniforms.opacity == 0.0F
               ? float4(0.0F)
               : uniforms.opacity
                     * (uniforms.software_linear != 0U ? bilinear(source, in.at * float2(source.get_width(), source.get_height()), rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp)
                                                       : source.sample(linear, in.at));
}
