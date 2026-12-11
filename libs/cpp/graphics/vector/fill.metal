#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/vector/vector.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Vector_tile_attachment {
    half4 color [[color(0)]];
    float4 winding [[color(1)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

static inline auto composite_primitive(const rasm_vector_primitive primitive, const float pixel_width, const float2 draws, const float clip_mask = 1.0F) {
    const auto layer = [pixel_width, clip_mask, mode = uint(primitive.blend_mode)](const half4 backdrop, const float4 color, const float signed_distance, const float draw) {
        const float coverage = vector_coverage(signed_distance, pixel_width) * clip_mask;
        const float alpha = color.a * coverage;
        const half4 source = mode == blending_mode_code_dissolve ? premultiply(half4(half3(color.rgb), half(draw < alpha))) : premultiply(half4(color), half(coverage));
        return blend_premultiplied(backdrop, source, mode);
    };
    return [=](const half4 backdrop, const float2 field) {
        const half4 filled = layer(backdrop, primitive.fill_color, vector_signed_distance(field, primitive.fill_rule), draws.x);
        return primitive.stroke_width > 0.0F ? layer(filled, primitive.stroke_color, field.y - 0.5F * primitive.stroke_width, draws.y) : filled;
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[fragment]] auto vector_resolve_fragment(const Vector_quad_vertex_out in [[stage_in]],
                                          const Vector_tile_attachment tile,
                                          const device rasm_vector_primitive* const primitives [[buffer(1)]],
                                          const device uint32_t* const molecules [[buffer(2)]],
                                          const device rasm_vector_clip_span* const clip_spans [[buffer(5)]],
                                          const device rasm_vector_clip* const clips [[buffer(6)]]) -> Vector_tile_attachment {
    const float pixel_width = metal::max(metal::length(metal::dfdx(in.sample_point)), metal::length(metal::dfdy(in.sample_point)));
    const rasm_vector_primitive primitive = primitives[in.primitive_index];
    const float2 draws = primitive.blend_mode == blending_mode_code_dissolve ? unit_draws(pcg(uint3(uint2(in.position.xy), in.primitive_index))).xy : float2(0.0F);
    const float clip = vector_clip_mask(clip_spans[in.primitive_index], clips, molecules, in.sample_point, pixel_width);
    return Vector_tile_attachment{composite_primitive(primitive, pixel_width, draws, clip)(tile.color, tile.winding.rg), float4(0.0F)};
}

[[kernel]] void vector_resolve_compute(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                       constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                       const device rasm_vector_primitive* const primitives [[buffer(1)]],
                                       const device uint32_t* const molecules [[buffer(2)]],
                                       const device rasm_vector_tile_bin* const bins [[buffer(3)]],
                                       const device uint* const indices [[buffer(4)]],
                                       const device rasm_vector_clip_span* const clip_spans [[buffer(5)]],
                                       const device rasm_vector_clip* const clips [[buffer(6)]],
                                       const uint2 gid [[thread_position_in_grid]]) {
    const float2 pixel = float2(gid) + 0.5F;
    const uint2 tile = gid / uniforms.tile_size;
    const rasm_vector_tile_bin bin = bins[tile.y * vector_tile_extent(uniforms).x + tile.x];
    const auto layered = [=](const half4 backdrop, const uint index) {
        const rasm_vector_primitive primitive = primitives[index];
        const auto covered = [=] {
            const float2 draws = primitive.blend_mode == blending_mode_code_dissolve ? unit_draws(pcg(uint3(gid, index))).xy : float2(0.0F);
            const float clip = vector_clip_mask(clip_spans[index], clips, molecules, pixel, 1.0F);
            return clip > 0.0F ? composite_primitive(primitive, 1.0F, draws, clip)(backdrop, vector_field(primitive, molecules, pixel)) : backdrop;
        };
        return vector_reaches(primitive, pixel, pixel) ? covered() : backdrop;
    };
    const auto resolve = [=, end = bin.offset + bin.count](const auto& self, const half4 backdrop, const uint slot)
                             __attribute__((always_inline)) -> half4 { return slot < end ? self(self, layered(backdrop, indices[slot]), slot + 1U) : backdrop; };
    output.write(resolve(resolve, premultiply(half4(uniforms.background_color)), bin.offset), gid);
}
