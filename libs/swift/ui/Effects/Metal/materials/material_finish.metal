#include <metal_stdlib>

#include "graphics/effects/coverage.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"
#include "materials/finish_lighting.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Placement : uint { planar, projected, layered };

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint material_channels [[function_constant(0)]];
constexpr constant uint tile_width = 16U;

// --- [COMPOSITION] ---------------------------------------------------------------------

template <typename Pattern, Placement Mode>
[[kernel]] [[max_total_threads_per_threadgroup(tile_width * tile_width)]] void material(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Pattern& pattern [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 extent [[threads_per_threadgroup]],
    const uint slot [[thread_index_in_threadgroup]]) {
    threadgroup float heights[tile_width * tile_width];
    const Illuminated_field field{pattern.record.finish, material_payload(pattern)};
    const Material_field material_field = field.material();
    const metal_display_encoding encoding = frame.encoding;
    const bool sourced = !metal::is_null_texture(source);
    const auto located = [&](const uint2 at) -> Traced_location {
        const auto place =
            Mode == Placement::projected ? traced(positions, charts, at, field.finish) : material_plane(field.finish.origin.xyz, field.finish.scale * frame.pixel, at, float4(0.0F, 0.0F, 0.0F, 1.0F));
        const auto read = [&] {
            const float4 stored = clamped(source, int2(at));
            const float4 straight = unpremultiply(stored);
            return Mode == Placement::layered ? float4(display_decoded(straight.rgb, encoding), straight.a) : stored;
        };
        return {place.at, sourced && place.coverage > 0.0F ? read() : place.source, place.coverage, place.joined};
    };
    const auto surfaced = [&](const Traced_location place) { return place.coverage > 0.0F ? pattern(material_field, place.at, place.source) : Surface_material{}; };
    const Traced_location place = located(pixel);
    const Surface_material here = surfaced(place);
    const bool shaded = material_channels == shader_material_channels_lit;
    const bool normal = material_channels == shader_material_channels_normal;
    const bool bumps = (shaded || normal) && !metal::is_same_v<Pattern, Thin_film> && field.finish.relief_strength > 0.0F;
    const auto axes = normal || bumps || (Mode == Placement::projected && shaded) ? surface_axes(place.at) : metal::float3x3(0.0F);
    const bool metric = metal::any(axes[2] != 0.0F);
    const auto gradient = [&] {
        heights[slot] = here.height;
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const auto difference = [&](const uint axis) {
            const int direction = Mode == Placement::projected && !place.joined[axis] ? -1 : 1;
            const uint cell = uint(int(local[axis]) + direction);
            const uint2 adjacent = uint2(int2(pixel) + direction * int2(axis == 0U, axis == 1U));
            const int stride = axis == 0U ? 1 : int(extent.x);
            const float height = cell < extent[axis] ? heights[uint(int(slot) + direction * stride)] : surfaced(located(adjacent)).height;
            return float(direction) * (height - here.height);
        };
        return metric ? height_gradient(place.at, axes, float2(difference(0U), difference(1U))) : float2(0.0F);
    };
    const float scale = Mode == Placement::projected ? field.finish.projected_scale : 1.0F;
    const float4 relief = height_relief(bumps ? (field.finish.relief_strength * scale) * gradient() : float2(0.0F));
    const auto rendered = [&]() -> float4 {
        const float opacity = here.color.a * field.finish.opacity * place.coverage * material_source_coverage(pattern, place.source);
        switch (shader_material_channels(material_channels)) {
        case shader_material_channels_lit: {
            const float3 lit = pattern_color(pattern, here, relief, field, Mode == Placement::projected ? axes : metal::float3x3(1.0F));
            return Mode == Placement::layered ? display_encoded_premultiplied(layered_material(place.source, lit, here.color.a, field.finish.opacity), encoding)
                                              : premultiply(float4(display_encoded(lit, encoding), opacity));
        }
        case shader_material_channels_properties:
            return float4(here.height, here.roughness, here.metalness, opacity);
        case shader_material_channels_normal: {
            const float4 inverse = safe_normalize(field.finish.projection) * float4(-1.0F, -1.0F, -1.0F, 1.0F);
            const float3 chart = metric ? axes * relief.xyz : relief.xyz;
            return float4(Mode == Placement::projected ? rotated(metal_packed_quaternion(inverse), chart) : chart, opacity);
        }
        case shader_material_channels_base:
            return float4(display_encoded(here.color.rgb, encoding), opacity);
        }
    };
    output.write(place.coverage > 0.0F ? rendered() : float4(0.0F), pixel);
}

#define INSTANTIATE_MATERIAL(name, pattern) \
    INSTANTIATE_KERNEL("planar_" name, material, pattern, Placement::planar); \
    INSTANTIATE_KERNEL("projected_" name, material, pattern, Placement::projected); \
    INSTANTIATE_KERNEL("layered_" name, material, pattern, Placement::layered)

INSTANTIATE_MATERIAL("paper", Paper);
INSTANTIATE_MATERIAL("timber", Timber);
INSTANTIATE_MATERIAL("stone", Stone);
INSTANTIATE_MATERIAL("concrete", Concrete);
INSTANTIATE_MATERIAL("masonry_running", Masonry<Bond::running>);
INSTANTIATE_MATERIAL("masonry_flemish", Masonry<Bond::flemish>);
INSTANTIATE_MATERIAL("masonry_herringbone", Masonry<Bond::herringbone>);
INSTANTIATE_MATERIAL("masonry_patterned", Masonry<Bond::patterned>);
INSTANTIATE_MATERIAL("fabric", Fabric);
INSTANTIATE_MATERIAL("liquid_metal", Liquid_metal);
INSTANTIATE_MATERIAL("metal_flake", Metal_flake);
INSTANTIATE_MATERIAL("ceramic", Ceramic);
INSTANTIATE_MATERIAL("terrazzo", Terrazzo);
INSTANTIATE_MATERIAL("machined_linear", Machined<Machining::linear>);
INSTANTIATE_MATERIAL("machined_circular", Machined<Machining::circular>);
INSTANTIATE_MATERIAL("machined_crossed", Machined<Machining::crossed>);
INSTANTIATE_MATERIAL("lit", Lit);
INSTANTIATE_MATERIAL("thin_film", Thin_film);

// --- [MAPS]

[[kernel]] void relief_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> base [[texture(1)]],
    metal::texture2d<float, metal::access::read> geometry [[texture(2)]],
    const device shader_relief_map& record [[buffer(0)]],
    const device uchar* const payload [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Illuminated_field field{record.finish, payload};
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto [height, ahead] = geometry.block_read<2, 1>(edge, int2(pixel));
    const float4 top = clamped(geometry, int2(pixel) + int2(0, 1));
    const float4 relief = record.normals != 0U ? float4(safe_normalize(height.xyz), 0.5F * (metal::length_squared(ahead.xyz - height.xyz) + metal::length_squared(top.xyz - height.xyz)))
                                               : height_relief(float2(ahead.x - height.x, top.x - height.x) * (record.height * field.finish.relief_strength / field.finish.scale));
    const float4 source = unpremultiply(base.read(pixel));
    const float4 color = float4(display_decoded(source.rgb, record.source), source.a);
    const Surface_material surface = field.material().built(color, height.x, field.finish.roughness);
    const float3 lit = metal::mix(color.rgb, finish_color(surface, relief, field, surface.orientation), field.finish.opacity);
    output.write(premultiply(float4(display_encoded(lit, record.destination), color.a)), pixel);
}

[[kernel]] void film_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> base [[texture(1)]],
    metal::texture2d<float, metal::access::read> thickness_and_cosine [[texture(2)]],
    constant shader_film_map& record [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float4 source = unpremultiply(base.read(pixel));
    const float2 field = thickness_and_cosine.read(pixel).xy;
    const shader_finish_film film = record.film;
    const float3 mixed = film_color(display_decoded(source.rgb, record.source), field.y, {film.thickness * field.x, film.refractive_index, film.substrate_index, film.strength});
    output.write(premultiply(float4(display_encoded(mixed, record.destination), source.a)), pixel);
}
