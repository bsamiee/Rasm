#include <metal_raytracing>

#include "graphics/shading/sampling.h"
#include "viewport/viewport.h"

using namespace viewport;
using namespace metal::raytracing;

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool has_accumulation [[function_constant(0)]];
constant bool energy_weighted [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto visibility(const instance_acceleration_structure scene, const float3 origin, const float3 direction, const float distance, const uint mask) -> float {
    const ray probe(origin, direction, 0.0F, distance);
    intersector<instancing> query;
    query.assume_geometry_type(geometry_type::triangle);
    query.force_opacity(forced_opacity::opaque);
    query.accept_any_intersection(true);
    return query.intersect(probe, scene, mask).type == intersection_type::none ? 1.0F : 0.0F;
}

static inline auto lifted(const float3 point, const float3 normal, const float bias) -> float3 {
    const float magnitude = max3(abs(point.x), abs(point.y), abs(point.z));
    return point + normal * max(bias, 8.0F * FLT_EPSILON * magnitude);
}

static inline auto basis(const float3 axis) -> float3x3 {
    const float3 tangent = across(axis);
    return float3x3(tangent, cross(axis, tangent), axis);
}

static inline auto cone_sample(const float3x3 frame, const float cosine, const float azimuth) -> float3 {
    const float radial = fast::sqrt(max(0.0F, (1.0F - cosine) * (1.0F + cosine)));
    return frame * float3(radial * fast::cospi(2.0F * azimuth), radial * fast::sinpi(2.0F * azimuth), cosine);
}

static inline auto incident_light(const instance_acceleration_structure scene, const float3 position, const float3 normal, const float3 direction, const float4 tracing) -> float2 {
    const float cosine = saturate(dot(normal, direction));
    const float visible = cosine > 0.0F ? visibility(scene, lifted(position, normal, tracing.x), direction, tracing.y, as_type<uint>(tracing.z)) : 0.0F;
    return float2(visible, visible * cosine);
}

static inline auto progressive_sample(const uint index, const float2 scramble) -> float2 { return fract(scramble + float2(float(index) * 0.6180339887498948F, float(reverse_bits(index)) * 0x1p-32F)); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void viewport_sun_shadow(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const constant float4* settings [[buffer(0)]],
    const instance_acceleration_structure scene [[buffer(1)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto shadow = [&]() {
        const float4 sun = settings[0];
        const float4 tracing = settings[1];
        const float2 random = progressive_sample(as_type<uint>(tracing.w), random_pixel(p, 0U));
        const float3 direction = cone_sample(basis(sun.xyz), mix(sun.w, 1.0F, random.x), random.y);
        const float3 normal = unit(normals.read(p).xyz);
        return dot(direction, settings[2].xyz) > 0.0F ? 1.0F - incident_light(scene, world.xyz, normal, direction, tracing).x : 1.0F;
    };
    output.write(float4(world.w > 0.0F ? shadow() : 0.0F), p);
}

[[kernel]] void viewport_sunlight_hours(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const texture2d<float, access::read> previous [[texture(3), function_constant(has_accumulation)]],
    const constant float4* settings [[buffer(0)]],
    const instance_acceleration_structure scene [[buffer(1)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto integrate = [&]() {
        const float4 start = settings[0];
        const float4 end = settings[1];
        const float4 tracing = settings[2];
        const float2 random = progressive_sample(as_type<uint>(tracing.w), random_pixel(p, 83U));
        const float3 sunlight = unit(mix(start.xyz, end.xyz, random.x));
        const float3 normal = unit(normals.read(p).xyz);
        const float2 visible = dot(sunlight, settings[3].yzw) > 0.0F ? incident_light(scene, world.xyz, normal, sunlight, tracing) : float2(0.0F);
        const float value = energy_weighted ? visible.y * mix(start.w, end.w, random.x) : visible.x;
        const float accumulated = has_accumulation ? previous.read(p).r : 0.0F;
        return accumulated + value * settings[3].x;
    };
    output.write(float4(world.w > 0.0F ? integrate() : 0.0F), p);
}

[[kernel]] void viewport_sky_exposure(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const texture2d<float, access::read> previous [[texture(3), function_constant(has_accumulation)]],
    const constant float4* settings [[buffer(0)]],
    const instance_acceleration_structure scene [[buffer(1)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto integrate = [&]() {
        const float3 normal = unit(normals.read(p).xyz);
        const float4 sky = settings[0];
        const float4 tracing = settings[1];
        const uint count = uint(settings[2].x);
        const uint sequence = as_type<uint>(tracing.w);
        const float2 scramble = random_pixel(p, 109U);
        const float3x3 frame = basis(normal);
        const float3 origin = lifted(world.xyz, normal, tracing.x);
        const auto sum = [&](const auto& self, const uint index, const float2 held) -> float2 {
            const auto sample = [&]() {
                const float2 point = progressive_sample(sequence + index, scramble);
                const float3 direction = cone_sample(frame, fast::sqrt(point.x), point.y);
                const float altitude = dot(sky.xyz, direction);
                const float weight = energy_weighted ? (1.0F + sky.w * (2.0F * max(altitude, 0.0F) - 1.0F)) : 1.0F;
                const float visible = altitude > 0.0F ? visibility(scene, origin, direction, tracing.y, as_type<uint>(tracing.z)) : 0.0F;
                return float2(weight * visible, weight);
            };
            return index < count ? self(self, index + 1U, held + sample()) : held;
        };
        return sum(sum, 0U, has_accumulation ? previous.read(p).rg : float2(0.0F));
    };
    output.write(float4(world.w > 0.0F ? integrate() : float2(0.0F), 0.0F, world.w), p);
}

[[kernel]] void viewport_daylight_ramp(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> accumulated [[texture(1)]],
    const texture2d<float, access::read> positions [[texture(2)]],
    const texture2d<float, access::read> ramp [[texture(3)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float2 statistic = accumulated.read(p).rg;
    const float4 style = settings[0];
    const float value = style.z > 0.0F ? statistic.x / max(statistic.y, FLT_MIN) : statistic.x;
    const float level = saturate((value - style.x) / (style.y - style.x));
    output.write(with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, level), positions.read(p).w), p);
}
