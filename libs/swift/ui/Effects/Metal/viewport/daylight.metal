#include <metal_raytracing>

#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/random/sequences.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool has_accumulation [[function_constant(0)]];
constant bool energy_weighted [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto visibility(const metal::raytracing::instance_acceleration_structure scene, const float3 surface, const float3 normal, const float4 tracing) {
    return [=, origin = shading::lifted(surface, normal, tracing.x), mask = as_type<uint>(tracing.z)](const float3 direction) {
        constexpr auto triangles = metal::raytracing::geometry_type::triangle;
        metal::raytracing::intersector<metal::raytracing::instancing> query;
        query.assume_geometry_type(mask <= UCHAR_MAX ? triangles : triangles | metal::raytracing::geometry_type::curve);
        query.force_opacity(metal::raytracing::forced_opacity::opaque);
        query.accept_any_intersection(true);
        return float(query.intersect(metal::raytracing::ray(origin, direction, 0.0F, tracing.y), scene, mask & UCHAR_MAX).type == metal::raytracing::intersection_type::none);
    };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_sun_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_sun_shadow& settings [[buffer(0)]],
    const metal::raytracing::instance_acceleration_structure scene [[buffer(1)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto shadow = [&]() {
        const float4 sun = settings.sun;
        const float4 tracing = settings.tracing;
        const float3 normal = safe_normalize(normals.read(p).xyz);
        const float3 direction = shading::basis(sun.xyz) * sample_sequence(p, as_type<uint>(tracing.w), 0U)(0U).cap(1.0F - sun.w);
        const bool sunward = metal::dot(direction, settings.up.xyz) > 0.0F && metal::dot(direction, normal) > 0.0F;
        return sunward ? 1.0F - visibility(scene, world.xyz, normal, tracing)(direction) : 1.0F;
    };
    output.write(float4(world.w > 0.0F ? shadow() : 0.0F), p);
}

[[kernel]] void viewport_sunlight_hours(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> previous [[texture(3), function_constant(has_accumulation)]],
    const constant shader_sunlight& settings [[buffer(0)]],
    const metal::raytracing::instance_acceleration_structure scene [[buffer(1)]],
    const device float4* const sunlight [[buffer(2)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto integrate = [&]() {
        const float3 normal = safe_normalize(normals.read(p).xyz);
        const auto visible = visibility(scene, world.xyz, normal, settings.tracing);
        return fold(Steps<shader_sun_most_positions>(settings.count), has_accumulation ? previous.read(p).r : 0.0F, [&](const uint index, const float total) {
            const float4 sun = sunlight[index];
            const float cosine = metal::dot(normal, sun.xyz);
            const float weight = energy_weighted ? sun.w * cosine : sun.w;
            return cosine > 0.0F ? metal::fma(weight, visible(sun.xyz), total) : total;
        });
    };
    output.write(float4(world.w > 0.0F ? integrate() : 0.0F), p);
}

[[kernel]] void viewport_sky_exposure(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> previous [[texture(3), function_constant(has_accumulation)]],
    const constant shader_sky_exposure& settings [[buffer(0)]],
    const metal::raytracing::instance_acceleration_structure scene [[buffer(1)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto integrate = [&]() {
        const float3 normal = safe_normalize(normals.read(p).xyz);
        const float4 sky = settings.sky;
        const uint sequence = as_type<uint>(settings.tracing.w);
        const metal::float3x3 frame = shading::basis(normal);
        const auto visible = visibility(scene, world.xyz, normal, settings.tracing);
        return fold(Steps<shader_ray_most_samples>(settings.sampling.x), has_accumulation ? previous.read(p).rg : float2(0.0F), [&](const uint index, const float2 held) {
            const float3 direction = frame * sample_sequence(p, sequence + index, 0U)(0U).hemisphere();
            const float altitude = metal::dot(sky.xyz, direction);
            const float weight = energy_weighted ? (1.0F + sky.w * (2.0F * metal::max(altitude, 0.0F) - 1.0F)) : 1.0F;
            return held + float2(altitude > 0.0F ? weight * visible(direction) : 0.0F, weight);
        });
    };
    output.write(float4(world.w > 0.0F ? integrate() : float2(0.0F), 0.0F, world.w), p);
}

[[kernel]] void viewport_daylight_ramp(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> accumulated [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(3)]],
    const constant float4& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float2 statistic = accumulated.read(p).rg;
    const float value = settings.z > 0.0F ? safe_div(statistic.x, statistic.y) : statistic.x;
    const float level = metal::saturate(safe_div(value - settings.x, settings.y - settings.x, float(value >= settings.x)));
    output.write(shading::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, level), positions.read(p).w), p);
}
