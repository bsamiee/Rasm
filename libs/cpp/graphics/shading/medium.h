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
#include <metal_stdlib>

#include "color.h"
#include "fields.h"
#include "filter.h"
#include "geometry.h"
#include "hash.h"
#include "sampling.h"

namespace shading {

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
    const float3 slice_axis = unit(unprojected_axis - metal::dot(unprojected_axis, facing) * facing);
    const float radius_pixels = metal::max(1.0F, metal::fast::length(project(center + slice_axis * style.x) - pixel));
    const float normal_angle = metal::precise::atan2(metal::dot(normal, slice_axis), metal::dot(normal, facing));
    const uint hemisphere = metal::abs(normal_angle) < M_PI_F ? sectors(float2(normal_angle - M_PI_2_F, normal_angle + M_PI_2_F)) : 0U;
    const float stride = radius_pixels / float(steps);
    const float radius_squared = style.x * style.x;
    const auto march = [&](const auto& self, const uint index, const uint mask) -> uint {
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
            return inside_extent(point, size) ? blocked() : 0U;
        };
        return index < steps ? self(self, index + 1U, mask | sample(-1.0F) | sample(1.0F)) : mask;
    };
    const uint blocked = march(march, 0U, 0U);
    return float(metal::popcount(blocked & hemisphere)) / float(metal::max(1U, metal::popcount(hemisphere)));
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
    const auto shade = [&]() {
        const float3 normal = unit(normals.read(position).xyz);
        const float2 jitter = random_pixel(position, seed);
        const uint slices = uint(style.w);
        const float2 pixel = sample_position(position);
        const float3 middle = unproject(pixel, 0.5F);
        const float3 facing = unit(unproject(pixel, 0.0F) - middle);
        const auto sum = [&](const auto& self, const uint slice, const float held) -> float {
            const float angle = (float(slice) + jitter.x) / float(slices);
            const float2 axis = float2(metal::fast::cospi(angle), metal::fast::sinpi(angle));
            return slice < slices ? self(self, slice + 1U, held + occluded_slice(positions, unproject, project, pixel, center.xyz, normal, middle, facing, axis, style, jitter.y, steps)) : held;
        };
        return metal::saturate(sum(sum, 0U, 0.0F) * style.z / float(slices));
    };
    return center.w > 0.0F ? shade() : 0.0F;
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
        const auto tap = [&]() {
            const float fraction = (float(index) + jitter) / float(steps);
            const float4 projected = project(start + travel * fraction);
            const auto sample = [&]() {
                const float4 neighbor = positions.read(uint2(projected.xy));
                const float delta = projected.z - depth(neighbor.xyz);
                const float within = metal::smoothstep(0.0F, 0.15F * thickness, delta) * (1.0F - metal::smoothstep(0.6F * thickness, thickness, delta));
                return neighbor.w > 0.0F ? metal::max(held, within * (1.0F - metal::smoothstep(fade, 1.0F, fraction))) : held;
            };
            return projected.w > 0.0F && inside_extent(projected.xy, size) ? sample() : held;
        };
        return index <= steps && held < 0.999F ? self(self, index + 1U, tap()) : held;
    };
    return march(march, 1U, 0.0F);
}

template <typename Map, typename Signal>
static inline auto gain_encoded(const float4 standard, const float4 alternate, const Map map, const Signal signal) -> float4 {
    const auto exposure = [&](const float4 color, const float3 offset) {
        const float3 rgb = unpremultiply(color).rgb;
        return metal::log2(metal::max(signal(rgb) + offset, FLT_MIN));
    };
    const float3 log_gain = exposure(alternate, float3(map.alternate_offset)) - exposure(standard, float3(map.standard_offset));
    const float3 minimum = float3(map.minimum);
    const float3 maximum = float3(map.maximum);
    return float4(metal::powr(metal::saturate((log_gain - minimum) / metal::max(maximum - minimum, FLT_MIN)), float3(map.gamma)), 1.0F);
}

template <typename Map>
static inline auto gain_applied(const float4 standard, const float3 gain, const Map record) -> float4 {
    const float3 log_gain = metal::mix(float3(record.minimum), float3(record.maximum), metal::powr(metal::saturate(gain), 1.0F / float3(record.gamma)));
    const float3 offset = metal::mix(float3(record.standard_offset), float3(record.alternate_offset), record.weight);
    const float3 light = (unpremultiply(standard).rgb + float3(record.standard_offset)) * metal::exp2(record.weight * log_gain) - offset;
    return premultiply(float4(light, standard.a));
}

template <typename Leak>
static inline auto light_leak(const float2 uv, const float aspect, const Leak record) -> float {
    const float2 turn = bearing(record.angle);
    const float2 point = ((uv - 0.5F) * float2(aspect, 1.0F)) * rotation(turn);
    const float2 support = metal::abs(turn) * float2(aspect, 1.0F) * 0.5F;
    const float from_edge = (point.x + support.x + support.y) / metal::max(2.0F * (support.x + support.y), FLT_MIN);
    const auto lobe = [&](const uint index) {
        const float3 style = unit_draws(pcg(uint3(record.seed, index, 0U)));
        const float drift = 0.2F * metal::fast::sin(record.time * metal::mix(0.2F, 0.6F, style.z) + style.x * math_tau);
        const float2 delta(from_edge * metal::mix(3.0F, 9.0F, style.y), (point.y - (style.x - 0.5F) - drift) * metal::mix(0.8F, 3.0F, style.z));
        return metal::fast::exp(-metal::length_squared(delta)) * metal::mix(0.25F, 0.75F, style.x);
    };
    return metal::max(0.0F, lobe(0U) + lobe(1U) + lobe(2U)) * record.exposure;
}

template <typename Tap, typename Deband>
static inline auto deband(const Tap tap, const float2 position, const int2 pixel, const Deband record) -> float4 {
    const float4 center = tap(position);
    const float3 base = unpremultiply(center).rgb;
    const auto probe = [&](const uint index) {
        const float2 draw = unit_draws(int4(pixel, int(index), 0), 0U).xy;
        const float2 offset = metal::mix(0.5F, 1.0F, draw.y) * record.radius * bearing(0.5F * M_PI_F * (float(index) + draw.x));
        const float4 neighbor = tap(position + offset);
        const float3 light = unpremultiply(neighbor).rgb;
        const float3 difference = metal::abs(light - base);
        const bool compatible = metal::abs(neighbor.a - center.a) <= 1e-4F && metal::max3(difference.r, difference.g, difference.b) <= record.threshold;
        return float4(light, float(compatible));
    };
    const float4 sum = probe(0U) + probe(1U) + probe(2U) + probe(3U);
    const float3 averaged = record.radius > 0.0F && sum.w == 4.0F ? 0.25F * sum.rgb : base;
    const float grain = float(dither_8bit_offset(float2(pixel))) * record.dither;
    const float3 perturbed = metal::clamp(averaged + grain, metal::min(averaged, 0.0F), metal::max(averaged, 1.0F));
    return premultiply(float4(perturbed, center.a));
}

template <typename Tap, typename Protection, typename Perceptual, typename Antialias>
static inline auto edge_antialias(const Tap tap, const Protection protection, const Perceptual perceptual, const float2 point, const float pixel, const Antialias record) -> float4 {
    const auto signals = [&](const float4 color) __attribute__((always_inline)) {
        const float3 rgb = unpremultiply(color).rgb;
        return float2(perceptual(rgb) * color.a, color.a);
    };
    const float4 center = tap(point);
    const float2 middle = signals(center);
    const float2 x(pixel, 0.0F);
    const float2 y = x.yx;
    const float4 neighbors[4] = {tap(point - x), tap(point + x), tap(point - y), tap(point + y)};
    const metal::float2x4 around = metal::transpose(metal::float4x2(signals(neighbors[0]), signals(neighbors[1]), signals(neighbors[2]), signals(neighbors[3])));
    const float4 luminance = metal::abs(around[0] - middle.x);
    const float4 opacity = metal::abs(around[1] - middle.y);
    const auto peak = [](const float4 value) { return metal::max(metal::max(value.x, value.y), metal::max(value.z, value.w)); };
    const bool alpha = peak(opacity) > peak(luminance);
    const float4 contrast = alpha ? opacity : luminance;
    const float mid = alpha ? middle.y : middle.x;
    const auto level = [&](const float4 color) __attribute__((always_inline)) { return alpha ? color.a : signals(color).x; };
    const bool horizontal = metal::max(contrast.x, contrast.y) > metal::max(contrast.z, contrast.w);
    const float2 axis = horizontal ? x : y;
    const float2 pair = horizontal ? contrast.xy : contrast.zw;
    const bool before = pair.x > pair.y;
    const float2 across = before ? -axis : axis;
    const float2 along = axis.yx;
    const float normal_contrast = metal::max(pair.x, pair.y);
    const float exposed = normal_contrast > record.threshold ? 1.0F - metal::saturate(protection(point)) : 0.0F;
    const auto blend = [&] {
        const float4 neighbor = horizontal ? (before ? neighbors[0] : neighbors[1]) : (before ? neighbors[2] : neighbors[3]);
        const float other = level(neighbor);
        const float midpoint = 0.5F * (mid + other);
        const float polarity = metal::sign(mid - other);
        const auto trace = [&](const auto& self, const float2 direction, const uint step) __attribute__((always_inline)) -> float2 {
            const float2 sample = point + float(step) * direction;
            const float2 border(level(tap(sample)), level(tap(sample + across)));
            const bool end = (border.x - border.y) * polarity < 0.5F * normal_contrast;
            return end ? float2(float(step), float((border.x + border.y) * 0.5F - midpoint > 0.0F)) : step < record.search ? self(self, direction, step + 1U) : float2(float(step), -1.0F);
        };
        const float2 left = trace(trace, -along, 1U);
        const float2 right = trace(trace, along, 1U);
        const float2 nearest = left.x < right.x ? left : right;
        const float coverage = metal::saturate(0.5F - nearest.x / (left.x + right.x));
        const bool crosses = nearest.y >= 0.0F && (nearest.y > 0.0F) != (mid > midpoint);
        const float mask = metal::min(exposed, 1.0F - metal::saturate(protection(point + across)));
        return metal::mix(center, neighbor, coverage * float(crosses) * mask);
    };
    return exposed > 0.0F ? blend() : center;
}

}

#endif
