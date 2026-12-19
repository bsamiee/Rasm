#include <metal_raytracing>

#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/medium.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool has_accumulation [[function_constant(0)]];
constant bool energy_weighted [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto visibility(const metal::raytracing::instance_acceleration_structure scene, const float3 origin, const float3 direction, const float distance, const uint ray_mask) -> float {
    const metal::raytracing::ray probe(origin, direction, 0.0F, distance);
    metal::raytracing::intersector<metal::raytracing::instancing> query;
    constexpr auto triangles = metal::raytracing::geometry_type::triangle;
    query.assume_geometry_type(ray_mask <= UCHAR_MAX ? triangles : triangles | metal::raytracing::geometry_type::curve);
    query.force_opacity(metal::raytracing::forced_opacity::opaque);
    query.accept_any_intersection(true);
    return float(query.intersect(probe, scene, ray_mask & UCHAR_MAX).type == metal::raytracing::intersection_type::none);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        const float2 random = shading::progressive_sample(as_type<uint>(tracing.w), shading::random_pixel(p, 0U));
        const float3 normal = shading::unit(normals.read(p).xyz);
        const auto trace = [&](const float3 position, const float3 direction) {
            return 1.0F - visibility(scene, shading::lifted(position, normal, tracing.x), direction, tracing.y, as_type<uint>(tracing.z));
        };
        return shading::sun_occlusion(world.xyz, normal, settings.up.xyz, sun, random, trace);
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
        const float4 tracing = settings.tracing;
        const float3 normal = shading::unit(normals.read(p).xyz);
        const float3 origin = shading::lifted(world.xyz, normal, tracing.x);
        const uint mask = as_type<uint>(tracing.z);
        const uint count = settings.count;
        const auto sum = [&](const auto& self, const uint index, const float total) __attribute__((always_inline)) -> float {
            const auto integrate_sample = [&]() {
                const float4 sun = sunlight[index];
                const float cosine = metal::dot(normal, sun.xyz);
                const float weight = energy_weighted ? sun.w * cosine : sun.w;
                return cosine > 0.0F ? metal::fma(weight, visibility(scene, origin, sun.xyz, tracing.y, mask), total) : total;
            };
            return index < count ? self(self, index + 1U, integrate_sample()) : total;
        };
        return sum(sum, 0U, has_accumulation ? previous.read(p).r : 0.0F);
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
        const float4 sky = settings.sky;
        const float4 tracing = settings.tracing;
        const uint count = uint(settings.sampling.x);
        const uint sequence = as_type<uint>(tracing.w);
        const float2 scramble = shading::random_pixel(p, 109U);
        const metal::float3x3 frame = shading::basis(normal);
        const float3 origin = shading::lifted(world.xyz, normal, tracing.x);
        const auto sum = [&](const auto& self, const uint index, const float2 held) -> float2 {
            const auto sample = [&]() {
                const float2 point = shading::progressive_sample(sequence + index, scramble);
                const float3 direction = shading::cone_sample(frame, metal::fast::sqrt(point.x), point.y);
                const float altitude = metal::dot(sky.xyz, direction);
                const float weight = energy_weighted ? (1.0F + sky.w * (2.0F * metal::max(altitude, 0.0F) - 1.0F)) : 1.0F;
                const float visible = altitude > 0.0F ? visibility(scene, origin, direction, tracing.y, as_type<uint>(tracing.z)) : 0.0F;
                return float2(weight * visible, weight);
            };
            return index < count ? self(self, index + 1U, held + sample()) : held;
        };
        return sum(sum, 0U, has_accumulation ? previous.read(p).rg : float2(0.0F));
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
    const float4 style = settings;
    const float value = style.z > 0.0F ? statistic.x / metal::max(statistic.y, FLT_MIN) : statistic.x;
    const float level = metal::saturate((value - style.x) / (style.y - style.x));
    output.write(shading::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, level), positions.read(p).w), p);
}
