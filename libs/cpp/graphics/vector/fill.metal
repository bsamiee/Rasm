#include <metal_stdlib>

#include "graphics/shading/hash.h"
#include "graphics/vector/vector.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto vector_layering(
    const device vector_primitive* const primitives, const device uint32_t* const molecules, const device vector_clip_span* const clip_spans, const device vector_clip* const clips) {
    return [=](const half4 backdrop, const uint index, const uint2 position, const float2 point, const float pixel_width) __attribute__((always_inline)) {
        const float clip = vector_clip_mask(clip_spans[index], clips, molecules, point, pixel_width);
        const auto covered = [&]() __attribute__((always_inline)) {
            const vector_primitive primitive = primitives[index];
            const float width = metal::max(primitive.stroke_width, 0.0F);
            const bool has_fill = primitive.fill_color.a > 0.0F;
            const bool has_stroke = width > 0.0F && primitive.stroke_color.a > 0.0F;
            const auto shaded = [&]() __attribute__((always_inline)) {
                const auto mode = static_cast<Blending_mode_code>(primitive.blend_mode);
                const bool dissolve = mode == blending_mode_code_dissolve;
                const float2 draws = dissolve ? unit_draws(pcg(uint3(position, index))).xy : float2(0.0F);
                const float2 field = vector_field(primitive, molecules, point, (has_stroke ? 0.5F * width : 0.0F) + pixel_width);
                const auto paint = [&](const half4 under, const float4 ink, const float area, const float draw) {
                    const float opacity = ink.a * area * clip;
                    const float alpha = dissolve ? float(draw < opacity) : opacity;
                    return alpha > 0.0F ? blend_premultiplied(under, half4(premultiply(float4(ink.rgb, alpha))), mode) : under;
                };
                const half4 filled = has_fill ? paint(backdrop, primitive.fill_color, sdf_aa_fill(vector_signed_distance(field, primitive.fill_rule), pixel_width), draws.x) : backdrop;
                return has_stroke ? paint(filled, primitive.stroke_color, field_stroke(field.y, width, pixel_width), draws.y) : filled;
            };
            return has_fill || has_stroke ? shaded() : backdrop;
        };
        return clip > 0.0F ? covered() : backdrop;
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto vector_quad_vertex(
    const uint vertex_id [[vertex_id]], const uint instance_id [[instance_id]], constant vector_tile_uniforms& uniforms [[buffer(0)]], const device vector_primitive* const primitives [[buffer(1)]])
    -> Vector_quad_vertex_out {
    const float4 bounds = vector_padded_bounds(primitives[instance_id]);
    const float2 pixel = metal::select(bounds.xy, bounds.zw, bool2((uint2(vertex_id) >> uint2(0U, 1U)) & 1U));
    const float2 ndc = (pixel / float2(uniforms.viewport_width, uniforms.viewport_height)) * 2.0F - 1.0F;
    return Vector_quad_vertex_out{float4(ndc.x, -ndc.y, 0.0F, 1.0F), pixel, instance_id};
}

[[fragment]] auto vector_resolve_fragment(const Vector_quad_vertex_out in [[stage_in]],
    const half4 backdrop [[color(0)]],
    const device vector_primitive* const primitives [[buffer(1)]],
    const device uint32_t* const molecules [[buffer(2)]],
    const device vector_clip_span* const clip_spans [[buffer(5)]],
    const device vector_clip* const clips [[buffer(6)]]) -> half4 {
    const float pixel_width = metal::max(metal::length(metal::dfdx(in.sample_point)), metal::length(metal::dfdy(in.sample_point)));
    return vector_layering(primitives, molecules, clip_spans, clips)(backdrop, in.primitive_index, uint2(in.position.xy), in.sample_point, pixel_width);
}

[[kernel]] void vector_resolve_compute(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    constant vector_tile_uniforms& uniforms [[buffer(0)]],
    const device vector_primitive* const primitives [[buffer(1)]],
    const device uint32_t* const molecules [[buffer(2)]],
    const device vector_tile_bin* const bins [[buffer(3)]],
    const device uint* const indices [[buffer(4)]],
    const device vector_clip_span* const clip_spans [[buffer(5)]],
    const device vector_clip* const clips [[buffer(6)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 point = float2(gid) + 0.5F;
    const uint2 tile = gid / uniforms.tile_size;
    const vector_tile_bin bin = bins[tile.y * vector_tile_grid(uniforms).x + tile.x];
    const auto layered = vector_layering(primitives, molecules, clip_spans, clips);
    const auto resolve = [&, end = bin.offset + bin.count](const auto& self, const half4 backdrop, const uint slot) __attribute__((always_inline)) -> half4 {
        const auto next = [&]() __attribute__((always_inline)) {
            const uint index = indices[slot];
            return vector_reaches(primitives[index], point) ? layered(backdrop, index, gid, point, 1.0F) : backdrop;
        };
        if (slot >= end) {
            return backdrop;
        }
        [[clang::musttail]] return self(self, next(), slot + 1U);
    };
    output.write(resolve(resolve, premultiply(half4(uniforms.background_color)), bin.offset), gid);
}
