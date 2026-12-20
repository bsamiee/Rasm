#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/hash.h"
#include "graphics/vector/vector.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Vector_quad_vertex_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};

struct Coverage_plane {
    float2 normal;
    float limit;
};

struct Path_coverage {
    Coverage_plane plane;
    bool inside;
    bool boundary;
    bool subdivide;
};

struct Clip_coverage {
    Coverage_plane plane;
    float opacity;
    uint cuts;
    bool subdivide;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto full_plane(const bool inside) -> Coverage_plane {
    return {float2(0.0F), inside ? 1.0F : -1.0F};
}

auto winding_fills(const int winding, const vector_fill_rule rule) -> bool {
    return (winding & (rule == vector_fill_rule_even_odd ? 1 : ~0)) != 0;
}

template <typename Geometry>
[[gnu::always_inline]] auto path_coverage(const Geometry& geometry, const device uint32_t* const points, const float2 at, const float reach, const bool fill) -> Path_coverage {
    const auto sample = vector_field<true>(geometry, points, at, reach, fill);
    const bool inside = fill && winding_fills(sample.winding, geometry.fill_rule);
    const float2 tangent = sample.hit.tangent;
    const float2 left = float2(-tangent.y, tangent.x);
    const float side = -metal::dot(left, sample.hit.offset);
    const bool on_left = side == 0.0F ? (left.x != 0.0F ? left.x > 0.0F : left.y > 0.0F) : side > 0.0F;
    const int across = sample.winding + (on_left ? sample.turns : -sample.turns);
    const bool boundary = fill && inside != winding_fills(across, geometry.fill_rule);
    const float distance = metal::precise::sqrt(sample.squared);
    const float2 normal = distance > 0.0F ? (inside ? sample.hit.offset : -sample.hit.offset) / distance
                                        : metal::any(left != 0.0F) ? metal::normalize(inside == on_left ? -left : left) : float2(1.0F, 0.0F);
    return {{normal, inside ? distance : -distance}, inside, boundary, sample.edges > 1U};
}

auto projected_plane(const Coverage_plane plane, const metal::float2x2 footprint) -> Coverage_plane {
    const float2 direction = float2(metal::dot(plane.normal, footprint[0]), metal::dot(plane.normal, footprint[1]));
    const float length = metal::length(direction);
    return length > 0.0F ? Coverage_plane{direction / length, plane.limit / length} : full_plane(plane.limit >= 0.0F);
}

auto pixel_area(const Coverage_plane plane) -> float {
    const float2 sides = metal::abs(plane.normal);
    const float wider = metal::max(sides.x, sides.y);
    const float narrower = metal::min(sides.x, sides.y);
    const auto area = [&] {
        const float near = metal::max(0.5F * (wider + narrower) - metal::abs(plane.limit), 0.0F);
        const float tail = near < narrower ? 0.5F * (near / wider) * (near / narrower) : (near - 0.5F * narrower) / wider;
        return plane.limit >= 0.0F ? 1.0F - tail : tail;
    };
    return wider > 0.0F ? area() : float(plane.limit >= 0.0F);
}

template <typename Plane>
[[gnu::always_inline]] auto clipped_area(const uint count, const Plane plane) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const uint total = count + 4U;
    const auto edge = [&](const uint index) {
        const float sign = (index & 1U) == 0U ? 1.0F : -1.0F;
        return index < 4U ? Coverage_plane{index < 2U ? float2(sign, 0.0F) : float2(0.0F, sign), 0.5F} : plane(index - 4U);
    };
    return metal::saturate(0.5F * fold(0U, total, 1U, 0.0F, [&](const uint index, const float area) {
        const auto line = edge(index);
        const auto contribution = [&] {
            const float2 along = float2(-line.normal.y, line.normal.x);
            const float2 start = line.normal * line.limit;
            const float2 interval = fold(0U, total, 1U, float2(-M_SQRT1_2_F, M_SQRT1_2_F), [&](const uint slot, const float2 span) {
                const auto intersect = [&] {
                    const auto bound = edge(slot);
                    const float slope = bound.normal.y * line.normal.x - bound.normal.x * line.normal.y;
                    const float gap = bound.limit - metal::dot(start, bound.normal);
                    const auto cross = [&] {
                        const float cut = gap / slope;
                        return slope > 0.0F ? float2(span.x, metal::min(span.y, cut)) : float2(metal::max(span.x, cut), span.y);
                    };
                    const bool repeated = slot < index && metal::all(line.normal == bound.normal) && line.limit == bound.limit;
                    return slope != 0.0F ? cross() : gap >= 0.0F && !repeated ? span : float2(0.0F);
                };
                return slot == index ? span : intersect();
            }, [](const float2 span) { return span.x < span.y; });
            return line.limit * metal::max(interval.y - interval.x, 0.0F);
        };
        return area + (metal::any(line.normal != 0.0F) ? contribution() : 0.0F);
    }));
}

template <typename Clip>
[[gnu::always_inline]] auto covered_areas(const Path_coverage path, const Clip_coverage mask, const Clip clip, const uint clip_count, const metal::float2x2 footprint, const float radius, const bool fill)
    -> float3 {
    const auto measured = [&](const Coverage_plane plane) {
        const auto shape = projected_plane(plane, footprint);
        const auto cut = [&] {
            return mask.cuts == 1U ? clipped_area(2U, [&](const uint index) { return index == 0U ? shape : mask.plane; })
                                   : clipped_area(1U + clip_count, [&](const uint index) { return index == 0U ? shape : clip(index - 1U).plane; });
        };
        return mask.cuts == 0U ? pixel_area(shape) : metal::all(shape.normal == 0.0F) && shape.limit < 0.0F ? 0.0F : cut();
    };
    const auto offset = [&](const float amount) { return Coverage_plane{path.plane.normal, path.plane.limit + amount}; };
    const float body = fill ? measured(path.boundary ? path.plane : full_plane(path.inside)) : 0.0F;
    const auto outline = [&] {
        const float inner = measured(offset(-radius));
        const float line = metal::max(measured(offset(radius)) - inner, 0.0F);
        const float overlap = !fill ? 0.0F : path.boundary ? metal::clamp(body - inner, 0.0F, line) : path.inside ? line : 0.0F;
        return float3(body, line, overlap);
    };
    return (radius > 0.0F ? outline() : float3(body, 0.0F, 0.0F)) * mask.opacity;
}

template <bool TestBounds>
[[gnu::always_inline]] auto vector_layering(
    const device vector_primitive* const primitives, const device uint32_t* const points, const device vector_clip_span* const clip_spans, const device vector_clip* const clips) {
    return [=](const float4 backdrop, const uint index, const uint2 position, const float2 point, const metal::float2x2 footprint) __attribute__((always_inline)) {
        const device vector_primitive& primitive = primitives[index];
        const bool fill = primitive.fill_color.a > 0.0F;
        const float radius = primitive.stroke_color.a > 0.0F ? 0.5F * metal::max(primitive.stroke_width, 0.0F) : 0.0F;
        const float4 bounds = vector_padded_bounds(primitive.bounds, primitive.stroke_width);
        const bool visible = (fill || radius > 0.0F) && (!TestBounds || metal::all(float4(point, bounds.zw) >= float4(bounds.xy, point)));
        const auto shade = [&] {
            const auto span = clip_spans[index];
            const auto sample = [&](const float2 at, const metal::float2x2 box, const bool refine) __attribute__((always_inline)) -> float3 {
                const float reach = 0.5F * metal::max(metal::length(box[0] + box[1]), metal::length(box[0] - box[1]));
                const auto clip = [&](const uint slot) __attribute__((always_inline)) {
                    const device vector_clip& mask = clips[span.offset + slot];
                    const float opacity = metal::saturate(mask.opacity);
                    const float2 offset = at - mask.bounds.xy;
                    const float2 axis = 0.5F * (metal::abs(box[0]) + metal::abs(box[1]));
                    const bool near = opacity > 0.0F && mask.quad_count != 0U && metal::all(metal::max(-offset, offset - mask.bounds.zw) <= axis);
                    const auto geometry = [&] {
                        const auto path = path_coverage(mask, points, at, reach, true);
                        const auto edge = projected_plane(path.boundary ? path.plane : full_plane(path.inside), box);
                        const float support = 0.5F * metal::dot(metal::abs(edge.normal), float2(1.0F));
                        const bool partial = metal::abs(edge.limit) < support;
                        return Clip_coverage{partial ? edge : full_plane(edge.limit >= 0.0F), edge.limit > -support ? opacity : 0.0F, uint(partial), path.subdivide};
                    };
                    return near ? geometry() : Clip_coverage{full_plane(false), 0.0F, 0U, false};
                };
                const auto mask = fold(0U, span.count, 1U, Clip_coverage{full_plane(true), 1.0F, 0U, false}, [&](const uint slot, const Clip_coverage held) {
                    const auto other = clip(slot);
                    return Clip_coverage{other.cuts != 0U ? other.plane : held.plane, held.opacity * other.opacity, held.cuts + other.cuts, held.subdivide || other.subdivide};
                }, [](const Clip_coverage held) { return held.opacity > 0.0F; });
                const auto paint = [&] {
                    const auto path = path_coverage(primitive, points, at, radius + reach, fill);
                    return refine && (path.subdivide || mask.subdivide) ? float3(-1.0F) : covered_areas(path, mask, clip, span.count, box, radius, fill);
                };
                return mask.opacity > 0.0F ? paint() : mask.subdivide && refine ? float3(-1.0F) : float3(0.0F);
            };
            const float3 coarse = sample(point, footprint, true);
            const auto integrate = [&] {
                constexpr uint side = 4U;
                const metal::float2x2 cell = footprint / float(side);
                return fold(0U, side * side, 1U, float3(0.0F), [&](const uint tap, const float3 area) {
                    const float2 offset = float2(uint2(tap % side, tap / side)) - 0.5F * float(side - 1U);
                    return area + sample(point + cell * offset, cell, false);
                }) / float(side * side);
            };
            const float3 area = coarse.x >= 0.0F ? coarse : integrate();
            const auto paint = [&] {
                const auto mode = static_cast<Blending_mode_code>(primitive.blend_mode);
                const bool dissolve = mode == blending_mode_code_dissolve;
                const float4 under = dissolve ? float4(0.0F) : backdrop;
                const auto ink = [&](const float4 tint, const metal_table_texture image) {
                    const float4 solid = premultiply(tint);
                    return metal::is_null_texture(image) ? solid : solid * image.read(position);
                };
                const float4 body = area.x > 0.0F ? blend_premultiplied(under, ink(primitive.fill_color, primitive.fill_image), mode) : under;
                const float4 stroke = area.y > 0.0F ? ink(primitive.stroke_color, primitive.stroke_image) : float4(0.0F);
                const float4 line = area.y > area.z ? blend_premultiplied(under, stroke, mode) : under;
                const float4 both = area.z > 0.0F ? blend_premultiplied(body, stroke, mode) : body;
                const float4 painted = metal::mix(under, body, area.x) + (line - under) * (area.y - area.z) + (both - body) * area.z;
                return dissolve ? (unit_draws(pcg(uint3(position, index))).x < painted.a ? float4(unpremultiply(painted).rgb, 1.0F) : backdrop) : painted;
            };
            return metal::any(area.xy > 0.0F) ? paint() : backdrop;
        };
        return visible ? shade() : backdrop;
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto vector_quad_vertex(
    const uint vertex_id [[vertex_id]], const uint instance_id [[instance_id]], constant vector_tile_uniforms& uniforms [[buffer(0)]], const device vector_primitive* const primitives [[buffer(1)]])
    -> Vector_quad_vertex_out {
    const device vector_primitive& primitive = primitives[instance_id];
    const float4 bounds = vector_padded_bounds(primitive.bounds, primitive.stroke_width);
    const float2 pixel = metal::select(bounds.xy, bounds.zw, bool2((uint2(vertex_id) >> uint2(0U, 1U)) & 1U));
    const float2 ndc = metal::fma(pixel / float2(uniforms.viewport_width, uniforms.viewport_height), float2(2.0F, -2.0F), float2(-1.0F, 1.0F));
    return {float4(ndc, 0.0F, 1.0F), pixel, instance_id};
}

[[fragment]] auto vector_resolve_fragment(const Vector_quad_vertex_out in [[stage_in]],
    const float4 backdrop [[color(0)]],
    const device vector_primitive* const primitives [[buffer(1)]],
    const device uint32_t* const points [[buffer(2)]],
    const device vector_clip_span* const clip_spans [[buffer(5)]],
    const device vector_clip* const clips [[buffer(6)]]) -> float4 {
    const metal::float2x2 footprint(metal::dfdx(in.sample_point), metal::dfdy(in.sample_point));
    return vector_layering<false>(primitives, points, clip_spans, clips)(backdrop, in.primitive_index, uint2(in.position.xy), in.sample_point, footprint);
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
    const float4 background = premultiply(uniforms.background_color);
    const auto resolve = [&] {
        const float2 point = shading::sample_position(gid);
        const uint2 tile = gid / uniforms.tile_size;
        const vector_tile_bin bin = bins[tile.y * vector_tile_grid(uniforms).x + tile.x];
        const auto layered = vector_layering<true>(primitives, points, clip_spans, clips);
        return fold(0U, bin.count, 1U, background, [&](const uint slot, const float4 backdrop) { return layered(backdrop, indices[bin.offset + slot], gid, point, metal::float2x2(1.0F)); });
    };
    if (metal::all(gid < uint2(output.get_width(), output.get_height()))) {
        output.write(uniforms.tile_size != 0U && metal::all(gid < uint2(uniforms.viewport_width, uniforms.viewport_height)) ? resolve() : background, gid);
    }
}
