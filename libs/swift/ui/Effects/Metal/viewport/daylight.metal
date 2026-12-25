#include <metal_raytracing>

#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/medium.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool has_accumulation [[function_constant(0)]];
constant bool energy_weighted [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto visibility(const metal::raytracing::instance_acceleration_structure scene, const float3 origin, const float3 direction, const shader_ray_options rays) -> float {
    const metal::raytracing::ray probe(origin, direction, 0.0F, metal::max(rays.maximum_distance, 1e-6F));
    metal::raytracing::intersector<metal::raytracing::instancing> query;
    constexpr auto triangles = metal::raytracing::geometry_type::triangle;
    query.assume_geometry_type(rays.mask <= UCHAR_MAX ? triangles : triangles | metal::raytracing::geometry_type::curve);
    query.force_opacity(metal::raytracing::forced_opacity::opaque);
    query.accept_any_intersection(true);
    return float(query.intersect(probe, scene, rays.mask & UCHAR_MAX).type == metal::raytracing::intersection_type::none);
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
        const shader_ray_options rays = settings.rays;
        const float4 sun(settings.sun, metal::cos(metal::clamp(settings.angular_radius, 0.0F, M_PI_2_F)));
        const float2 random = shading::progressive_sample(rays.sequence, shading::random_pixel(p, 0U));
        const float3 normal = shading::unit(normals.read(p).xyz);
        const auto trace = [&](const float3 position, const float3 direction) {
            return 1.0F - visibility(scene, shading::lifted(position, normal, metal::max(rays.normal_bias, 0.0F)), direction, rays);
        };
        return shading::sun_occlusion(world.xyz, normal, settings.up, sun, random, trace);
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
        const shader_ray_options rays = settings.rays;
        const float3 normal = shading::unit(normals.read(p).xyz);
        const float3 origin = shading::lifted(world.xyz, normal, metal::max(rays.normal_bias, 0.0F));
        return fold(0U, metal::min(settings.count, uint(shader_daylight_ray_limit)), 1U, has_accumulation ? previous.read(p).r : 0.0F, [&](const uint index, const float total) {
            const float4 sun = sunlight[index];
            const float cosine = metal::dot(normal, sun.xyz);
            const float weight = energy_weighted ? sun.w * cosine : sun.w;
            return cosine > 0.0F ? metal::fma(weight, visibility(scene, origin, sun.xyz, rays), total) : total;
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
        const float3 normal = shading::unit(normals.read(p).xyz);
        const shader_ray_options rays = settings.rays;
        const float contrast = metal::clamp(settings.contrast, 0.0F, 0.995F);
        const uint count = metal::min(settings.count, uint(shader_daylight_ray_limit));
        const float2 scramble = shading::random_pixel(p, 109U);
        const metal::float3x3 frame = shading::basis(normal);
        const float3 origin = shading::lifted(world.xyz, normal, metal::max(rays.normal_bias, 0.0F));
        return fold(0U, count, 1U, has_accumulation ? previous.read(p).rg : float2(0.0F), [&](const uint index, const float2 held) {
            const float2 point = shading::progressive_sample(rays.sequence + index, scramble);
            const float3 direction = shading::cone_sample(frame, metal::fast::sqrt(point.x), point.y);
            const float altitude = metal::dot(settings.up, direction);
            const float weight = energy_weighted ? (1.0F + contrast * (2.0F * metal::max(altitude, 0.0F) - 1.0F)) : 1.0F;
            const float visible = altitude > 0.0F ? visibility(scene, origin, direction, rays) : 0.0F;
            return held + float2(weight * visible, weight);
        });
    };
    output.write(float4(world.w > 0.0F ? integrate() : float2(0.0F), 0.0F, world.w), p);
}

[[kernel]] void viewport_daylight_ramp(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> accumulated [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(3)]],
    const constant shader_daylight_ramp& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float2 statistic = accumulated.read(p).rg;
    const float value = settings.statistic == shader_daylight_statistic_fraction ? statistic.x / metal::max(statistic.y, FLT_MIN) : statistic.x;
    const float level = metal::saturate((value - settings.range.x) / metal::max(settings.range.y - settings.range.x, 1e-6F));
    output.write(shading::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, level), positions.read(p).w), p);
}
