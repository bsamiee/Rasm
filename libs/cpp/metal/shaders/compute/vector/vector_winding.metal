#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/vector.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Vector_winding_out {
    float4 winding [[color(1)]];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto vector_quad_vertex(const uint vertex_id [[vertex_id]],
                                   const uint instance_id [[instance_id]],
                                   constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                   const device rasm_vector_primitive* const primitives [[buffer(1)]]) -> Vector_vertex_out {
    const float2 corner = float2((uint2(vertex_id) >> uint2(0U, 1U)) & 1U);
    const rasm_vector_primitive primitive = primitives[instance_id];
    const float pad = vector_pad(primitive);
    const float2 origin = primitive.bounds.xy - pad;
    const float2 size = primitive.bounds.zw + 2.0F * pad;
    const float2 pixel = origin + corner * size;
    const float2 viewport = float2(metal::max(uint2(uniforms.viewport_width, uniforms.viewport_height), 1U));
    const float2 ndc = (pixel / viewport) * 2.0F - 1.0F;
    return Vector_vertex_out{
        float4(ndc.x, -ndc.y, 0.0F, 1.0F),
        pixel,
        instance_id,
    };
}

[[fragment]] auto vector_winding_fragment(const Vector_vertex_out in [[stage_in]], const device rasm_vector_primitive* const primitives [[buffer(1)]], const device float2* const points [[buffer(2)]])
    -> Vector_winding_out {
    return Vector_winding_out{
        float4(vector_field(primitives[in.primitive_index], points, in.sample_point), 0.0F, 1.0F),
    };
}
