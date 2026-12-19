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
    const auto located = [&](const uint2 at) -> Traced_location {
        const auto planar = [&] {
            const auto read = [&] {
                const float4 stored = unpremultiply(source.read(metal::min(at, texture_extent(output) - 1U)));
                return float4(display_decoded(stored.rgb, encoding), stored.a);
            };
            const float4 under = Mode == Placement::layered ? read() : float4(0.0F, 0.0F, 0.0F, 1.0F);
            return material_plane(field.finish.origin.xyz, field.finish.scale * frame.pixel, at, under);
        };
        return Mode == Placement::projected ? traced(positions, charts, at, field.finish) : planar();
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
    const auto rendered = [&] {
        const auto channels_at = [&]() -> float4 {
            const float opacity = here.color.a * field.finish.opacity * place.coverage;
            switch (shader_material_channels(material_channels)) {
            case shader_material_channels_lit:
                return float4(pattern_color(pattern, here, relief, field, Mode == Placement::projected ? chart_moment(here.orientation, axes) : here.orientation), opacity);
            case shader_material_channels_properties:
                return float4(here.height, here.roughness, here.metalness, opacity);
            case shader_material_channels_normal:
                return float4(metric ? axes * relief.xyz : relief.xyz, opacity);
            case shader_material_channels_base:
                return float4(display_encoded(here.color.rgb, encoding), opacity);
            }
        };
        const float4 channels = channels_at();
        const auto layered = [&] { return display_encoded_premultiplied(layered_material(place.source, channels.rgb, here.color.a, field.finish.opacity), encoding); };
        return Mode == Placement::layered ? layered() : shaded ? premultiply(float4(display_encoded(channels.rgb, encoding), channels.a)) : channels;
    };
    output.write(place.coverage > 0.0F ? rendered() : float4(0.0F), pixel);
}

INSTANTIATE_KERNEL("planar_paper", material, Paper, Placement::planar);
INSTANTIATE_KERNEL("planar_timber", material, Timber, Placement::planar);
INSTANTIATE_KERNEL("planar_stone", material, Stone, Placement::planar);
INSTANTIATE_KERNEL("planar_concrete", material, Concrete, Placement::planar);
INSTANTIATE_KERNEL("planar_masonry_running", material, Masonry<Bond::running>, Placement::planar);
INSTANTIATE_KERNEL("planar_masonry_flemish", material, Masonry<Bond::flemish>, Placement::planar);
INSTANTIATE_KERNEL("planar_masonry_herringbone", material, Masonry<Bond::herringbone>, Placement::planar);
INSTANTIATE_KERNEL("planar_masonry_patterned", material, Masonry<Bond::patterned>, Placement::planar);
INSTANTIATE_KERNEL("planar_fabric", material, Fabric, Placement::planar);
INSTANTIATE_KERNEL("planar_liquid_metal", material, Liquid_metal, Placement::planar);
INSTANTIATE_KERNEL("planar_metal_flake", material, Metal_flake, Placement::planar);
INSTANTIATE_KERNEL("planar_ceramic", material, Ceramic, Placement::planar);
INSTANTIATE_KERNEL("planar_terrazzo", material, Terrazzo, Placement::planar);
INSTANTIATE_KERNEL("planar_machined_linear", material, Machined<Machining::linear>, Placement::planar);
INSTANTIATE_KERNEL("planar_machined_circular", material, Machined<Machining::circular>, Placement::planar);
INSTANTIATE_KERNEL("planar_machined_crossed", material, Machined<Machining::crossed>, Placement::planar);
INSTANTIATE_KERNEL("planar_lit", material, Lit, Placement::planar);
INSTANTIATE_KERNEL("planar_thin_film", material, Thin_film, Placement::planar);
INSTANTIATE_KERNEL("projected_paper", material, Paper, Placement::projected);
INSTANTIATE_KERNEL("projected_timber", material, Timber, Placement::projected);
INSTANTIATE_KERNEL("projected_stone", material, Stone, Placement::projected);
INSTANTIATE_KERNEL("projected_concrete", material, Concrete, Placement::projected);
INSTANTIATE_KERNEL("projected_masonry_running", material, Masonry<Bond::running>, Placement::projected);
INSTANTIATE_KERNEL("projected_masonry_flemish", material, Masonry<Bond::flemish>, Placement::projected);
INSTANTIATE_KERNEL("projected_masonry_herringbone", material, Masonry<Bond::herringbone>, Placement::projected);
INSTANTIATE_KERNEL("projected_masonry_patterned", material, Masonry<Bond::patterned>, Placement::projected);
INSTANTIATE_KERNEL("projected_fabric", material, Fabric, Placement::projected);
INSTANTIATE_KERNEL("projected_liquid_metal", material, Liquid_metal, Placement::projected);
INSTANTIATE_KERNEL("projected_metal_flake", material, Metal_flake, Placement::projected);
INSTANTIATE_KERNEL("projected_ceramic", material, Ceramic, Placement::projected);
INSTANTIATE_KERNEL("projected_terrazzo", material, Terrazzo, Placement::projected);
INSTANTIATE_KERNEL("projected_machined_linear", material, Machined<Machining::linear>, Placement::projected);
INSTANTIATE_KERNEL("projected_machined_circular", material, Machined<Machining::circular>, Placement::projected);
INSTANTIATE_KERNEL("projected_machined_crossed", material, Machined<Machining::crossed>, Placement::projected);
INSTANTIATE_KERNEL("projected_lit", material, Lit, Placement::projected);
INSTANTIATE_KERNEL("projected_thin_film", material, Thin_film, Placement::projected);
INSTANTIATE_KERNEL("layered_paper", material, Paper, Placement::layered);
INSTANTIATE_KERNEL("layered_timber", material, Timber, Placement::layered);
INSTANTIATE_KERNEL("layered_stone", material, Stone, Placement::layered);
INSTANTIATE_KERNEL("layered_concrete", material, Concrete, Placement::layered);
INSTANTIATE_KERNEL("layered_masonry_running", material, Masonry<Bond::running>, Placement::layered);
INSTANTIATE_KERNEL("layered_masonry_flemish", material, Masonry<Bond::flemish>, Placement::layered);
INSTANTIATE_KERNEL("layered_masonry_herringbone", material, Masonry<Bond::herringbone>, Placement::layered);
INSTANTIATE_KERNEL("layered_masonry_patterned", material, Masonry<Bond::patterned>, Placement::layered);
INSTANTIATE_KERNEL("layered_fabric", material, Fabric, Placement::layered);
INSTANTIATE_KERNEL("layered_liquid_metal", material, Liquid_metal, Placement::layered);
INSTANTIATE_KERNEL("layered_metal_flake", material, Metal_flake, Placement::layered);
INSTANTIATE_KERNEL("layered_ceramic", material, Ceramic, Placement::layered);
INSTANTIATE_KERNEL("layered_terrazzo", material, Terrazzo, Placement::layered);
INSTANTIATE_KERNEL("layered_machined_linear", material, Machined<Machining::linear>, Placement::layered);
INSTANTIATE_KERNEL("layered_machined_circular", material, Machined<Machining::circular>, Placement::layered);
INSTANTIATE_KERNEL("layered_machined_crossed", material, Machined<Machining::crossed>, Placement::layered);
INSTANTIATE_KERNEL("layered_lit", material, Lit, Placement::layered);
INSTANTIATE_KERNEL("layered_thin_film", material, Thin_film, Placement::layered);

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
