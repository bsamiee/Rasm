#include <metal_raytracing>

#include "graphics/shading/sampling.h"
#include "viewport/viewport.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool has_accumulation [[function_constant(0)]];
constant bool energy_weighted [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto visibility(const metal::raytracing::instance_acceleration_structure scene, const float3 origin, const float3 direction, const float distance, const uint mask) -> float {
    const metal::raytracing::ray probe(origin, direction, 0.0F, distance);
    metal::raytracing::intersector<metal::raytracing::instancing> query;
    query.assume_geometry_type(metal::raytracing::geometry_type::triangle);
    query.force_opacity(metal::raytracing::forced_opacity::opaque);
    query.accept_any_intersection(true);
    return query.intersect(probe, scene, mask).type == metal::raytracing::intersection_type::none ? 1.0F : 0.0F;
}

static inline auto lifted(const float3 point, const float3 normal, const float bias) -> float3 {
    const float magnitude = metal::max3(metal::abs(point.x), metal::abs(point.y), metal::abs(point.z));
    return point + normal * metal::max(bias, 8.0F * FLT_EPSILON * magnitude);
}

static inline auto basis(const float3 axis) -> metal::float3x3 {
    const float3 tangent = viewport::across(axis);
    return metal::float3x3(tangent, metal::cross(axis, tangent), axis);
}

static inline auto cone_sample(const metal::float3x3 frame, const float cosine, const float azimuth) -> float3 {
    const float radial = metal::fast::sqrt(metal::max(0.0F, (1.0F - cosine) * (1.0F + cosine)));
    return frame * float3(radial * metal::fast::cospi(2.0F * azimuth), radial * metal::fast::sinpi(2.0F * azimuth), cosine);
}

static inline auto incident_light(const metal::raytracing::instance_acceleration_structure scene, const float3 position, const float3 normal, const float3 direction, const float4 tracing) -> float2 {
    const float cosine = metal::saturate(metal::dot(normal, direction));
    const float visible = cosine > 0.0F ? visibility(scene, lifted(position, normal, tracing.x), direction, tracing.y, as_type<uint>(tracing.z)) : 0.0F;
    return float2(visible, visible * cosine);
}

static inline auto progressive_sample(const uint index, const float2 scramble) -> float2 {
    return metal::fract(scramble + float2(float(index) * 0.6180339887498948F, float(metal::reverse_bits(index)) * 0x1p-32F));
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
        const float2 random = progressive_sample(as_type<uint>(tracing.w), viewport::random_pixel(p, 0U));
        const float3 direction = cone_sample(basis(sun.xyz), metal::mix(sun.w, 1.0F, random.x), random.y);
        const float3 normal = viewport::unit(normals.read(p).xyz);
        return metal::dot(direction, settings.up.xyz) > 0.0F ? 1.0F - incident_light(scene, world.xyz, normal, direction, tracing).x : 1.0F;
    };
    output.write(float4(world.w > 0.0F ? shadow() : 0.0F), p);
}

[[kernel]] void viewport_sunlight_hours(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> previous [[texture(3), function_constant(has_accumulation)]],
    const constant shader_sunlight_hours& settings [[buffer(0)]],
    const metal::raytracing::instance_acceleration_structure scene [[buffer(1)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto integrate = [&]() {
        const float4 start = settings.start;
        const float4 end = settings.end;
        const float4 tracing = settings.tracing;
        const float2 random = progressive_sample(as_type<uint>(tracing.w), viewport::random_pixel(p, 83U));
        const float3 sunlight = viewport::unit(metal::mix(start.xyz, end.xyz, random.x));
        const float3 normal = viewport::unit(normals.read(p).xyz);
        const float2 visible = metal::dot(sunlight, settings.interval.yzw) > 0.0F ? incident_light(scene, world.xyz, normal, sunlight, tracing) : float2(0.0F);
        const float value = energy_weighted ? visible.y * metal::mix(start.w, end.w, random.x) : visible.x;
        const float accumulated = has_accumulation ? previous.read(p).r : 0.0F;
        return accumulated + value * settings.interval.x;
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
        const float3 normal = viewport::unit(normals.read(p).xyz);
        const float4 sky = settings.sky;
        const float4 tracing = settings.tracing;
        const uint count = uint(settings.sampling.x);
        const uint sequence = as_type<uint>(tracing.w);
        const float2 scramble = viewport::random_pixel(p, 109U);
        const metal::float3x3 frame = basis(normal);
        const float3 origin = lifted(world.xyz, normal, tracing.x);
        const auto sum = [&](const auto& self, const uint index, const float2 held) -> float2 {
            const auto sample = [&]() {
                const float2 point = progressive_sample(sequence + index, scramble);
                const float3 direction = cone_sample(frame, metal::fast::sqrt(point.x), point.y);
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
    output.write(viewport::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, level), positions.read(p).w), p);
}
