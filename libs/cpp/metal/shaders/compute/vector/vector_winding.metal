#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/math.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Vector_vertex_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};

struct Vector_winding_out {
    float4 winding [[color(1)]];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto vector_quad_vertex(const uint vertex_id [[vertex_id]],
                                   const uint instance_id [[instance_id]],
                                   constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                   const device rasm_vector_primitive* const primitives [[buffer(1)]]) -> Vector_vertex_out {
    const float2 corner = float2((vertex_id & 1U) != 0U ? 1.0F : 0.0F, (vertex_id & 2U) != 0U ? 1.0F : 0.0F);
    const rasm_vector_primitive primitive = primitives[instance_id];
    const float pad = 0.5F * metal::max(primitive.stroke_width, 0.0F) + 2.0F;
    const float2 origin = primitive.bounds.xy - pad;
    const float2 size = primitive.bounds.zw + 2.0F * pad;
    const float2 pixel = origin + corner * size;
    const float2 viewport = float2(float(metal::max(uniforms.viewport_width, 1U)), float(metal::max(uniforms.viewport_height, 1U)));
    const float2 ndc = (pixel / viewport) * 2.0F - 1.0F;
    return Vector_vertex_out{
        float4(ndc.x, -ndc.y, 0.0F, 1.0F),
        pixel,
        instance_id,
    };
}

[[fragment]] auto vector_winding_fragment(const Vector_vertex_out in [[stage_in]], const device rasm_vector_primitive* const primitives [[buffer(1)]], const device float2* const points [[buffer(2)]])
    -> Vector_winding_out {
    const rasm_vector_primitive primitive = primitives[in.primitive_index];
    const uint count = primitive.point_count;
    int winding = 0;
    float min_dist_sq = FLT_MAX;
    for (uint i = 0U; i + 2U < count; i += 2U) {
        const float2 p0 = points[primitive.point_offset + i];
        const float2 p1 = points[primitive.point_offset + i + 1U];
        const float2 p2 = points[primitive.point_offset + i + 2U];
        winding += sq_bezier_winding(p0 - in.sample_point, p1 - in.sample_point, p2 - in.sample_point);
        min_dist_sq = metal::min(min_dist_sq, sq_bezier_distance_sq(in.sample_point, p0, p1, p2));
    }
    return Vector_winding_out{
        float4(float(winding), metal::sqrt(min_dist_sq), 0.0F, 1.0F),
    };
}
