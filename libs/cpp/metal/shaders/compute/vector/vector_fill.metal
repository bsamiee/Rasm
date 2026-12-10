#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/vector.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Vector_tile_attachment {
    half4 color [[color(0)]];
    float4 winding [[color(1)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto reaches(const rasm_vector_primitive primitive, const float2 low, const float2 high) -> bool {
    const float pad = vector_pad(primitive);
    return metal::all(float4(high, primitive.bounds.xy + primitive.bounds.zw + pad) >= float4(primitive.bounds.xy - pad, low));
}

inline auto composite_primitive(const rasm_vector_primitive primitive, const float pixel_width) {
    const auto layer = [scale = 1.0F / metal::max(pixel_width, 1e-4F)](const half4 backdrop, const float4 color, const float signed_distance) {
        const float coverage = metal::saturate(0.5F - signed_distance * scale);
        return blend_normal_premul(backdrop, premul_safe(half4(half3(color.rgb), half(color.a * coverage))));
    };
    return [=](const half4 backdrop, const float2 field) {
        const bool inside = (int(metal::rint(field.x)) & metal::select(~0, 1, primitive.fill_rule == rasm_vector_fill_rule_even_odd)) != 0;
        const half4 filled = layer(backdrop, primitive.fill_color, metal::select(field.y, -field.y, inside));
        return primitive.stroke_width > 0.0F ? layer(filled, primitive.stroke_color, field.y - 0.5F * primitive.stroke_width) : filled;
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[fragment]] auto vector_resolve_fragment(const Vector_vertex_out in [[stage_in]], const Vector_tile_attachment tile, const device rasm_vector_primitive* const primitives [[buffer(1)]])
    -> Vector_tile_attachment {
    const float pixel_width = metal::max(metal::length(metal::dfdx(in.sample_point)), metal::length(metal::dfdy(in.sample_point)));
    return Vector_tile_attachment{
        composite_primitive(primitives[in.primitive_index], pixel_width)(tile.color, tile.winding.rg),
        float4(0.0F),
    };
}

[[kernel]] void vector_tile_bin(constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                const device rasm_vector_primitive* const primitives [[buffer(1)]],
                                device rasm_vector_tile_bin* const bins [[buffer(2)]],
                                device uint* const tile_primitives [[buffer(3)]],
                                const uint2 tile_id [[thread_position_in_grid]],
                                const uint2 tiles [[threads_per_grid]]) {
    const uint index = tile_id.y * tiles.x + tile_id.x;
    const rasm_vector_tile_bin bin = bins[index];
    const float2 low = float2(tile_id * uniforms.tile_size);
    const auto placed = [=, high = low + float(uniforms.tile_size)](const uint slot, const uint p) -> uint {
        const bool overlaps = reaches(primitives[p], low, high);
        if (overlaps) {
            tile_primitives[slot] = p;
        }
        return slot + uint(overlaps);
    };
    const auto binned = [=, end = bin.offset + bin.count](const auto& self, const uint slot, const uint p) -> uint {
        return p < uniforms.primitive_count && slot < end ? self(self, placed(slot, p), p + 1U) : slot;
    };
    bins[index].count = binned(binned, bin.offset, 0U) - bin.offset;
}

[[kernel]] void vector_resolve_compute(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                       constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                       const device rasm_vector_primitive* const primitives [[buffer(1)]],
                                       const device float2* const points [[buffer(2)]],
                                       const uint2 gid [[thread_position_in_grid]]) {
    const float2 pixel = float2(gid) + 0.5F;
    const auto layered = [=](const half4 backdrop, const device rasm_vector_primitive& primitive) {
        return reaches(primitive, pixel, pixel) ? composite_primitive(primitive, 1.0F)(backdrop, vector_field(primitive, points, pixel)) : backdrop;
    };
    const auto resolved = [=](const auto& self, const half4 backdrop, const uint p) -> half4 { return p < uniforms.primitive_count ? self(self, layered(backdrop, primitives[p]), p + 1U) : backdrop; };
    output.write(resolved(resolved, premul_safe(half4(uniforms.background_color)), 0U), gid);
}
