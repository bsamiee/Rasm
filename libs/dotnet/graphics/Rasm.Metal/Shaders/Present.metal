#include <metal_stdlib>
using namespace metal;

// --- [MODELS] --------------------------------------------------------------------------

struct PresentVertex {
    float4 position [[position]];
    float2 uv;
};

struct PresentUniforms {
    float opacity;
    uint flip_y;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

vertex PresentVertex present_vertex(uint id [[vertex_id]], constant PresentUniforms& uniforms [[buffer(0)]]) {
    float2 uv = float2((id << 1U) & 2U, id & 2U);
    PresentVertex out;
    out.position = float4(uv.x * 2.0F - 1.0F, 1.0F - uv.y * 2.0F, 0.0F, 1.0F);
    out.uv = float2(uv.x, uniforms.flip_y != 0U ? 1.0F - uv.y : uv.y);
    return out;
}

fragment float4 present_fragment(PresentVertex in [[stage_in]], texture2d<float> source [[texture(0)]], sampler linear [[sampler(0)]], constant PresentUniforms& uniforms [[buffer(0)]]) {
    return source.sample(linear, in.uv) * uniforms.opacity;
}
