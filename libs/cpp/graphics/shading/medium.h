#pragma once

#include "primitives.h"
#ifdef __METAL_VERSION__
#include "filter.h"
#include "geometry.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace shading {

constexpr constant uint occlusion_sector_count = uint(sizeof(uint) * CHAR_BIT);
constexpr constant float occlusion_sector_angle = M_PI_F / float(occlusion_sector_count);

}
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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
namespace shading {

struct Occlusion_frame {
    float2 pixel;
    float3 center;
    float3 origin;
    float3 normal;
    float3 middle;
    float3 facing;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [AMBIENT_OCCLUSION]

static inline auto sectors(const float2 endpoints) -> uint {
    const float2 bounds = float2(metal::min(endpoints.x, endpoints.y), metal::max(endpoints.x, endpoints.y));
    const uint2 bins = uint2(metal::clamp(metal::ceil(bounds / occlusion_sector_angle + float(occlusion_sector_count - 1U) * 0.5F), 0.0F, float(occlusion_sector_count)));
    const auto prefix = [](const uint end) { return end == 0U ? 0U : (~0U >> (occlusion_sector_count - end)); };
    return prefix(bins.y) ^ prefix(bins.x);
}

static inline auto occlusion_flux(const uint mask, const float2 normal) -> float2 {
    const float angle = metal::any(normal != 0.0F) ? metal::precise::atan2(normal.x, normal.y) : 0.0F;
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
    return float2(mask == ~0U ? total : fold(0U, occlusion_sector_count, 1U, Covered{mask, 0.0F}, integrate, [](const Covered held) { return held.mask != 0U; }).flux, total);
}

template <typename Unproject, typename Project>
static inline auto occluded_slice(const metal::texture2d<float, metal::access::read> positions,
    const Unproject unproject,
    const Project project,
    const Occlusion_frame frame,
    const float2 screen_axis,
    const float2 medium,
    const float jitter,
    const uint steps) -> float2 {
    const uint2 size = texture_extent(positions);
    const float3 screen_direction = unproject(frame.pixel + screen_axis, 0.5F) - frame.middle;
    const float3 across_slice = unit(metal::cross(metal::cross(frame.facing, screen_direction), frame.facing));
    const float2 projected_normal(metal::dot(frame.normal, across_slice), metal::dot(frame.normal, frame.facing));
    const auto march = [&](const float side, const uint initial) {
        const float extent = metal::length(project(frame.center + side * medium.x * across_slice) - frame.pixel);
        const float reach = metal::min(extent, metal::length(float2(size)));
        const uint count = metal::isfinite(reach) ? metal::min(steps, uint(metal::ceil(reach))) : 0U;
        const auto sample = [&](const uint index, const uint mask) {
            const float distance = metal::max(1.0F, reach * ((float(index) + jitter) / float(count)));
            const float2 point = frame.pixel + side * distance * screen_axis;
            const auto blocked = [&] {
                const float4 hit = positions.read(uint2(point));
                const float3 delta = hit.xyz - frame.origin;
                const float x = metal::dot(delta, across_slice);
                const float z = metal::dot(delta, frame.facing);
                const bool front = hit.w > 0.0F && metal::dot(delta, frame.normal) > 0.0F && metal::length_squared(delta) < medium.x * medium.x;
                return front ? sectors(metal::precise::atan2(float2(x), float2(z, z - medium.y))) : 0U;
            };
            return inside_extent(point, size) ? mask | blocked() : mask;
        };
        return fold(0U, count, 1U, initial, sample, [](const uint mask) { return mask != ~0U; });
    };
    const uint left = march(-1.0F, 0U);
    return occlusion_flux(left == ~0U ? left : march(1.0F, left), projected_normal);
}

template <typename Unproject, typename Project>
static inline auto ambient_occlusion(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 position,
    const metal_occlusion_parameters parameters,
    const Unproject unproject,
    const Project project) -> float {
    const float4 center = positions.read(position);
    const auto shade = [&] {
        const float3 normal = unit(normals.read(position).xyz);
        const float2 jitter = random_pixel(position, parameters.seed);
        const float2 pixel = sample_position(position);
        const float3 middle = unproject(pixel, 0.5F);
        const float3 facing = unit(unproject(pixel, 0.0F) - middle);
        const Occlusion_frame frame{pixel, center.xyz, lifted(center.xyz, normal, 0.0F), normal, middle, facing};
        const auto sum = [&](const uint slice, const float2 held) {
            const float angle = (float(slice) + jitter.x) / float(parameters.slices);
            const float2 axis(metal::cospi(angle), metal::sinpi(angle));
            return held + occluded_slice(positions, unproject, project, frame, axis, float2(parameters.radius, parameters.thickness), jitter.y, parameters.steps);
        };
        const float2 flux = metal::any(normal != 0.0F) ? fold(0U, parameters.slices, 1U, float2(0.0F), sum) : float2(0.0F);
        return metal::saturate(parameters.power * safe_div(flux.x, flux.y));
    };
    return center.w > 0.0F && parameters.radius > 0.0F && parameters.thickness > 0.0F && parameters.steps > 0U ? shade() : 0.0F;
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
    return ambient_occlusion(positions, normals, position, {style.x, style.y, style.z, uint(style.w), steps, seed}, unproject, project);
}

static inline auto filtered_occlusion(const metal::texture2d<float, metal::access::read> occlusion,
    const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 position,
    const float4 settings) -> float {
    const float4 center = positions.read(position);
    const int step = int(settings.z);
    const auto filtered = [&]() {
        const float original = occlusion.read(position).r;
        const float3 normal = unit(normals.read(position).xyz);
        const auto similar = [&](const float3 direction) { return settings.y > 0.0F ? metal::fast::powr(metal::saturate(metal::dot(direction, normal)), settings.y) : 1.0F; };
        const auto tap = [&](const int index) __attribute__((always_inline)) {
            const int2 delta(index % 3 - 1, index / 3 - 1);
            const int2 point = int2(position) + delta * step;
            const float4 neighbor = clamped(positions, point);
            const auto weighed = [&] {
                const float spread = gaussian_weight(metal::length_squared(neighbor.xyz - center.xyz), settings.x);
                const float weight = spread * similar(unit(clamped(normals, point).xyz)) * float((2 - metal::abs(delta.x)) * (2 - metal::abs(delta.y)));
                return float2(clamped(occlusion, point).r, 1.0F) * weight;
            };
            return neighbor.w > 0.0F && present(neighbor.xyz) ? weighed() : float2(0.0F);
        };
        const float2 middle = float2(original, 1.0F) * (4.0F * similar(normal));
        const auto sum = [&](const auto... index) { return (middle + ... + tap(index)); };
        const float2 result = sum(0, 1, 2, 3, 5, 6, 7, 8);
        return safe_div(result.x, result.y, original);
    };
    return center.w > 0.0F && present(center.xyz) ? (step != 0 ? filtered() : occlusion.read(position).r) : 0.0F;
}

// --- [SHADOWS]

template <typename Trace>
static inline auto sun_occlusion(const float3 position, const float3 normal, const float3 up, const float4 sun, const float2 random, const Trace trace) -> float {
    const float3 direction = cone_sample(basis(sun.xyz), metal::mix(sun.w, 1.0F, random.x), random.y);
    return metal::dot(direction, up) > 0.0F && metal::dot(direction, normal) > 0.0F ? trace(position, direction) : 1.0F;
}

template <typename Project, typename Read, typename Occlusion>
static inline auto trace_occlusion(const uint2 extent, const uint steps, const Project project, const Read read, const Occlusion occlusion) -> float {
    struct Hit {
        uint2 texel;
        float2 surface;
        float opacity;
    };

    const auto march = [&](const uint index, const Hit held) {
        const float4 point = project(index);
        const auto sample = [&] {
            const uint2 texel = uint2(point.xy);
            const float2 surface = metal::all(texel == held.texel) ? held.surface : read(point.xy);
            const float opacity = surface.y > 0.0F ? surface.y * occlusion(index, point.z, surface.x) : 0.0F;
            return Hit{texel, surface, metal::max(held.opacity, opacity)};
        };
        return point.w > 0.0F && inside_extent(point.xy, extent) ? sample() : held;
    };
    return fold(0U, steps, 1U, Hit{uint2(UINT_MAX), float2(0.0F), 0.0F}, march, [](const Hit held) { return held.opacity < 1.0F; }).opacity;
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
    const auto fraction = [&](const uint index) { return (float(index) + metal::saturate(jitter)) / float(steps); };
    const auto read = [&](const float2 at) {
        const float4 hit = positions.read(uint2(at));
        return hit.w > 0.0F && present(hit.xyz) ? float2(depth(hit.xyz), metal::saturate(hit.w)) : float2(0.0F);
    };
    const auto covered = [&](const uint index, const float projected, const float surface) {
        const float delta = projected - surface;
        const float within = metal::smoothstep(0.0F, 0.15F * thickness, delta) * (1.0F - metal::smoothstep(0.6F * thickness, thickness, delta));
        const float falloff = fade < 1.0F ? 1.0F - metal::smoothstep(fade, 1.0F, fraction(index)) : 1.0F;
        return within * falloff;
    };
    return thickness > 0.0F ? trace_occlusion(size, steps, [&](const uint index) { return project(start + travel * fraction(index)); }, read, covered) : 0.0F;
}

}

#endif
