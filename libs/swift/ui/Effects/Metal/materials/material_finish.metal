#include "graphics/shading/sampling.h"
#include "materials/fluted_optics.h"
#include "materials/material_field.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint material_kind [[function_constant(0)]];

constexpr constant uint tile_width = 16U;

}

// --- [MODELS] --------------------------------------------------------------------------

struct Traced_location {
    Surface_location at;
    float coverage;
    bool2 joined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto material_channels(const Finish_kind kind, const Surface_words words, const Traced_location place, const Surface_material surface, const float2 ahead) -> float4 {
    const uint output = uint(words[10].w);
    const uint encoding = uint(words[8].w);
    const float opacity = surface.color.a * words[10].z * place.coverage;
    const float2 slope = ahead - surface.height;
    const float2 span = float2(metal::fast::length(place.at.dx), metal::fast::length(place.at.dy));
    const float3 normal = height_normal(slope, span);
    const auto real_normal = [&]() {
        const auto [axis, tangent, bitangent] = surface_frame(place.at);
        return metal::float3x3(tangent, bitangent, axis) * normal;
    };
    const auto shade = [&]() {
        const float variance = metal::min(0.5F, 0.18F * metal::length_squared(slope / metal::max(span, 1e-6F)));
        const float3 color = kind == Finish_kind::film ? film_color(surface.color.rgb, words[1].z, words[9]) : finish_color(surface, normal, variance, words);
        return opacity * display_encoded(color, encoding);
    };
    return float4(output == 1U   ? float3(surface.height, surface.roughness, surface.metalness)
                  : output == 2U ? real_normal()
                  : output == 3U ? display_encoded(surface.color.rgb, encoding)
                                 : shade(),
        opacity);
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
    return {{p.xyz, right.xyz, below.xyz}, p.w, float2(right.w, below.w) > 0.0F};
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <bool Projected>
[[kernel]] [[max_total_threads_per_threadgroup(tile_width * tile_width)]] void finish_material(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 extent [[threads_per_threadgroup]],
    const uint slot [[thread_index_in_threadgroup]]) {
    threadgroup metal::packed_float3 heights[tile_width * tile_width];
    const Surface_words words{values};
    const Material_field field = material_field(words);
    const Finish_kind kind = is_function_constant_defined(material_kind) ? Finish_kind(material_kind) : field.kind();
    const auto planar = [&](const uint2 at) -> Traced_location {
        const float4 domain = words[11U + uint(words[10].y) * 2U];
        const float scale = field.finish.w * domain.w;
        return {{domain.xyz + float3((float2(at) + 0.5F) * scale, 0.0F), float3(scale, 0.0F, 0.0F), float3(0.0F, scale, 0.0F)}, 1.0F, bool2(true)};
    };
    const auto located = [&](const uint2 at) { return Projected ? traced(positions, metal::min(at, texture_extent(positions) - 1U)) : planar(at); };
    const auto surfaced = [&](const Traced_location place) {
        return place.coverage > 0.0F ? sample_material(kind, field, place.at) : field.built(field.base, 0.0F, float2(1.0F, 0.0F), field.finish.x);
    };
    const auto edge = [&](const uint2 cell) { return surfaced(located(pixel - local + cell)).height; };
    const Traced_location place = located(pixel);
    const Surface_material here = surfaced(place);
    heights[slot] = metal::packed_float3(here.height, slot < extent.y ? edge(uint2(extent.x, slot)) : 0.0F, slot < extent.x ? edge(uint2(slot, extent.y)) : 0.0F);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float right = local.x + 1U < extent.x ? heights[slot + 1U].x : heights[local.y].y;
    const float below = local.y + 1U < extent.y ? heights[slot + extent.x].x : heights[local.x].z;
    const auto raised = [&](const float3 step) { return sample_material(kind, field, {place.at.point + step, place.at.dx, place.at.dy}).height; };
    const auto rendered = [&] { return material_channels(kind, words, place, here, float2(place.joined.x ? right : raised(place.at.dx), place.joined.y ? below : raised(place.at.dy))); };
    output.write(place.coverage > 0.0F ? rendered() : float4(0.0F), pixel);
}

template [[host_name("finish_material_planar")]] [[kernel]] decltype(finish_material<false>) finish_material<false>;
template [[host_name("finish_material_projected")]] [[kernel]] decltype(finish_material<true>) finish_material<true>;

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
    const float3 base_color = display_decoded(source.rgb, uint(words[1].w));
    const float2 field = thickness_and_angle.read(pixel).xy;
    const float3 mixed = film_color(base_color, field.y, words[9] * float4(field.x, 1.0F, 1.0F, words[10].z));
    output.write(premultiply(float4(display_encoded(mixed, uint(words[8].w)), source.a)), pixel);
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
