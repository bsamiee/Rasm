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

struct Vector_resolve_in {
    float2 sample_point;
    uint primitive_index [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto composite_primitive(const rasm_vector_primitive primitive, const float pixel_width) {
    const auto layer = [width = metal::max(pixel_width, 1e-4F)](const half4 backdrop, const float4 color, const float signed_distance) {
        const float coverage = metal::saturate(0.5F - signed_distance / width);
        return blend_normal_premul(backdrop, premul_safe(half4(half3(color.rgb), half(color.a * coverage))));
    };
    return [=](const half4 backdrop, const float2 field) {
        const bool inside = (int(metal::rint(field.x)) & metal::select(~0, 1, primitive.fill_rule == rasm_vector_fill_rule_even_odd)) != 0;
        const half4 filled = layer(backdrop, primitive.fill_color, metal::select(field.y, -field.y, inside));
        return metal::select(filled, layer(filled, primitive.stroke_color, field.y - 0.5F * primitive.stroke_width), primitive.stroke_width > 0.0F);
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[fragment]] auto vector_resolve_fragment(const Vector_resolve_in in [[stage_in]], const Vector_tile_attachment tile, const device rasm_vector_primitive* const primitives [[buffer(1)]])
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
    const float2 tile_min = float2(tile_id * uniforms.tile_size);
    device rasm_vector_tile_bin& bin = bins[tile_id.y * tiles.x + tile_id.x];
    const auto placed = [=](const uint slot, const uint p) -> uint {
        const rasm_vector_primitive primitive = primitives[p];
        const float pad = 0.5F * metal::max(primitive.stroke_width, 0.0F) + 2.0F;
        const bool overlaps = metal::all(tile_min + float(uniforms.tile_size) >= primitive.bounds.xy - pad) && metal::all(tile_min <= primitive.bounds.xy + primitive.bounds.zw + pad);
        if (overlaps) {
            tile_primitives[slot] = p;
        }
        return slot + uint(overlaps);
    };
    const auto binned = [=, end = bin.offset + bin.count](const auto& self, const uint slot, const uint p) -> uint {
        return p < uniforms.primitive_count && slot < end ? self(self, placed(slot, p), p + 1U) : slot;
    };
    bin.count = binned(binned, bin.offset, 0U) - bin.offset;
}

[[kernel]] void vector_resolve_compute(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                       constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                       const device rasm_vector_primitive* const primitives [[buffer(1)]],
                                       const device float2* const points [[buffer(2)]],
                                       const uint2 gid [[thread_position_in_grid]]) {
    const float2 pixel = float2(gid) + 0.5F;
    const auto joined = [=](const float2 field, const float2 p0, const float2 p1, const float2 p2) {
        return float2(field.x + float(sq_bezier_winding(p0 - pixel, p1 - pixel, p2 - pixel)), metal::min(field.y, sq_bezier_distance_sq(pixel, p0, p1, p2)));
    };
    const auto traced = [=](const auto& self, const float2 field, const uint at, const uint last) -> float2 {
        return at + 2U < last ? self(self, joined(field, points[at], points[at + 1U], points[at + 2U]), at + 2U, last) : float2(field.x, metal::sqrt(field.y));
    };
    const auto layered = [=](const half4 backdrop, const rasm_vector_primitive primitive) {
        const float pad = 0.5F * metal::max(primitive.stroke_width, 0.0F) + 2.0F;
        const bool covers = metal::all(pixel >= primitive.bounds.xy - pad) && metal::all(pixel <= primitive.bounds.xy + primitive.bounds.zw + pad);
        return covers ? composite_primitive(primitive, 1.0F)(backdrop, traced(traced, float2(0.0F, FLT_MAX), primitive.point_offset, primitive.point_offset + primitive.point_count)) : backdrop;
    };
    const auto resolved = [=](const auto& self, const half4 backdrop, const uint p) -> half4 { return p < uniforms.primitive_count ? self(self, layered(backdrop, primitives[p]), p + 1U) : backdrop; };
    output.write(resolved(resolved, premul_safe(half4(uniforms.background_color)), 0U), gid);
}
