#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/vector/vector.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Vector_quad_vertex_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <bool TestBounds>
[[gnu::always_inline]] static inline auto vector_layering(
    const device vector_primitive* const primitives, const device uint32_t* const points, const device vector_clip_span* const clip_spans, const device vector_clip* const clips) {
    return [=](const float4 backdrop, const uint index, const uint2 position, const float2 point, const float pixel_width) __attribute__((always_inline)) {
        const device vector_primitive& primitive = primitives[index];
        const bool2 painted = float2(primitive.fill_color.a, primitive.stroke_color.a) > 0.0F && bool2(true, primitive.stroke_width > 0.0F);
        const float4 bounds = vector_padded_bounds(primitive.bounds, primitive.stroke_width);
        const bool visible = metal::any(painted) && (!TestBounds || metal::all(float4(point, bounds.zw) >= float4(bounds.xy, point)));
        const vector_clip_span span = clip_spans[index];
        const auto clip_at = [&](const float2 at, const float band) __attribute__((always_inline)) { return vector_clip_coverage(span, clips, points, at, band); };
        const float2 clip = visible ? clip_at(point, pixel_width) : float2(pixel_width, 0.0F);
        const auto shade = [&]() __attribute__((always_inline)) {
            const auto mode = static_cast<Blending_mode_code>(primitive.blend_mode);
            const bool dissolve = mode == blending_mode_code_dissolve;
            const float4 under = dissolve ? float4(0.0F) : backdrop;
            const auto ink = [&](const float4 tint, const metal_table_texture image) {
                const float4 solid = premultiply(tint);
                return metal::is_null_texture(image) ? solid : solid * image.read(position);
            };
            const float4 fill = ink(primitive.fill_color, primitive.fill_image);
            const float4 stroke = ink(primitive.stroke_color, primitive.stroke_image);
            const float radius = painted.y ? 0.5F * primitive.stroke_width : 0.0F;
            const auto distance = [&](const float2 at, const float band)
                                      __attribute__((always_inline)) { return vector_signed_distance(vector_field(primitive, points, at, radius + band, painted.x), primitive.fill_rule); };
            const auto measures = [&](const float2 at, const float band, const float edge) __attribute__((always_inline)) {
                const float d = distance(at, band);
                const float3 area = metal::saturate(0.5F - (d + float3(-radius, 0.0F, radius)) / band);
                const float mask = field_coverage(edge, band);
                const auto joint = [&]() __attribute__((always_inline)) {
                    const auto delta = [&](const float2 step) __attribute__((always_inline)) { return float2(distance(at + step, band) - d, clip_at(at + step, band).x - edge); };
                    const float2 dx = delta(float2(0.25F * band, 0.0F));
                    const float2 dy = delta(float2(0.0F, 0.25F * band));
                    const float2 norm = dx * dx + dy * dy;
                    const float alignment = metal::clamp((dx.x * dx.y + dy.x * dy.y) * metal::rsqrt(metal::max(norm.x * norm.y, FLT_MIN)), -1.0F, 1.0F);
                    const float3 limit = alignment > 0.0F ? metal::min(area, mask) : metal::max(area + mask - 1.0F, 0.0F);
                    return metal::mix(area * mask, limit, metal::abs(alignment));
                };
                const float3 clipped = mask < 1.0F && metal::any((area > 0.0F) & (area < 1.0F)) ? joint() : area * mask;
                return float3(painted.x ? clipped.y : 0.0F, clipped.x - clipped.z, painted.x ? clipped.y - clipped.z : 0.0F);
            };
            const auto compose = [&](const float3 area) __attribute__((always_inline)) {
                const float4 body = area.x > 0.0F ? blend_premultiplied(under, fill, mode) : under;
                const float4 line = area.y > area.z ? blend_premultiplied(under, stroke, mode) : under;
                const float4 both = area.z > 0.0F ? blend_premultiplied(body, stroke, mode) : body;
                return metal::mix(under, body, area.x) + (line - under) * (area.y - area.z) + (both - body) * area.z;
            };
            const auto joint = [&]() __attribute__((always_inline)) {
                constexpr uint side = 4U;
                constexpr uint count = side * side;
                const float band = pixel_width / float(side);
                return fold(0U, count, 1U, float3(0.0F), [&](const uint tap, const float3 held) __attribute__((always_inline)) {
                    const float2 at = point + band * (float2(uint2(tap % side, tap / side)) - 0.5F * float(side - 1U));
                    const float edge = clip_at(at, band).x;
                    return held + (edge < 0.5F * band ? measures(at, band, edge) : float3(0.0F));
                }) / float(count);
            };
            const float4 painted_color = compose(clip.x > -M_SQRT1_2_F * pixel_width ? joint() : measures(point, pixel_width, -pixel_width));
            const auto stochastic = [&] {
                const float draw = unit_draws(pcg(uint3(position, index))).x;
                return draw < painted_color.a * clip.y ? float4(unpremultiply(painted_color).rgb, 1.0F) : backdrop;
            };
            return dissolve ? stochastic() : metal::mix(backdrop, painted_color, clip.y);
        };
        return clip.y > 0.0F ? shade() : backdrop;
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto vector_quad_vertex(
    const uint vertex_id [[vertex_id]], const uint instance_id [[instance_id]], constant vector_tile_uniforms& uniforms [[buffer(0)]], const device vector_primitive* const primitives [[buffer(1)]])
    -> Vector_quad_vertex_out {
    const device vector_primitive& primitive = primitives[instance_id];
    const float4 bounds = vector_padded_bounds(primitive.bounds, primitive.stroke_width);
    const float2 pixel = metal::select(bounds.xy, bounds.zw, bool2((uint2(vertex_id) >> uint2(0U, 1U)) & 1U));
    const float2 ndc = (pixel / float2(uniforms.viewport_width, uniforms.viewport_height)) * 2.0F - 1.0F;
    return Vector_quad_vertex_out{float4(ndc.x, -ndc.y, 0.0F, 1.0F), pixel, instance_id};
}

[[fragment]] auto vector_resolve_fragment(const Vector_quad_vertex_out in [[stage_in]],
    const float4 backdrop [[color(0)]],
    const device vector_primitive* const primitives [[buffer(1)]],
    const device uint32_t* const points [[buffer(2)]],
    const device vector_clip_span* const clip_spans [[buffer(5)]],
    const device vector_clip* const clips [[buffer(6)]]) -> float4 {
    const float pixel_width = metal::max(metal::length(metal::dfdx(in.sample_point)), metal::length(metal::dfdy(in.sample_point)));
    return vector_layering<false>(primitives, points, clip_spans, clips)(backdrop, in.primitive_index, uint2(in.position.xy), in.sample_point, pixel_width);
}

[[kernel]] void vector_resolve_compute(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant vector_tile_uniforms& uniforms [[buffer(0)]],
    const device vector_primitive* const primitives [[buffer(1)]],
    const device uint32_t* const points [[buffer(2)]],
    const device vector_tile_bin* const bins [[buffer(3)]],
    const device uint* const indices [[buffer(4)]],
    const device vector_clip_span* const clip_spans [[buffer(5)]],
    const device vector_clip* const clips [[buffer(6)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 point = float2(gid) + 0.5F;
    const uint2 tile = gid / uniforms.tile_size;
    const vector_tile_bin bin = bins[tile.y * vector_tile_grid(uniforms).x + tile.x];
    const auto layered = vector_layering<true>(primitives, points, clip_spans, clips);
    output.write(fold(bin.offset,
                     bin.offset + bin.count,
                     1U,
                     premultiply(uniforms.background_color),
                     [&](const uint slot, const float4 backdrop) __attribute__((always_inline)) { return layered(backdrop, indices[slot], gid, point, 1.0F); }),
        gid);
}
