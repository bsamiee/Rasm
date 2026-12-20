#pragma once

#include "primitives.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct metal_occlusion_parameters {
    float radius;
    float thickness;
    float power;
    uint32_t slices;
    uint32_t steps;
    uint32_t seed;
} metal_occlusion_parameters;

static_assert(sizeof(metal_occlusion_parameters) == 24U && alignof(metal_occlusion_parameters) == 4U);
static_assert(__builtin_offsetof(metal_occlusion_parameters, radius) == 0U && __builtin_offsetof(metal_occlusion_parameters, slices) == 12U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include "filter.h"
#include "geometry.h"

namespace shading {

constexpr constant uint occlusion_sector_count = uint(sizeof(uint) * CHAR_BIT);
constexpr constant float occlusion_sector_angle = M_PI_F / float(occlusion_sector_count);

static inline auto sectors(const float2 endpoints) -> uint {
    const float2 bounds = float2(metal::min(endpoints.x, endpoints.y), metal::max(endpoints.x, endpoints.y));
    const uint2 bins = uint2(metal::clamp(metal::ceil(bounds / occlusion_sector_angle + float(occlusion_sector_count - 1U) * 0.5F), 0.0F, float(occlusion_sector_count)));
    const auto prefix = [](const uint end) { return end == 0U ? 0U : (~0U >> (occlusion_sector_count - end)); };
    return prefix(bins.y) ^ prefix(bins.x);
}

static inline auto occlusion_flux(const uint mask, const float2 normal) -> float2 {
    const float angle = metal::precise::atan2(normal.x, normal.y);
    const float2 hemisphere = metal::clamp(angle + float2(-M_PI_2_F, M_PI_2_F), -M_PI_2_F, M_PI_2_F);
    const auto primitive = [&](const float at) {
        const float2 turn = bearing(metal::abs(at));
        const float radial = metal::fma(-turn.x, turn.y, metal::abs(at));
        const float axial = metal::copysign(turn.y * turn.y, at);
        return metal::dot(normal, float2(radial, axial));
    };
    const auto flux = [&](const float2 span) { return metal::max(primitive(span.y) - primitive(span.x), 0.0F); };

    struct Covered {
        uint mask;
        float flux;
    };

    const auto integrate = [&](const uint, const Covered held) {
        const uint first = metal::ctz(held.mask);
        const uint end = first + metal::ctz(~(held.mask >> first));
        const float2 angles = metal::clamp(float2(first, end) * occlusion_sector_angle - M_PI_2_F, hemisphere.x, hemisphere.y);
        const uint remaining = end < occlusion_sector_count ? held.mask & (~0U << end) : 0U;
        return Covered{remaining, held.flux + flux(angles)};
    };
    const float total = flux(hemisphere);
    const float blocked = fold(0U, occlusion_sector_count, 1U, Covered{mask, 0.0F}, integrate, [](const Covered held) { return held.mask != 0U; }).flux;
    return float2(blocked, total);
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
    const float2 medium,
    const float jitter,
    const uint steps) -> float2 {
    const uint2 size = texture_extent(positions);
    const float3 lifted_center = lifted(center, normal, 0.0F);
    const float3 screen_direction = unproject(pixel + screen_axis, 0.5F) - middle;
    const float3 across_slice = unit(metal::cross(metal::cross(facing, screen_direction), facing));
    const float2 projected_normal(metal::dot(normal, across_slice), metal::dot(normal, facing));
    const auto march = [&](const float side) {
        const float extent = metal::length(project(center + side * medium.x * across_slice) - pixel);
        const float reach = metal::min(extent, metal::length(float2(size)));
        const uint count = metal::min(steps, uint(metal::ceil(reach)));
        const auto sample = [&](const uint index, const uint mask) {
            const float distance = metal::max(1.0F, reach * ((float(index) + jitter) / float(count)));
            const float2 point = pixel + side * distance * screen_axis;
            const auto blocked = [&] {
                const float4 hit = positions.read(uint2(point));
                const float3 delta = hit.xyz - lifted_center;
                const float x = metal::dot(delta, across_slice);
                const float z = metal::dot(delta, facing);
                const bool front = hit.w > 0.0F && metal::dot(delta, normal) > 0.0F && metal::length_squared(delta) < medium.x * medium.x;
                return front ? sectors(metal::precise::atan2(float2(x), float2(z, z - medium.y))) : 0U;
            };
            return inside_extent(point, size) ? mask | blocked() : mask;
        };
        return metal::isfinite(reach) ? fold(0U, count, 1U, 0U, sample, [](const uint mask) { return mask != ~0U; }) : 0U;
    };
    const uint mask = march(-1.0F) | march(1.0F);
    return occlusion_flux(mask, projected_normal);
}

template <typename Unproject, typename Project>
static inline auto ambient_occlusion(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 position,
    const float4 style,
    const uint steps,
    const uint seed,
    const Unproject unproject,
    const Project project) -> float {
    const float4 center = positions.read(position);
    const auto shade = [&] {
        const float3 normal = unit(normals.read(position).xyz);
        const float2 jitter = random_pixel(position, seed);
        const uint slices = uint(style.w);
        const float2 pixel = sample_position(position);
        const float3 middle = unproject(pixel, 0.5F);
        const float3 facing = unit(unproject(pixel, 0.0F) - middle);
        const auto sum = [&](const uint slice, const float2 held) {
            const float angle = (float(slice) + jitter.x) / float(slices);
            const float2 axis(metal::cospi(angle), metal::sinpi(angle));
            return held + occluded_slice(positions, unproject, project, pixel, center.xyz, normal, middle, facing, axis, style.xy, jitter.y, steps);
        };
        const float2 flux = fold(0U, slices, 1U, float2(0.0F), sum);
        return metal::saturate(style.z * safe_div(flux.x, flux.y));
    };
    return center.w > 0.0F && style.x > 0.0F && style.y > 0.0F && steps > 0U ? shade() : 0.0F;
}

static inline auto filtered_occlusion(const metal::texture2d<float, metal::access::read> occlusion,
    const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 position,
    const float4 settings) -> float {
    const float4 center = positions.read(position);
    const float3 normal = unit(normals.read(position).xyz);
    const auto tap = [&](const int index) __attribute__((always_inline)) {
        const int2 delta = int2(index % 3 - 1, index / 3 - 1);
        const int2 point = int2(position) + delta * int(settings.z);
        const float4 neighbor = clamped(positions, point);
        const float spread = gaussian_weight(metal::length_squared(neighbor.xyz - center.xyz), settings.x);
        const float agreement = metal::saturate(metal::dot(unit(clamped(normals, point).xyz), normal));
        const float similar = settings.y > 0.0F ? metal::fast::powr(agreement, settings.y) : 1.0F;
        const float weight = neighbor.w > 0.0F ? spread * similar * float((2 - metal::abs(delta.x)) * (2 - metal::abs(delta.y))) : 0.0F;
        return float2(clamped(occlusion, point).r, 1.0F) * weight;
    };
    const auto sum = [&](const auto... index) { return (... + tap(index)); };
    const auto filtered = [&]() {
        const float2 result = sum(0, 1, 2, 3, 4, 5, 6, 7, 8);
        return safe_div(result.x, result.y, occlusion.read(position).r);
    };
    return center.w > 0.0F ? filtered() : 0.0F;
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
    const auto march = [&](const uint index, const float held) {
        const float fraction = (float(index) + metal::saturate(jitter)) / float(steps);
        const float4 projected = project(start + travel * fraction);
        const auto sample = [&]() {
            const float4 neighbor = positions.read(uint2(projected.xy));
            const float delta = projected.z - depth(neighbor.xyz);
            const float within = metal::smoothstep(0.0F, 0.15F * thickness, delta) * (1.0F - metal::smoothstep(0.6F * thickness, thickness, delta));
            const float falloff = fade < 1.0F ? 1.0F - metal::smoothstep(fade, 1.0F, fraction) : 1.0F;
            return neighbor.w > 0.0F ? metal::max(held, within * falloff) : held;
        };
        return projected.w > 0.0F && inside_extent(projected.xy, size) ? sample() : held;
    };
    return thickness > 0.0F ? fold(0U, steps, 1U, 0.0F, march, [](const float held) { return held < 1.0F; }) : 0.0F;
}

}

#endif
