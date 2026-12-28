#include <metal_stdlib>

#include "flares.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto clear_of(const metal::texture2d<float, metal::access::read> depth, const uint2 pixel, const float distance) -> bool {
    const float surface = depth.read(pixel).r;
    return !(surface_depth(surface) && surface < distance);
}

struct Lamp_sample {
    float4 light;
    float inside;
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [FLARES]

[[kernel]] void imaging_lens_reflections(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Lens_prescription& glass [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Reflection traced = traced_reflection(glass, position.y);
    each(Steps<uint(imaging_reflection_columns)>(), [&](const uint column) { output.write(traced[column], uint2(column, position.y)); });
}

[[kernel]] void imaging_lamp_measure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant imaging_lamp* lamps [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const imaging_lamp lamp = lamps[position.x];
    const float3 source = anchor_point(lamp.anchor);
    const bool pictured = !metal::is_null_texture(scene);
    const float2 extent = float2(pictured ? texture_extent(scene) : texture_extent(depth));
    const float radius = lamp.radius * metal::min(extent.x, extent.y);
    const Steps<uint(imaging_lamp_taps)> taps(metal::max(4.0F * M_PI_F * radius * radius, 64.0F));
    const Lamp_sample seen = fold(taps, Lamp_sample{float4(0.0F), 0.0F}, [&](const uint index, const Lamp_sample held) {
        const float2 at = source.xy + radius * fibonacci_point(index, taps.count).disc();
        const bool inside = metal::all(at >= 0.0F && at < extent);
        const bool shown = inside && (metal::is_null_texture(depth) || clear_of(depth, uint2(at), source.z));
        const float4 light = shown ? float4(pictured ? scene.sample(linear, at).rgb : float3(0.0F), 1.0F) : float4(0.0F);
        return Lamp_sample{held.light + light, held.inside + float(inside)};
    });
    const float shown = metal::isnan(source.z) ? 0.0F : safe_div(seen.light.a, seen.inside, 1.0F);
    const float measured = pictured && seen.inside > 0.0F ? lamp.measured : 0.0F;
    const float3 read = seen.light.rgb / metal::max(seen.light.a, 1.0F);
    output.write(float4(shown * float3(lamp.light) * metal::mix(float3(1.0F), read, measured), shown), position);
}

[[kernel]] void imaging_flare_draw(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> measured [[texture(1)]],
    metal_table_texture table [[texture(2)]],
    metal::texture2d<float, metal::access::read> before [[texture(3)]],
    constant imaging_flare& parameters [[buffer(0)]],
    constant imaging_lamp* lamps [[buffer(1)]],
    constant uint& place [[buffer(2)]],
    constant imaging_flare_element* elements [[buffer(3)]],
    const device float4* colors [[buffer(4)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup uint rows[Lens_reflections::words];
    const uint2 position = grid_position();
    const imaging_flare flare = parameters;
    const imaging_lamp lamp = lamps[place];
    const float2 extent = float2(texture_extent(output));
    const float2 at = float2(position) + 0.5F;
    const float3 source = anchor_point(lamp.anchor);
    const float4 stated = metal::isnan(source.z) ? float4(0.0F) : float4(float3(lamp.light), 1.0F);
    const float4 shown = metal::is_null_texture(measured) ? stated : measured.read(uint2(place, 0U));
    const bool lit = metal::any(shown.rgb > 0.0F);
    const auto reflected = [&] {
        const Lens_reflections reflections = Lens_reflections::of(flare.lens, table, source.xy, lamp.radius, extent);
        const float2 half_size = 0.5F * float2(size);
        const uint lanes = size.x * size.y;
        each(Steps<Lens_reflections::words>((Lens_reflections::words + lanes - 1U - lane) / lanes), [&](const uint turn) {
            const uint word = lane + turn * lanes;
            rows[word] = reflections.near(word, float2(position - local) + half_size, half_size);
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return flare.reflected * reflections.light(at, rows);
    };
    const auto drawn = [&] {
        const Flare_view view = Flare_view::of(flare, lamp.radius, source.xy, shown.a, at, extent);
        const auto element = [&](const uint index) { return imaging_flare_element(elements[index]); };
        const auto color = [&](const imaging_flare_ramp ramp, const float share) { return ramp.count > 0U ? ramp_sample(colors, ramp.first, ramp.count, ramp.offset, share) : float4(1.0F); };
        return flare_elements(view, flare.elements, element, color);
    };
    const float3 traced = lit && flare.reflected > 0.0F && lamp.radius > 0.0F && !metal::is_null_texture(table) ? reflected() : float3(0.0F);
    const float3 light = lit ? shown.rgb * (traced + drawn()) : float3(0.0F);
    output.write(float4(light, 0.0F) + (metal::is_null_texture(before) ? float4(0.0F) : before.read(position)), position);
}

// --- [GHOSTS_OF_A_PICTURE]

[[kernel]] void imaging_ghost_draw(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> levels [[texture(1)]], constant imaging_ghost_copies& ghosts [[buffer(0)]]) {
    constexpr metal::sampler outside_dark(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_zero);
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const auto tap = [&](const float2 at, const float level) { return levels.sample(outside_dark, at, metal::level(level)).rgb; };
    output.write(float4(ghost_images(ghosts, pixel_offset(position, extent), extent, tap), 0.0F), position);
}

// --- [SHAFTS]

[[kernel]] void imaging_shafts_select(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant imaging_shafts& shafts [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(clear_of(depth, position, anchor_point(shafts.lamp.anchor).z) ? float4(light.read(position).rgb, 1.0F) : float4(0.0F), position);
}

[[kernel]] void imaging_shafts_gather(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> levels [[texture(1)]], constant imaging_shafts& parameters [[buffer(0)]]) {
    constexpr metal::sampler clamped(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const imaging_shafts shafts = parameters;
    const auto tap = [&](const float2 at, const float radius, const float2) {
        const auto read = [&] { return levels.sample(clamped, at / extent, metal::level(metal::log2(metal::max(imaging_shafts_level * radius, 1.0F)))); };
        return metal::all(at >= 0.0F && at < extent) ? read() : float4(0.0F, 0.0F, 0.0F, 1.0F);
    };
    output.write(shaft_light(shafts, float2(position) + 0.5F, metal::min(extent.x, extent.y), tap), position);
}
