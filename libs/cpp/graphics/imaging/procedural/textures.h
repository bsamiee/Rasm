#pragma once

#include "../../shading/fields.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Noise_layer {
    metal_noise_source_parameters noise;
    metal_noise_source_parameters warp_basis;
    metal_packed_float3x2 frame;
    metal_seed_parameters seed;
    uint32_t colors;
    float warp;
    uint32_t has_vortex_shape;
    int32_t arms;
    float twist;
    float radius;
    float tunnel;
    float turns;
    packed_float2 envelope_reciprocal;
    uint32_t has_extinction;
    float extinction;
    float contrast;
    packed_float2 flame;
    float lean;
    float flicker;
    packed_float2 lighting;
    float shadow;
    float bank;
    metal_packed_float3x2 within;
    metal_scatter_parameters sparks;
    metal_scatter_parameters leaks;
} Noise_layer;

static_assert(sizeof(Noise_layer) == 592U && alignof(Noise_layer) == 8U);
static_assert(__builtin_offsetof(Noise_layer, warp_basis) == 104U && __builtin_offsetof(Noise_layer, frame) == 208U);
static_assert(__builtin_offsetof(Noise_layer, colors) == 244U && __builtin_offsetof(Noise_layer, envelope_reciprocal) == 276U);
static_assert(__builtin_offsetof(Noise_layer, sparks) == 352U && __builtin_offsetof(Noise_layer, leaks) == 472U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read, typename Tint>
[[gnu::always_inline]] static inline auto light_leak(const metal_scatter_parameters leaks, const float2 point, const float2 half_frame, const float pixel, const Read read, const Tint tint) -> float3 {
    const auto reach = [](const float size, const float, const Scatter_lattice) { return size; };
    const float limit = metal::max(pixel, leaks.size.value * metal::fast::exp2(metal::max(leaks.growth, 0.0F) * float(leaks.levels)));
    const auto edge = [&](const float2 axis) __attribute__((always_inline)) {
        const float2 rim = axis * half_frame;
        const float distance = metal::dot(axis, rim - point);
        const float2 along = point + distance * axis;
        const auto paint = [&](const float3 sum, const Scattered spot, const float2 delta, const Scatter_lattice) __attribute__((always_inline)) {
            const float inset = metal::abs(metal::dot(delta, axis));
            const float stretch = 0.32F + 0.36F * spot.draw.z;
            const float2 offset = float2(wedge(axis, delta) * stretch, distance + 0.7F * inset);
            const float radius = metal::fast::length(offset) / spot.size;
            const float fade = 1.0F - metal::smoothstep(0.0F, 1.0F, radius);
            const float bloom = metal::fast::exp(-2.2F * radius) * (1.0F - metal::smoothstep(0.65F, 1.35F, radius));
            const float profile = 0.65F * fade * fade + 0.55F * bloom;
            return sum + tint(metal::saturate(0.85F * radius + 0.35F * (spot.draw.x - 0.5F))) * (profile * spot.gain * spot.share);
        };
        return distance < limit ? scatter_fold(leaks, along, reach, pixel, read, float3(0.0F), paint) : float3(0.0F);
    };
    return edge(float2(-1.0F, 0.0F)) + edge(float2(1.0F, 0.0F)) + edge(float2(0.0F, -1.0F)) + edge(float2(0.0F, 1.0F));
}

template <typename Color, typename Glow, typename Read>
[[gnu::always_inline]] static inline auto noise_light(const Noise_layer parameters, const float2 position, const float2 extent, const Color color, const Glow glow, const Read read) -> float4 {
    const uint field = seeded(parameters.seed);
    const float2 local = transform(parameters.frame) * float3(position, 1.0F);
    const bool burning = parameters.flame.y > 0.0F;
    const float height = burning ? metal::saturate(local.y / parameters.flame.y) : 0.0F;
    const float2 point = burning ? float2(local.x - parameters.lean * local.y, local.y / (1.0F + height)) : local;
    const auto vortex = [&]() -> float4 {
        const float radius = metal::fast::length(point);
        const float angular = radius > 0.0F ? period_product(metal::precise::atan2(point.y, point.x), float(parameters.arms) / math_tau) : 0.0F;
        const float twist = period_product(parameters.twist, 1.0F - radius / parameters.radius);
        const float turn = 2.0F * (angular + twist + parameters.turns);
        return float4(metal::min(radius, parameters.radius) * float3(metal::cospi(turn), metal::sinpi(turn), parameters.tunnel), 0.0F);
    };
    const auto warped = [&](const float4 at) -> float4 {
        const float2 drawn = [&](const auto... lane) { return float2(noise_sample(parameters.warp_basis, at, branch(field, lane)).value...); }(1U, 2U);
        return at + float4(2.0F * parameters.warp * (drawn - 0.5F), 0.0F, 0.0F);
    };
    const auto rim = [&]() -> float {
        const float edge = metal::max(1.0F - metal::fast::length(point * float2(parameters.envelope_reciprocal)), 0.0F);
        return 1.0F - edge * edge;
    };
    const float4 shaped = parameters.has_vortex_shape == 0U ? float4(point, 0.0F, 0.0F) : parameters.radius > 0.0F ? vortex() : float4(0.0F);
    const float4 at = parameters.warp == 0.0F ? shaped : warped(shaped);
    const auto sample = [&](const float4 site) { return noise_sample(parameters.noise, site, branch(field, 0U)).value; };
    const float noise = sample(at);
    const float level = (noise - 0.5F) * parameters.contrast + 0.5F;
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const auto leak = [&] {
        const float2 frame = pixel * extent;
        const auto tint = [&](const float radius) { return premultiply(color(radius)).rgb; };
        return light_leak(parameters.leaks, (position + 0.5F) * pixel - frame / 2.0F, frame / 2.0F, pixel, varied_across(extent), tint);
    };
    const auto heat = [&] {
        const float curl = noise_sample(parameters.noise, at * 0.5F, branch(field, 3U)).value - 0.5F;
        const float tongues = noise_sample(parameters.noise, at * 1.45F, branch(field, 4U)).value - 0.5F;
        const float taper = 1.0F - 0.62F * height * height;
        const float sway = parameters.flicker * (0.35F + 1.4F * height) * (curl + 0.35F * tongues);
        const float drift = metal::mix(point.x, at.x, height + parameters.flicker);
        const float across = 2.0F * drift / metal::max(parameters.flame.x * taper, pixel) + sway;
        const float fuel = metal::saturate(1.0F - across * across);
        const float billow = level - 0.5F + parameters.flicker * (tongues + curl);
        const float flame = fuel * (1.0F + billow * (0.65F + height)) - height;
        return local.y >= 0.0F ? metal::max(flame, 0.0F) * (1.0F - metal::smoothstep(1.0F - metal::max(pixel, metal::abs(parameters.flicker)), 1.0F, height)) : 0.0F;
    };
    const auto volume = [&] {
        const float signal = burning ? heat() : level;
        const float4 ink = color(signal - (metal::any(float2(parameters.envelope_reciprocal) != 0.0F) ? rim() : 0.0F));
        const float bank = parameters.bank > 0.0F ? 1.0F - metal::smoothstep(0.0F, parameters.bank, local.y) : 1.0F;
        const float density = bank * ink.a;
        const float opacity = parameters.has_extinction != 0U && density > 0.0F ? optical_coverage(parameters.extinction * density) : density;
        const auto shade = [&] {
            const float toward = sample(at + float4(float2(parameters.lighting), 0.0F, 0.0F));
            return metal::fast::exp2(parameters.shadow * (noise - toward));
        };
        const float3 light = glow(ink) * (parameters.shadow != 0.0F && opacity > 0.0F ? shade() : 1.0F);
        const auto embers = [&] {
            const auto reach = [](const float size, const float, const Scatter_lattice) { return size; };
            return scatter_fold(parameters.sparks, local, reach, pixel, read, float3(0.0F), [&](const float3 sum, const Scattered spark, const float2 offset, const Scatter_lattice) {
                const float scatter = scatter_disc(spark, offset, 1.0F, pixel) * spark.gain * spark.share;
                const float width = parameters.flame.x;
                const float column = burning ? (1.0F - metal::smoothstep(0.0F, width, metal::abs(spark.site.x - parameters.lean * spark.site.y))) * (1.0F - 0.45F * height) : 1.0F;
                return sum + scatter * column * glow(color(1.0F - spark.age));
            });
        };
        return float4(light * opacity + (parameters.sparks.levels > 0U ? embers() : float3(0.0F)), opacity);
    };
    return parameters.leaks.levels > 0U ? float4(leak() * metal::saturate(level), 0.0F) : volume();
}
#endif
