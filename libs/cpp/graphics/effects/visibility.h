#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/filter.h"
#include "viewport_operations.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace viewport {

static inline auto sectors(const float2 endpoints) -> uint {
    const float2 angles = endpoints / M_PI_F + 0.5F;
    const uint2 bins = metal::min(uint2(32.0F * metal::saturate(angles)), 31U);
    return metal::any(angles > 0.0F) && metal::any(angles < 1.0F) ? (~0U << metal::min(bins.x, bins.y)) & (~0U >> (31U - metal::max(bins.x, bins.y))) : 0U;
}

template <typename Unproject, typename Project>
static inline auto occluded_slice(const metal::texture2d<float, metal::access::read> positions,
    const Unproject unproject,
    const Project project,
    const float2 pixel,
    const float3 center,
    const float3 normal,
    const float3 middle,
    const float3 facing,
    const float2 screen_axis,
    const float4 style,
    const float jitter,
    const uint steps) -> float {
    const uint2 size = texture_extent(positions);
    const float3 unprojected_axis = unproject(pixel + screen_axis, 0.5F) - middle;
    const float3 slice_axis = viewport::unit(unprojected_axis - metal::dot(unprojected_axis, facing) * facing);
    const float radius_pixels = metal::max(1.0F, metal::fast::length(project(center + slice_axis * style.x) - pixel));
    const float normal_angle = metal::precise::atan2(metal::dot(normal, slice_axis), metal::dot(normal, facing));
    const uint hemisphere = metal::abs(normal_angle) < M_PI_F ? sectors(float2(normal_angle - M_PI_2_F, normal_angle + M_PI_2_F)) : 0U;
    const float stride = radius_pixels / float(steps);
    const float radius_squared = style.x * style.x;
    const auto march = [&](const auto& self, const uint index, const uint mask) -> uint {
        if (index >= steps) {
            return mask;
        }
        const auto sample = [&](const float side) __attribute__((always_inline)) {
            const float distance = metal::max(1.0F + float(index), stride * (float(index) + jitter + 0.5F));
            const float2 point = pixel + screen_axis * side * distance;
            const auto blocked = [&]() __attribute__((always_inline)) {
                const float4 hit = positions.read(uint2(point));
                const float3 delta = hit.xyz - center;
                const float distance_squared = metal::length_squared(delta);
                const float x = metal::dot(delta, slice_axis);
                const float z = metal::dot(delta, facing);
                const auto visibility = [&]() __attribute__((always_inline)) {
                    const float thickness = style.y * (1.0F + metal::fast::sqrt(distance_squared) / style.x);
                    return metal::dot(delta, normal) > thickness * 0.05F ? sectors(metal::fast::atan2(float2(x), float2(z, z - thickness))) : 0U;
                };
                return hit.w > 0.0F && distance_squared < radius_squared ? visibility() : 0U;
            };
            return viewport::inside(point, size) ? blocked() : 0U;
        };
        [[clang::musttail]] return self(self, index + 1U, mask | sample(-1.0F) | sample(1.0F));
    };
    const uint blocked = march(march, 0U, 0U);
    return float(metal::popcount(blocked & hemisphere)) / float(metal::max(1U, metal::popcount(hemisphere)));
}

template <typename Unproject, typename Project>
static inline auto ambient_occlusion(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 p,
    const float4 style,
    const uint steps,
    const uint seed,
    const Unproject unproject,
    const Project project) -> float {
    const float4 center = positions.read(p);
    const auto shade = [&]() {
        const float3 normal = viewport::unit(normals.read(p).xyz);
        const float2 jitter = viewport::random_pixel(p, seed);
        const uint slices = uint(style.w);
        const float2 pixel = viewport::sample_position(p);
        const float3 middle = unproject(pixel, 0.5F);
        const float3 facing = viewport::unit(unproject(pixel, 0.0F) - middle);
        const auto sum = [&](const auto& self, const uint slice, const float held) -> float {
            if (slice >= slices) {
                return held;
            }
            const float angle = (float(slice) + jitter.x) / float(slices);
            const float2 axis = float2(metal::fast::cospi(angle), metal::fast::sinpi(angle));
            [[clang::musttail]] return self(self, slice + 1U, held + occluded_slice(positions, unproject, project, pixel, center.xyz, normal, middle, facing, axis, style, jitter.y, steps));
        };
        return metal::saturate(sum(sum, 0U, 0.0F) * style.z / float(slices));
    };
    return center.w > 0.0F ? shade() : 0.0F;
}

static inline auto filtered_occlusion(const metal::texture2d<float, metal::access::read> occlusion,
    const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 p,
    const float4 settings) -> float {
    const float4 center = positions.read(p);
    const float3 normal = viewport::unit(normals.read(p).xyz);
    const auto tap = [&](const int index) __attribute__((always_inline)) {
        const int2 delta = int2(index % 3 - 1, index / 3 - 1);
        const int2 point = int2(p) + delta * int(settings.z);
        const float4 neighbor = clamped(positions, point);
        const float spread = gaussian_weight(metal::length_squared(neighbor.xyz - center.xyz), settings.x);
        const float agreement = metal::saturate(metal::dot(viewport::unit(clamped(normals, point).xyz), normal));
        const float similar = settings.y > 0.0F ? metal::fast::powr(agreement, settings.y) : 1.0F;
        const float weight = spread * similar * metal::step(1e-6F, neighbor.w) * float((2 - metal::abs(delta.x)) * (2 - metal::abs(delta.y)));
        return float2(clamped(occlusion, point).r, 1.0F) * weight;
    };
    const auto sum = [&](const auto... index) { return (... + tap(index)); };
    const auto filtered = [&]() {
        const float2 result = sum(0, 1, 2, 3, 4, 5, 6, 7, 8);
        return result.x / metal::max(result.y, FLT_MIN);
    };
    return center.w > 0.0F ? filtered() : 0.0F;
}

// --- [DAYLIGHT]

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

static inline auto progressive_sample(const uint index, const float2 scramble) -> float2 {
    return metal::fract(scramble + float2(float(index) * 0.6180339887498948F, float(metal::reverse_bits(index)) * 0x1p-32F));
}

template <typename Trace>
static inline auto sun_occlusion(const float3 position, const float3 normal, const float3 up, const float4 sun, const float2 random, const Trace trace) -> float {
    const float3 direction = cone_sample(basis(sun.xyz), metal::mix(sun.w, 1.0F, random.x), random.y);
    return metal::dot(direction, up) > 0.0F && metal::dot(direction, normal) > 0.0F ? trace(position, direction) : 1.0F;
}

template <typename Project, typename Depth>
static inline auto contact_occlusion(const metal::texture2d<float, metal::access::read> positions,
    const float3 start,
    const float3 travel,
    const float thickness,
    const float fade,
    const uint steps,
    const float jitter,
    const Project project,
    const Depth depth) -> float {
    const uint2 size = texture_extent(positions);
    const auto march = [&](const auto& self, const uint index, const float held) -> float {
        if (index > steps || held >= 0.999F) {
            return held;
        }
        const auto tap = [&]() {
            const float fraction = (float(index) + jitter) / float(steps);
            const float4 projected = project(start + travel * fraction);
            const auto sample = [&]() {
                const float4 neighbor = positions.read(uint2(projected.xy));
                const float delta = projected.z - depth(neighbor.xyz);
                const float within = metal::smoothstep(0.0F, 0.15F * thickness, delta) * (1.0F - metal::smoothstep(0.6F * thickness, thickness, delta));
                return neighbor.w > 0.0F ? metal::max(held, within * (1.0F - metal::smoothstep(fade, 1.0F, fraction))) : held;
            };
            return projected.w > 0.0F && inside(projected.xy, size) ? sample() : held;
        };
        [[clang::musttail]] return self(self, index + 1U, tap());
    };
    return march(march, 1U, 0.0F);
}

}

#endif
