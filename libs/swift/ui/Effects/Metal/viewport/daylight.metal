#include <metal_raytracing>

#include "graphics/effects/viewport.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/viewport/view.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool has_accumulation [[function_constant(0)]];
constant bool energy_weighted [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto visibility(const metal::raytracing::instance_acceleration_structure scene, const float3 surface, const float3 normal, const shader_ray_tracing tracing) {
    return [=, origin = shading::lifted(surface, normal, tracing.lift)](const float3 direction) {
        constexpr auto triangles = metal::raytracing::geometry_type::triangle;
        metal::raytracing::intersector<metal::raytracing::instancing> query;
        query.assume_geometry_type(tracing.mask <= UCHAR_MAX ? triangles : triangles | metal::raytracing::geometry_type::curve);
        query.force_opacity(metal::raytracing::forced_opacity::opaque);
        query.accept_any_intersection(true);
        return float(query.intersect(metal::raytracing::ray(origin, direction, 0.0F, tracing.reach), scene, tracing.mask & UCHAR_MAX).type == metal::raytracing::intersection_type::none);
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
        const float3 normal = safe_normalize(normals.read(p).xyz);
        const float3 direction = shading::basis(float3(settings.sun)) * sample_sequence(p, settings.tracing.sequence, 0U)(0U).cap(1.0F - settings.edge);
        const bool sunward = metal::dot(direction, float3(settings.up)) > 0.0F && metal::dot(direction, normal) > 0.0F;
        return sunward ? 1.0F - visibility(scene, world.xyz, normal, settings.tracing)(direction) : 1.0F;
    };
    output.write(float4(world.w > 0.0F ? shadow() : 0.0F), p);
}

[[kernel]] void viewport_sunlight_hours(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> previous [[texture(3), function_constant(has_accumulation)]],
    const constant shader_sunlight& settings [[buffer(0)]],
    const metal::raytracing::instance_acceleration_structure scene [[buffer(1)]],
    const device shader_sun_position* const sunlight [[buffer(2)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto integrate = [&]() {
        const float3 normal = safe_normalize(normals.read(p).xyz);
        const auto visible = visibility(scene, world.xyz, normal, settings.tracing);
        return fold(Steps<shader_sun_most_positions>(settings.count), has_accumulation ? previous.read(p).r : 0.0F, [&](const uint index, const float total) {
            const shader_sun_position sun = sunlight[index];
            const float3 direction(sun.direction);
            const float cosine = metal::dot(normal, direction);
            const float weight = energy_weighted ? sun.light * cosine : sun.light;
            return cosine > 0.0F ? metal::fma(weight, visible(direction), total) : total;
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
        const metal::float3x3 frame = shading::basis(normal);
        const float contrast = metal::clamp(settings.contrast, 0.0F, 0.995F);
        const auto visible = visibility(scene, world.xyz, normal, settings.tracing);
        return fold(Steps<shader_ray_most_samples>(settings.rays), has_accumulation ? previous.read(p).rg : float2(0.0F), [&](const uint index, const float2 held) {
            const float3 direction = frame * sample_sequence(p, settings.tracing.sequence + index, 0U)(0U).hemisphere();
            const float altitude = metal::dot(float3(settings.up), direction);
            const float weight = 1.0F + contrast * (2.0F * metal::max(altitude, 0.0F) - 1.0F);
            return held + float2(altitude > 0.0F ? weight * visible(direction) : 0.0F, weight);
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
    const float value = settings.relative != 0U ? safe_div(statistic.x, statistic.y) : statistic.x;
    const float level = metal::saturate(safe_div(value - settings.range[0], settings.range[1] - settings.range[0], float(value >= settings.range[0])));
    output.write(shading::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, level), positions.read(p).w), p);
}
