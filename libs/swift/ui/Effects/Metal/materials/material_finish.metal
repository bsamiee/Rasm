#include <metal_stdlib>

#include "blur/coverage_field.h"
#include "graphics/shading/sampling.h"
#include "materials/material_field.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Placement : uint {
    planar,
    projected,
    layered,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint material_channels [[function_constant(0)]];
constexpr constant uint tile_width = 16U;

// --- [MODELS] --------------------------------------------------------------------------

struct Traced_location {
    Surface_location at;
    float4 source;
    float coverage;
    bool2 joined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pattern>
static inline auto material_channels_at(
    const Pattern pattern, const Material_field field, const rasm_metal_display_encoding encoding, const Traced_location place, const Surface_material surface, const float2 ahead) -> float4 {
    const float opacity = surface.color.a * field.finish.opacity * place.coverage;
    const float2 slope = ahead - surface.height;
    const float2 span = float2(metal::fast::length(place.at.dx), metal::fast::length(place.at.dy));
    const float3 normal = height_normal(slope, span);
    const auto oriented = [&] {
        const auto [axis, tangent, bitangent] = surface_frame(place.at);
        return metal::float3x3(tangent, bitangent, axis) * normal;
    };
    const auto shaded = [&] {
        const float variance = metal::min(0.5F, 0.18F * metal::length_squared(slope / metal::max(span, 1e-6F)));
        return pattern_color(pattern, surface, normal, variance, field, place.source);
    };
    switch (shader_material_channels(material_channels)) {
    case shader_material_channels_lit:
        return float4(shaded(), opacity);
    case shader_material_channels_properties:
        return float4(surface.height, surface.roughness, surface.metalness, opacity);
    case shader_material_channels_normal:
        return float4(oriented(), opacity);
    case shader_material_channels_base:
        return float4(display_encoded(surface.color.rgb, encoding), opacity);
    }
}

static inline auto traced(const metal::texture2d<float, metal::access::read> positions, const uint2 pixel) -> Traced_location {
    const uint2 last = texture_extent(positions) - 1U;
    const float4 p = positions.read(pixel);
    const auto step = [&](const uint2 axis) {
        const float4 next = metal::all(pixel + axis <= last) ? positions.read(pixel + axis) : float4(0.0F);
        const auto retraced = [&] {
            const float4 back = positions.read(pixel - metal::min(pixel, axis));
            return back.w > 0.0F ? p.xyz - back.xyz : float3(0.0F);
        };
        return float4(next.w > 0.0F ? next.xyz - p.xyz : retraced(), next.w);
    };
    const float4 right = step(uint2(1U, 0U));
    const float4 below = step(uint2(0U, 1U));
    return {{p.xyz, right.xyz, below.xyz}, float4(0.0F, 0.0F, 0.0F, 1.0F), p.w, float2(right.w, below.w) > 0.0F};
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <typename Pattern, Placement Mode>
[[kernel]] [[max_total_threads_per_threadgroup(tile_width * tile_width)]] void material(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<half> image [[texture(2)]],
    metal::texture2d<float, metal::access::read> positions [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Pattern& pattern [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 extent [[threads_per_threadgroup]],
    const uint slot [[thread_index_in_threadgroup]]) {
    threadgroup metal::packed_float3 heights[tile_width * tile_width];
    const Material_field field{pattern.record.finish, reinterpret_cast<const device uchar*>(&pattern) + (sizeof(Pattern) + 15UL) / 16UL * 16UL};
    const rasm_metal_display_encoding encoding = frame.encoding;
    const auto planar = [&](const uint2 at) -> Traced_location {
        const float scale = field.finish.scale * frame.pixel;
        const auto read = [&] {
            const float4 stored = unpremultiply(source.read(metal::min(at, texture_extent(output) - 1U)));
            return float4(display_decoded(stored.rgb, encoding), stored.a);
        };
        const float4 under = Mode == Placement::layered ? read() : float4(0.0F, 0.0F, 0.0F, 1.0F);
        return {{field.finish.origin.xyz + float3((float2(at) + 0.5F) * scale, 0.0F), float3(scale, 0.0F, 0.0F), float3(0.0F, scale, 0.0F)}, under, 1.0F, bool2(true)};
    };
    const auto located = [&](const uint2 at) -> Traced_location { return Mode == Placement::projected ? traced(positions, metal::min(at, texture_extent(positions) - 1U)) : planar(at); };
    const auto surfaced = [&](const Traced_location place) {
        return place.coverage > 0.0F ? pattern(field, place.at, place.source) : field.built(float4(0.0F), 0.0F, float2(1.0F, 0.0F), field.finish.roughness);
    };
    const auto edge = [&](const uint2 cell) { return surfaced(located(pixel - local + cell)).height; };
    const Traced_location place = located(pixel);
    const Surface_material here = surfaced(place);
    heights[slot] = metal::packed_float3(here.height, slot < extent.y ? edge(uint2(extent.x, slot)) : 0.0F, slot < extent.x ? edge(uint2(slot, extent.y)) : 0.0F);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float right = local.x + 1U < extent.x ? heights[slot + 1U].x : heights[local.y].y;
    const float below = local.y + 1U < extent.y ? heights[slot + extent.x].x : heights[local.x].z;
    const auto raised = [&](const float3 step) { return pattern(field, {place.at.point + step, place.at.dx, place.at.dy}, place.source).height; };
    const auto ahead = [&] { return float2(place.joined.x ? right : raised(place.at.dx), place.joined.y ? below : raised(place.at.dy)); };
    const auto rendered = [&] {
        const float4 channels = material_channels_at(pattern, field, encoding, place, here, ahead());
        return material_channels == shader_material_channels_lit ? premultiply(float4(display_encoded(channels.rgb, encoding), channels.a)) : channels;
    };
    const auto layered = [&] {
        const float2 size = float2(texture_extent(output)) * frame.pixel;
        const float2 position = (float2(pixel) + 0.5F) * frame.pixel;
        const shader_coverage shape = field.finish.coverage;
        const float coverage = shape.kind < shader_coverage_kind_stretched ? analytic_coverage(shape, position, float4(float2(0.0F), size)) : image_coverage(shape, position / size, size, image);
        const float4 channels = material_channels_at(pattern, field, encoding, place, here, ahead());
        const float4 mixed = metal::mix(premultiply(place.source), premultiply(float4(channels.rgb, place.source.a * here.color.a)), coverage * field.finish.opacity);
        return display_encoded_premultiplied(mixed, encoding);
    };
    output.write(Mode == Placement::layered ? layered() : place.coverage > 0.0F ? rendered() : float4(0.0F), pixel);
}

template [[host_name("planar_paper")]] [[kernel]] decltype(material<Paper, Placement::planar>) material<Paper, Placement::planar>;
template [[host_name("planar_timber")]] [[kernel]] decltype(material<Timber, Placement::planar>) material<Timber, Placement::planar>;
template [[host_name("planar_stone")]] [[kernel]] decltype(material<Stone, Placement::planar>) material<Stone, Placement::planar>;
template [[host_name("planar_concrete")]] [[kernel]] decltype(material<Concrete, Placement::planar>) material<Concrete, Placement::planar>;
template [[host_name("planar_masonry_running")]] [[kernel]] decltype(material<Masonry<Bond::running>, Placement::planar>) material<Masonry<Bond::running>, Placement::planar>;
template [[host_name("planar_masonry_flemish")]] [[kernel]] decltype(material<Masonry<Bond::flemish>, Placement::planar>) material<Masonry<Bond::flemish>, Placement::planar>;
template [[host_name("planar_masonry_herringbone")]] [[kernel]] decltype(material<Masonry<Bond::herringbone>, Placement::planar>) material<Masonry<Bond::herringbone>, Placement::planar>;
template [[host_name("planar_masonry_patterned")]] [[kernel]] decltype(material<Masonry<Bond::patterned>, Placement::planar>) material<Masonry<Bond::patterned>, Placement::planar>;
template [[host_name("planar_fabric")]] [[kernel]] decltype(material<Fabric, Placement::planar>) material<Fabric, Placement::planar>;
template [[host_name("planar_liquid_metal")]] [[kernel]] decltype(material<Liquid_metal, Placement::planar>) material<Liquid_metal, Placement::planar>;
template [[host_name("planar_metal_flake")]] [[kernel]] decltype(material<Metal_flake, Placement::planar>) material<Metal_flake, Placement::planar>;
template [[host_name("planar_ceramic")]] [[kernel]] decltype(material<Ceramic, Placement::planar>) material<Ceramic, Placement::planar>;
template [[host_name("planar_terrazzo")]] [[kernel]] decltype(material<Terrazzo, Placement::planar>) material<Terrazzo, Placement::planar>;
template [[host_name("planar_machined_linear")]] [[kernel]] decltype(material<Machined<Machining::linear>, Placement::planar>) material<Machined<Machining::linear>, Placement::planar>;
template [[host_name("planar_machined_circular")]] [[kernel]] decltype(material<Machined<Machining::circular>, Placement::planar>) material<Machined<Machining::circular>, Placement::planar>;
template [[host_name("planar_machined_crossed")]] [[kernel]] decltype(material<Machined<Machining::crossed>, Placement::planar>) material<Machined<Machining::crossed>, Placement::planar>;
template [[host_name("planar_lit")]] [[kernel]] decltype(material<Lit, Placement::planar>) material<Lit, Placement::planar>;
template [[host_name("planar_thin_film")]] [[kernel]] decltype(material<Thin_film, Placement::planar>) material<Thin_film, Placement::planar>;
template [[host_name("projected_paper")]] [[kernel]] decltype(material<Paper, Placement::projected>) material<Paper, Placement::projected>;
template [[host_name("projected_timber")]] [[kernel]] decltype(material<Timber, Placement::projected>) material<Timber, Placement::projected>;
template [[host_name("projected_stone")]] [[kernel]] decltype(material<Stone, Placement::projected>) material<Stone, Placement::projected>;
template [[host_name("projected_concrete")]] [[kernel]] decltype(material<Concrete, Placement::projected>) material<Concrete, Placement::projected>;
template [[host_name("projected_masonry_running")]] [[kernel]] decltype(material<Masonry<Bond::running>, Placement::projected>) material<Masonry<Bond::running>, Placement::projected>;
template [[host_name("projected_masonry_flemish")]] [[kernel]] decltype(material<Masonry<Bond::flemish>, Placement::projected>) material<Masonry<Bond::flemish>, Placement::projected>;
template [[host_name("projected_masonry_herringbone")]] [[kernel]] decltype(material<Masonry<Bond::herringbone>, Placement::projected>) material<Masonry<Bond::herringbone>, Placement::projected>;
template [[host_name("projected_masonry_patterned")]] [[kernel]] decltype(material<Masonry<Bond::patterned>, Placement::projected>) material<Masonry<Bond::patterned>, Placement::projected>;
template [[host_name("projected_fabric")]] [[kernel]] decltype(material<Fabric, Placement::projected>) material<Fabric, Placement::projected>;
template [[host_name("projected_liquid_metal")]] [[kernel]] decltype(material<Liquid_metal, Placement::projected>) material<Liquid_metal, Placement::projected>;
template [[host_name("projected_metal_flake")]] [[kernel]] decltype(material<Metal_flake, Placement::projected>) material<Metal_flake, Placement::projected>;
template [[host_name("projected_ceramic")]] [[kernel]] decltype(material<Ceramic, Placement::projected>) material<Ceramic, Placement::projected>;
template [[host_name("projected_terrazzo")]] [[kernel]] decltype(material<Terrazzo, Placement::projected>) material<Terrazzo, Placement::projected>;
template [[host_name("projected_machined_linear")]] [[kernel]] decltype(material<Machined<Machining::linear>, Placement::projected>) material<Machined<Machining::linear>, Placement::projected>;
template [[host_name("projected_machined_circular")]] [[kernel]] decltype(material<Machined<Machining::circular>, Placement::projected>) material<Machined<Machining::circular>, Placement::projected>;
template [[host_name("projected_machined_crossed")]] [[kernel]] decltype(material<Machined<Machining::crossed>, Placement::projected>) material<Machined<Machining::crossed>, Placement::projected>;
template [[host_name("projected_lit")]] [[kernel]] decltype(material<Lit, Placement::projected>) material<Lit, Placement::projected>;
template [[host_name("projected_thin_film")]] [[kernel]] decltype(material<Thin_film, Placement::projected>) material<Thin_film, Placement::projected>;
template [[host_name("layered_paper")]] [[kernel]] decltype(material<Paper, Placement::layered>) material<Paper, Placement::layered>;
template [[host_name("layered_timber")]] [[kernel]] decltype(material<Timber, Placement::layered>) material<Timber, Placement::layered>;
template [[host_name("layered_stone")]] [[kernel]] decltype(material<Stone, Placement::layered>) material<Stone, Placement::layered>;
template [[host_name("layered_concrete")]] [[kernel]] decltype(material<Concrete, Placement::layered>) material<Concrete, Placement::layered>;
template [[host_name("layered_masonry_running")]] [[kernel]] decltype(material<Masonry<Bond::running>, Placement::layered>) material<Masonry<Bond::running>, Placement::layered>;
template [[host_name("layered_masonry_flemish")]] [[kernel]] decltype(material<Masonry<Bond::flemish>, Placement::layered>) material<Masonry<Bond::flemish>, Placement::layered>;
template [[host_name("layered_masonry_herringbone")]] [[kernel]] decltype(material<Masonry<Bond::herringbone>, Placement::layered>) material<Masonry<Bond::herringbone>, Placement::layered>;
template [[host_name("layered_masonry_patterned")]] [[kernel]] decltype(material<Masonry<Bond::patterned>, Placement::layered>) material<Masonry<Bond::patterned>, Placement::layered>;
template [[host_name("layered_fabric")]] [[kernel]] decltype(material<Fabric, Placement::layered>) material<Fabric, Placement::layered>;
template [[host_name("layered_liquid_metal")]] [[kernel]] decltype(material<Liquid_metal, Placement::layered>) material<Liquid_metal, Placement::layered>;
template [[host_name("layered_metal_flake")]] [[kernel]] decltype(material<Metal_flake, Placement::layered>) material<Metal_flake, Placement::layered>;
template [[host_name("layered_ceramic")]] [[kernel]] decltype(material<Ceramic, Placement::layered>) material<Ceramic, Placement::layered>;
template [[host_name("layered_terrazzo")]] [[kernel]] decltype(material<Terrazzo, Placement::layered>) material<Terrazzo, Placement::layered>;
template [[host_name("layered_machined_linear")]] [[kernel]] decltype(material<Machined<Machining::linear>, Placement::layered>) material<Machined<Machining::linear>, Placement::layered>;
template [[host_name("layered_machined_circular")]] [[kernel]] decltype(material<Machined<Machining::circular>, Placement::layered>) material<Machined<Machining::circular>, Placement::layered>;
template [[host_name("layered_machined_crossed")]] [[kernel]] decltype(material<Machined<Machining::crossed>, Placement::layered>) material<Machined<Machining::crossed>, Placement::layered>;
template [[host_name("layered_lit")]] [[kernel]] decltype(material<Lit, Placement::layered>) material<Lit, Placement::layered>;
template [[host_name("layered_thin_film")]] [[kernel]] decltype(material<Thin_film, Placement::layered>) material<Thin_film, Placement::layered>;

// --- [MAPS]

[[kernel]] void relief_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> base [[texture(1)]],
    metal::texture2d<float, metal::access::read> geometry [[texture(2)]],
    const device shader_relief_map& record [[buffer(0)]],
    const device uchar* const payload [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Material_field field{record.finish, payload};
    const uint2 last = texture_extent(geometry) - 1U;
    const float4 height = geometry.read(pixel);
    const float4 ahead = geometry.read(metal::min(pixel + uint2(1, 0), last));
    const float4 top = geometry.read(metal::min(pixel + uint2(0, 1), last));
    const float2 difference = float2(ahead.x - height.x, top.x - height.x) * record.height;
    const bool oriented = record.normals != 0U;
    const float scale = field.finish.scale;
    const float3 normal = oriented ? safe_normalize(height.xyz) : height_normal(difference, float2(scale));
    const float variance = oriented ? 0.25F * (metal::length_squared(ahead.xyz - height.xyz) + metal::length_squared(top.xyz - height.xyz)) : 0.2F * metal::length_squared(difference / scale);
    const float4 source = unpremultiply(base.read(pixel));
    const float4 color = float4(display_decoded(source.rgb, record.source), source.a);
    const Surface_material surface = field.built(color, height.x, float2(1.0F, 0.0F), field.finish.roughness);
    const float3 lit = metal::mix(color.rgb, finish_color(surface, normal, variance, field), field.finish.opacity);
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
