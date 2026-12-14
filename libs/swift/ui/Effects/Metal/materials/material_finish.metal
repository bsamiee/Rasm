#include "graphics/shading/sampling.h"
#include "materials/fluted_optics.h"
#include "materials/material_field.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint material_kind [[function_constant(0)]];

constexpr constant uint tile_width = 16U;

}

// --- [MODELS] --------------------------------------------------------------------------

struct Height_tile {
    threadgroup metal::packed_float3* heights;
    uint2 local;
    uint2 extent;
    uint slot;

    template <typename Height>
    auto ahead(const float own, const Height height) const -> float2 {
        const float right = slot < extent.y ? height(uint2(extent.x, slot)) : 0.0F;
        const float below = slot < extent.x ? height(uint2(slot, extent.y)) : 0.0F;
        heights[slot] = metal::packed_float3(own, right, below);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return float2(local.x + 1U < extent.x ? heights[slot + 1U].x : heights[local.y].y, local.y + 1U < extent.y ? heights[slot + extent.x].x : heights[local.x].z);
    }
};

struct Traced_location {
    Surface_location at;
    bool covered;
    bool2 joined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto film_color(const Surface_material sample, const Surface_words words, const float4 optics) -> float3 {
    const float3 reflected = film_reflectance(optics.y, float3(optics.x, words[9].yz));
    return metal::mix(sample.color.rgb, reflected + (1.0F - reflected) * sample.color.rgb, words[9].w);
}

static inline auto specialized_kind(const Material_field field) -> Finish_kind { return is_function_constant_defined(material_kind) ? Finish_kind(material_kind) : field.kind(); }

static inline auto material_channels(const Finish_kind kind, const Surface_location location, const Surface_words words, const Surface_material surface, const float3 normal, const float variance)
    -> float4 {
    const uint output = uint(words[10].w);
    const uint encoding = uint(words[8].w);
    const float opacity = surface.color.a * words[10].z;
    const auto real_normal = [&]() {
        const auto [axis, tangent, bitangent] = surface_frame(location);
        return float4(metal::float3x3(tangent, bitangent, axis) * normal, opacity);
    };
    const auto shade = [&]() {
        const float4 film = words[9];
        const float3 color = kind == Finish_kind::film ? film_color(surface, words, float4(film.x, words[1].z, 0.0F, 0.0F)) : finish_color(surface, normal, variance, words);
        return premultiply(float4(display_encoded(color, encoding), opacity));
    };
    return output == 1U   ? float4(surface.height, surface.roughness, surface.metalness, opacity)
           : output == 2U ? real_normal()
           : output == 3U ? float4(display_encoded(surface.color.rgb, encoding), opacity)
                          : shade();
}

static inline auto relief_channels(const Material_field field, const Surface_location at, const Surface_material here, const float2 ahead) -> float4 {
    const float2 slope = ahead - here.height;
    const float2 span = float2(metal::fast::length(at.dx), metal::fast::length(at.dy));
    const float variance = metal::min(0.5F, 0.18F * metal::length_squared(slope / metal::max(span, 1e-6F)));
    return material_channels(specialized_kind(field), at, field.words, here, height_normal(slope, span), variance);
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
    return {{p.xyz, right.xyz, below.xyz}, p.w > 0.0F, float2(right.w, below.w) > 0.0F};
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] [[max_total_threads_per_threadgroup(tile_width * tile_width)]] void finish_material_planar(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 extent [[threads_per_threadgroup]],
    const uint slot [[thread_index_in_threadgroup]]) {
    threadgroup metal::packed_float3 heights[tile_width * tile_width];
    const Surface_words words{values};
    const Material_field field = material_field(words);
    const Finish_kind kind = specialized_kind(field);
    const float4 domain = words[11U + uint(words[10].y) * 2U];
    const float scale = field.finish.w * domain.w;
    const auto placed = [&](const uint2 at) -> Surface_location { return {domain.xyz + float3((float2(at) + 0.5F) * scale, 0.0F), float3(scale, 0.0F, 0.0F), float3(0.0F, scale, 0.0F)}; };
    const Surface_location at = placed(pixel);
    const Surface_material here = sample_material(kind, field, at);
    const float2 ahead = Height_tile{heights, local, extent, slot}.ahead(here.height, [&](const uint2 cell) { return sample_material(kind, field, placed(pixel - local + cell)).height; });
    output.write(relief_channels(field, at, here, ahead), pixel);
}

[[kernel]] [[max_total_threads_per_threadgroup(tile_width * tile_width)]] void finish_material_projected(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 extent [[threads_per_threadgroup]],
    const uint slot [[thread_index_in_threadgroup]]) {
    threadgroup metal::packed_float3 heights[tile_width * tile_width];
    const Surface_words words{values};
    const Material_field field = material_field(words);
    const Finish_kind kind = specialized_kind(field);
    const uint2 last = texture_extent(positions) - 1U;
    const auto surfaced = [&](const Traced_location place) { return place.covered ? sample_material(kind, field, place.at) : field.built(field.base, 0.0F, float2(1.0F, 0.0F), field.finish.x); };
    const Traced_location place = traced(positions, pixel);
    const Surface_material here = surfaced(place);
    const float2 neighbors = Height_tile{heights, local, extent, slot}.ahead(here.height, [&](const uint2 cell) { return surfaced(traced(positions, metal::min(pixel - local + cell, last))).height; });
    const auto rendered = [&] {
        const auto raised = [&](const float3 step) { return sample_material(kind, field, {place.at.point + step, place.at.dx, place.at.dy}).height; };
        const float2 ahead(place.joined.x ? neighbors.x : raised(place.at.dx), place.joined.y ? neighbors.y : raised(place.at.dy));
        const float4 result = relief_channels(field, place.at, here, ahead);
        const float coverage = positions.read(pixel).w;
        return uint(words[10].w) == 0U ? result * coverage : float4(result.rgb, result.a * coverage);
    };
    output.write(place.covered ? rendered() : float4(0.0F), pixel);
}

[[kernel]] void finish_lit_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> base [[texture(1)]],
    metal::texture2d<float, metal::access::read> geometry [[texture(2)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const Material_field field = material_field(words);
    const uint2 last = texture_extent(geometry) - 1U;
    const float4 height = geometry.read(pixel);
    const float4 ahead = geometry.read(metal::min(pixel + uint2(1, 0), last));
    const float4 top = geometry.read(metal::min(pixel + uint2(0, 1), last));
    const float2 difference = float2(ahead.x - height.x, top.x - height.x) * field.first.x;
    const float scale = field.finish.w * words[11U + uint(words[10].y) * 2U].w;
    const float3 derived = height_normal(difference, float2(scale));
    const float3 normal = field.first.z > 0.5F ? safe_normalize(height.xyz) : derived;
    const float variance =
        field.first.z > 0.5F ? 0.25F * (metal::length_squared(ahead.xyz - height.xyz) + metal::length_squared(top.xyz - height.xyz)) : 0.2F * metal::length_squared(difference / scale);
    const float4 source = unpremultiply(base.read(pixel));
    const float4 color = float4(display_decoded(source.rgb, uint(field.first.w)), source.a);
    const Surface_material surface = field.built(color, height.x, float2(1.0F, 0.0F), field.finish.x);
    const float3 lit = metal::mix(color.rgb, finish_color(surface, normal, variance, words), words[10].z);
    output.write(premultiply(float4(display_encoded(lit, uint(words[8].w)), color.a)), pixel);
}

[[kernel]] void finish_film_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> base [[texture(1)]],
    metal::texture2d<float, metal::access::read> thickness_and_angle [[texture(2)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const float4 source = unpremultiply(base.read(pixel));
    const Surface_material surface{float4(display_decoded(source.rgb, uint(words[1].w)), source.a), 0.0F, float2(1.0F, 0.0F), 0.0F, 0.0F, 0.0F, 1.0F};
    const float2 field = thickness_and_angle.read(pixel).xy;
    const float4 film = words[9];
    const float3 color = film_color(surface, words, float4(field.x * film.x, field.y, 0.0F, 0.0F));
    const float3 mixed = metal::mix(surface.color.rgb, color, words[10].z);
    output.write(premultiply(float4(display_encoded(mixed, uint(words[8].w)), surface.color.a)), pixel);
}

[[kernel]] void finish_fluted_glass(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> source [[texture(1)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const Surface_words words{values};
    const Surface_location at{float3(float2(pixel) + 0.5F, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)};
    const auto tap = [&](const float2 p) { return source.sample(linear, p); };
    output.write(fluted_glass(tap, at, words), pixel);
}
