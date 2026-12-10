#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Vector_tile_attachment {
    half4 color [[color(0)]];
    float4 winding [[color(1)]];
};

struct Vector_resolve_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};

struct Vector_resolve_attachment {
    half4 color [[color(0)]];
    float4 winding [[color(1)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto primitive_inside(const float winding, const rasm_vector_fill_rule rule) -> bool {
    const int integer_winding = int(metal::rint(winding));
    return rule == rasm_vector_fill_rule_even_odd ? (integer_winding & 1) != 0 : integer_winding != 0;
}

inline auto composite_primitive(const half4 backdrop, const rasm_vector_primitive primitive, const float winding, const float edge_distance, const float pixel_width) -> half4 {
    const bool inside = primitive_inside(winding, primitive.fill_rule);
    const float signed_distance = inside ? -edge_distance : edge_distance;
    const float width = metal::max(pixel_width, 1e-4F);
    const float fill_cov = metal::saturate(0.5F - signed_distance / width);
    const half4 fill_src = premul_safe(half4(half3(primitive.fill_color.rgb), half(primitive.fill_color.a * fill_cov)));
    half4 resolved = blend_normal_premul(backdrop, fill_src);
    if (primitive.stroke_width > 0.0F && primitive.stroke_color.a > 0.0F) {
        const float stroke_dist = edge_distance - 0.5F * primitive.stroke_width;
        const float stroke_cov = metal::saturate(0.5F - stroke_dist / width);
        const half4 stroke_src = premul_safe(half4(half3(primitive.stroke_color.rgb), half(primitive.stroke_color.a * stroke_cov)));
        resolved = blend_normal_premul(resolved, stroke_src);
    }
    return resolved;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto vector_resolve_vertex(const uint vertex_id [[vertex_id]],
                                      const uint instance_id [[instance_id]],
                                      constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                      const device rasm_vector_primitive* const primitives [[buffer(1)]]) -> Vector_resolve_out {
    const float2 corner = float2((vertex_id & 1U) != 0U ? 1.0F : 0.0F, (vertex_id & 2U) != 0U ? 1.0F : 0.0F);
    const rasm_vector_primitive primitive = primitives[instance_id];
    const float pad = 0.5F * metal::max(primitive.stroke_width, 0.0F) + 2.0F;
    const float2 origin = primitive.bounds.xy - pad;
    const float2 size = primitive.bounds.zw + 2.0F * pad;
    const float2 pixel = origin + corner * size;
    const float2 viewport = float2(float(metal::max(uniforms.viewport_width, 1U)), float(metal::max(uniforms.viewport_height, 1U)));
    const float2 ndc = (pixel / viewport) * 2.0F - 1.0F;
    return Vector_resolve_out{
        float4(ndc.x, -ndc.y, 0.0F, 1.0F),
        pixel,
        instance_id,
    };
}

[[fragment]] auto vector_resolve_fragment(const Vector_resolve_out in [[stage_in]], const Vector_tile_attachment tile, const device rasm_vector_primitive* const primitives [[buffer(1)]])
    -> Vector_resolve_attachment {
    const rasm_vector_primitive primitive = primitives[in.primitive_index];
    const float pixel_width = metal::max(
        metal::max(metal::length(float2(metal::dfdx(in.sample_point.x), metal::dfdx(in.sample_point.y))), metal::length(float2(metal::dfdy(in.sample_point.x), metal::dfdy(in.sample_point.y)))),
        1e-4F);
    return Vector_resolve_attachment{
        composite_primitive(tile.color, primitive, tile.winding.r, tile.winding.g, pixel_width),
        float4(0.0F),
    };
}

[[kernel]] void vector_tile_bin(constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                const device rasm_vector_primitive* const primitives [[buffer(1)]],
                                device rasm_vector_tile_bin* const bins [[buffer(2)]],
                                device uint* const tile_primitives [[buffer(3)]],
                                const uint2 tile_id [[thread_position_in_grid]]) {
    const uint tile_size = metal::max(uniforms.tile_size, 1U);
    const uint tiles_x = (uniforms.viewport_width + tile_size - 1U) / tile_size;
    const uint tiles_y = (uniforms.viewport_height + tile_size - 1U) / tile_size;
    if (tile_id.x >= tiles_x || tile_id.y >= tiles_y) {
        return;
    }
    const float2 tile_min = float2(tile_id * tile_size);
    const float2 tile_max = tile_min + float2(float(tile_size));
    const uint bin_index = tile_id.y * tiles_x + tile_id.x;
    const rasm_vector_tile_bin bin = bins[bin_index];
    uint written = 0U;
    for (uint p = 0U; p < uniforms.primitive_count && written < bin.count; ++p) {
        const rasm_vector_primitive primitive = primitives[p];
        const float pad = 0.5F * metal::max(primitive.stroke_width, 0.0F) + 2.0F;
        const float2 box_min = primitive.bounds.xy - pad;
        const float2 box_max = primitive.bounds.xy + primitive.bounds.zw + pad;
        if (box_max.x >= tile_min.x && box_min.x <= tile_max.x && box_max.y >= tile_min.y && box_min.y <= tile_max.y) {
            tile_primitives[bin.offset + written] = p;
            written += 1U;
        }
    }
    bins[bin_index].count = written;
}

[[kernel]] void vector_resolve_compute(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                       constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                       const device rasm_vector_primitive* const primitives [[buffer(1)]],
                                       const device float2* const points [[buffer(2)]],
                                       const uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    const float2 pixel = float2(gid) + 0.5F;
    half4 accum = premul_safe(half4(uniforms.background_color));
    for (uint p = 0U; p < uniforms.primitive_count; ++p) {
        const rasm_vector_primitive primitive = primitives[p];
        const float pad = 0.5F * metal::max(primitive.stroke_width, 0.0F) + 2.0F;
        const float2 box_min = primitive.bounds.xy - pad;
        const float2 box_max = primitive.bounds.xy + primitive.bounds.zw + pad;
        if (pixel.x < box_min.x || pixel.x > box_max.x || pixel.y < box_min.y || pixel.y > box_max.y) {
            continue;
        }
        int winding = 0;
        float min_dist_sq = FLT_MAX;
        for (uint i = 0U; i + 2U < primitive.point_count; i += 2U) {
            const float2 p0 = points[primitive.point_offset + i];
            const float2 p1 = points[primitive.point_offset + i + 1U];
            const float2 p2 = points[primitive.point_offset + i + 2U];
            winding += sq_bezier_winding(p0 - pixel, p1 - pixel, p2 - pixel);
            min_dist_sq = metal::min(min_dist_sq, sq_bezier_distance_sq(pixel, p0, p1, p2));
        }
        accum = composite_primitive(accum, primitive, float(winding), metal::sqrt(min_dist_sq), 1.0F);
    }
    output.write(accum, gid);
}
