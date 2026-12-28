#include <metal_stdlib>

#include "graphics/imaging/camera/flares.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto clear_of(const metal::texture2d<float, metal::access::read> depth, const uint2 pixel, const float distance) -> bool {
    const float surface = depth.read(pixel).r;
    return !(surface_depth(surface) && surface < distance);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void lens_ghosts(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Lens_ghosts& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto stored = [&](const Reflection traced) { each(Steps<uint(flare_reflection_columns)>(), [&](const uint column) { output.write(traced[column], uint2(column, position.y)); }); };
    position.x == 0U ? stored(traced_reflection(record, position.y)) : void();
}

[[kernel]] void flare_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal_table_texture table [[texture(1)]],
    metal::texture2d<float, metal::access::read> visibility [[texture(2)]],
    constant Flare_layer& record [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup uint rows[Lens_reflections::words];
    const uint2 position = grid_position();
    const float4 seen = metal::is_null_texture(visibility) ? float4(0.0F) : visibility.read(uint2(0U));
    const float visible = seen.a > 0.0F ? metal::saturate(safe_div(seen.r, seen.g, seen.r)) : 1.0F;
    const float2 extent = float2(texture_extent(output));
    const float3 source = anchor_point(record.anchor);
    const auto light = [&] {
        const auto spectrum = [&](const Flare_ramp ramp, const float share) { return ramp_sample(table, ramp.first, ramp.count, ramp.offset, share); };
        const float2 at = float2(position) + 0.5F;
        const Lens lens = record.lens;
        const bool traced = !metal::is_null_texture(record.reflections) && lens.focus.focal_length > 0.0F && lens.focus.sensor_height > 0.0F;
        const auto reflected = [&] {
            const Lens_reflections reflections = Lens_reflections::of(lens, record.reflections, source.xy, extent);
            const float2 half_size = 0.5F * float2(size);
            const uint lanes = size.x * size.y;
            each(Steps<Lens_reflections::words>((Lens_reflections::words + lanes - 1U - lane) / lanes), [&](const uint turn) {
                const uint word = lane + turn * lanes;
                rows[word] = reflections.near(word, float2(position - local) + half_size, half_size);
            });
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
            return record.ghost_gain * reflections.light(at, rows);
        };
        const Flare_layer drawn = with<&Flare_layer::ghost_count>(Flare_layer(record), traced ? 0 : record.ghost_count);
        return (traced && record.ghost_gain > 0.0F ? reflected() : float3(0.0F)) + flare_light(drawn, float3(at, metal::min(extent.x, extent.y)), spectrum).rgb;
    };
    const bool shown = !metal::isnan(source.z);
    output.write(float4(shown && visible > 0.0F ? visible * light() : float3(0.0F), float(shown)), position);
}

[[kernel]] void flare_occlusion(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> depth [[texture(1)]], constant Flare_occlusion& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 source = anchor_point(record.anchor);
    const float2 pixel = metal::floor(source.xy - record.radius) + float2(position);
    const float2 corner = pixel - source.xy;
    const bool inside = metal::all(pixel >= 0.0F && pixel < float2(texture_extent(depth)));
    const float area = record.radius > 0.0F ? metal::saturate(iris_disc_mass(record.radius, float4(corner, corner + 1.0F))) : float(metal::all(position == 0U));
    const float coverage = inside ? area : 0.0F;
    output.write(float4(coverage > 0.0F && clear_of(depth, uint2(pixel), source.z) ? coverage : 0.0F, coverage, 0.0F, float(coverage > 0.0F)), position);
}

[[kernel]] void ray_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Ray_occlusion& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const bool visible = metal::any(position >= texture_extent(depth)) || clear_of(depth, position, anchor_point(record.anchor).z);
    output.write(visible ? light.read(position) : float4(0.0F), position);
}

[[kernel]] void ray_march(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> light [[texture(1)]],
    metal_table_texture tint [[texture(2)]],
    constant Ray_march& record [[buffer(0)]]) {
    constexpr metal::sampler linear_zero(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_zero);
    const uint2 position = grid_position();
    const float4 rays = ray_light(record, float2(position) + 0.5F, [&](const float2 at) { return light.sample(linear_zero, at).rgb; });
    output.write(float4((metal::is_null_texture(tint) ? float3(1.0F) : tint.read(uint2(0U)).rgb) * rays.rgb, rays.a), position);
}
