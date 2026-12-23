#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/fields.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Read, typename Tint>
[[gnu::always_inline]] static inline auto light_leak(const metal_scatter_parameters leaks, const float2 point, const float2 half_frame, const float pixel, const Read read, const Tint tint) -> float4 {
    constexpr float bloom_edge = 1.35F;
    constexpr float2 stretch_range(0.32F, 0.68F);
    constexpr float inset_scale = 0.7F;
    const auto reach = [=](const float size, const float, const Scatter_lattice) { return bloom_edge * size / metal::min(stretch_range.x, inset_scale); };
    const int first = scatter_start(leaks);
    const int last = scatter_end(leaks);
    const int largest = leaks.growth >= 0.0F ? last : first;
    const auto bound = [&] { return bloom_edge * metal::max(pixel, scatter_attribute_bound(leaks, scatter_lattice(leaks, largest)).x); };
    const float limit = first <= last ? bound() : 0.0F;
    const auto edge = [&](const float2 axis) __attribute__((always_inline)) {
        const float2 rim = axis * half_frame;
        const float distance = metal::dot(axis, rim - point);
        const float2 along = point + distance * axis;
        const auto paint = [&](const float3 sum, const Scattered spot, const float2 delta, const Scatter_lattice) __attribute__((always_inline)) {
            const float inset = metal::abs(metal::dot(delta, axis));
            const float stretch = metal::mix(stretch_range.x, stretch_range.y, spot.draw.z);
            const float2 offset = float2(wedge(axis, delta) * stretch, distance + inset_scale * inset);
            const float radius = metal::fast::length(offset) / spot.size;
            const float fade = 1.0F - metal::smoothstep(0.0F, 1.0F, radius);
            const float bloom = metal::fast::exp(-2.2F * radius) * (1.0F - metal::smoothstep(0.65F, bloom_edge, radius));
            const float profile = 0.65F * fade * fade + 0.55F * bloom;
            return sum + tint(metal::saturate(0.85F * radius + 0.35F * (spot.draw.x - 0.5F))) * (profile * spot.gain * spot.share);
        };
        return distance < limit ? scatter_fold(leaks, along, reach, pixel, read, float3(0.0F), paint) : float3(0.0F);
    };
    const auto pair = [&](const float2 axis) { return edge(axis) + edge(-axis); };
    const float3 burned = pair(float2(1.0F, 0.0F)) + pair(float2(0.0F, 1.0F));
    const float peak = metal::max3(burned.r, burned.g, burned.b);
    return float4(burned, optical_coverage(0.55F * peak));
}

template <typename Color, typename Glow, typename Read>
[[gnu::always_inline]] static inline auto noise_light(
    const Noise_layer parameters, const float2 position, const float2 extent, const Color color, const Glow glow, const Read read, const float pixel_width = -1.0F) -> float4 {
    const uint field = seeded(parameters.seed);
    const metal::float3x2 affine = transform(parameters.frame);
    const float2 local = affine * float3(position, 1.0F);
    const bool burning = parameters.flame.y > 0.0F;
    const bool spiraling = parameters.has_vortex_shape != 0U;
    const auto rise_at = [&](const float y) { return burning ? y / parameters.flame.y : 0.0F; };
    const auto spine_at = [&](const float y) { return burning ? parameters.lean * y * (0.65F + 0.55F * metal::max(rise_at(y), 0.0F)) : 0.0F; };
    const auto flowing = [&](const float2 point) { return burning ? float2(point.x - spine_at(point.y), point.y / (1.0F + 0.65F * metal::max(rise_at(point.y), 0.0F))) : point; };
    const float rise = rise_at(local.y);
    const float height = metal::saturate(rise);
    const float2 point = flowing(local);
    const auto shaped = [&](const float2 sample) {
        const auto vortex = [&] {
            const float radius = metal::length(sample);
            const float angular = radius > 0.0F ? period_product(metal::precise::atan2(sample.y, sample.x), float(parameters.arms) / math_tau) : 0.0F;
            const float twist = period_product(parameters.twist, 1.0F - radius / parameters.radius);
            const float turn = 2.0F * (angular + twist + parameters.turns);
            return float4(metal::min(radius, parameters.radius) * float3(metal::cospi(turn), metal::sinpi(turn), parameters.tunnel), 0.0F);
        };
        return spiraling ? parameters.radius > 0.0F ? vortex() : float4(0.0F) : float4(sample, 0.0F, 0.0F);
    };
    const auto footprint = [](const float4 dx, const float4 dy) {
        const float2 squared(metal::length_squared(dx), metal::length_squared(dy));
        return metal::sqrt(0.5F * (squared.x + squared.y + metal::length(float2(squared.x - squared.y, 2.0F * metal::dot(dx, dy)))));
    };
    const float screen_pixel = 1.0F / metal::min(extent.x, extent.y);
    const float texel = pixel_width >= 0.0F ? pixel_width : screen_pixel;
    const float frame_width = texel * noise_footprint(affine);
    const float4 center = shaped(point);
    const bool warped = parameters.warp != 0.0F;
    const bool mapped = texel > 0.0F && (burning || spiraling || warped);
    const auto step = [&](const float2 direction) { return mapped ? shaped(flowing(metal::fma(direction, float2(texel), local))) : center; };
    const float4 right = step(affine[0]);
    const float4 down = step(affine[1]);
    const float domain_width = mapped ? footprint(right - center, down - center) : frame_width;
    const auto warp = [&](const float4 site) {
        const auto displacement = [&] {
            const auto draw = [&](const uint lane) { return noise_sample(parameters.warp_basis, site, branch(field, lane), domain_width).value; };
            return float4(parameters.warp * (2.0F * float2(draw(1U), draw(2U)) - 1.0F), 0.0F, 0.0F);
        };
        return warped ? site + displacement() : site;
    };
    const float4 at = warp(center);
    const float width = mapped && warped ? footprint(warp(right) - at, warp(down) - at) : domain_width;
    const auto octave = [&](const float frequency, const uint lane) { return noise_sample(parameters.noise, frequency * at, branch(field, lane), frequency * width).value - 0.5F; };
    const auto sample = [&](const float4 site) { return noise_sample(parameters.noise, site, branch(field, 0U), width).value; };
    const float noise = sample(at);
    const float level = metal::fma(noise - 0.5F, parameters.contrast, 0.5F);
    const float pixel = frame_width > 0.0F ? frame_width : screen_pixel;
    const float2 envelope = float2(parameters.envelope_reciprocal);
    const float edge = metal::saturate(1.0F - metal::length(point * envelope));
    const float rim = 1.0F - edge * edge;
    const float bank = parameters.bank > 0.0F ? 1.0F - metal::smoothstep(0.0F, parameters.bank, local.y) : 1.0F;
    const auto shade = [&] {
        const float toward = sample(at + float4(float2(parameters.lighting), 0.0F, 0.0F));
        return metal::fast::exp2(parameters.shadow * (noise - toward));
    };
    const auto leak = [&] {
        const float2 frame = screen_pixel * extent;
        const auto tint = [&](const float radius) { return premultiply(color(radius)).rgb; };
        const float4 burned = light_leak(parameters.leaks, (position + 0.5F) * screen_pixel - frame / 2.0F, frame / 2.0F, screen_pixel, varied_across(extent), tint);
        return burned * metal::saturate(metal::fma(0.65F, level, 0.35F));
    };
    const auto embers = [&]() -> float4 {
        constexpr float halo_edge = 3.1F;
        constexpr float2 stretch(1.15F, 0.72F);
        constexpr float tilt_variation = 0.25F;
        const float maximum_tilt = metal::abs(parameters.lean) + tilt_variation * 0.5F;
        const float2 inverse = 1.0F / stretch;
        const float reach_per_radius = halo_edge * metal::max(metal::length(float2(inverse.x, maximum_tilt * inverse.y)), inverse.y);
        const auto reach = [=](const float size, const float, const Scatter_lattice) { return size * reach_per_radius; };
        const auto plume = [&](const float2 site) {
            const float altitude = rise_at(site.y);
            const float spread = parameters.flame.x * (0.52F + 0.78F * metal::max(altitude, 0.0F));
            const float fade = metal::smoothstep(-0.04F, 0.12F, altitude) * (1.0F - metal::smoothstep(1.15F, 1.85F, altitude));
            return (1.0F - metal::smoothstep(0.22F * spread, spread, metal::abs(site.x - spine_at(site.y)))) * fade;
        };
        return scatter_fold(parameters.sparks, local, reach, pixel, read, float4(0.0F), [&](const float4 held, const Scattered spark, const float2 offset, const Scatter_lattice) {
            const float lean_tilt = parameters.lean + tilt_variation * (spark.draw.x - 0.5F);
            const float2 tilted = float2(offset.x - lean_tilt * offset.y, offset.y);
            const float2 stretched = tilted * stretch;
            const float dist = metal::fast::length(stretched);
            const float core = scatter_disc(spark, stretched, 0.40F, pixel);
            const float radial = dist / metal::max(spark.size, pixel);
            const float heart = core * (1.0F - metal::smoothstep(0.42F, 0.96F, radial));
            const float halo = metal::fast::exp(-1.7F * radial * radial) * (1.0F - metal::smoothstep(1.8F, halo_edge, radial));
            const float weight = spark.share * (burning ? plume(spark.site) : 1.0F);
            const float temp = metal::saturate(0.18F + 0.76F * (1.0F - spark.age));
            const float3 tint = glow(color(temp));
            const float body_alpha = metal::saturate(core * 0.96F * weight);
            const float3 emitted = tint * ((3.4F * heart + 0.48F * halo) * spark.gain * weight);
            const float3 body = float3(0.018F, 0.014F, 0.011F) * body_alpha;
            return metal::fma(held, float4(1.0F - body_alpha), float4(body + emitted, body_alpha));
        });
    };
    const auto fire = [&]() -> float4 {
        const float flame_width = parameters.flame.x;
        const float coarse = octave(0.42F, 3U);
        const float fine = octave(2.15F, 4U);
        const float detail = octave(3.8F, 5U);
        const float positive_rise = metal::max(rise, 0.0F);
        const float base_cap = metal::smoothstep(-0.10F, 0.05F, rise);
        const float taper = metal::mix(1.0F, 0.22F, height > 0.0F ? metal::fast::powr(height, 1.32F) : 0.0F);
        const float sway = parameters.flicker * (0.22F + 1.25F * positive_rise) * (0.65F * coarse + 0.35F * (noise - 0.5F));
        const float drift = metal::mix(point.x, at.x, 0.38F + 0.62F * height);
        const float across = (2.0F * (drift + 0.15F * flame_width * fine * (0.3F + height)) / metal::max(flame_width * taper, pixel)) + sway;
        const float radial = metal::saturate(1.0F - across * across);
        const float turbulence = (noise - 0.5F) * 0.85F + fine * 0.58F + coarse * 0.38F;
        const float billow = radial * (1.10F + (0.76F + 1.08F * height) * parameters.flicker * turbulence) - 0.94F * (height > 0.0F ? metal::fast::powr(height, 0.88F) : 0.0F);
        const float raw = base_cap * billow * (1.0F - metal::smoothstep(0.92F, 1.08F, rise));
        const float signal = metal::saturate(raw * (0.55F + 0.45F * parameters.contrast));
        const float4 ink = color(signal - rim);
        const float zone = bank * metal::saturate(ink.a);
        const float extinction = parameters.has_extinction != 0U ? parameters.extinction : 3.5F;
        const float flame_alpha = optical_coverage(extinction * metal::smoothstep(0.0F, 0.28F, zone));
        const float folds = metal::saturate(0.50F + 0.90F * (fine * 0.55F + detail * 0.45F) - 0.45F * metal::abs(coarse));
        const float inner_heart = radial * radial * (1.0F - metal::smoothstep(0.16F, 0.66F, height)) * metal::smoothstep(0.26F, 0.82F, folds);
        const float temp = metal::saturate(metal::mix(0.16F, 0.78F, zone > 0.0F ? metal::fast::powr(zone, 0.88F) : 0.0F) * (0.76F + 0.34F * folds) + 0.44F * inner_heart);
        const float3 flame_rgb = glow(float4(ink.rgb, temp)) * ((1.08F + 2.05F * temp * temp * temp) * metal::smoothstep(0.0F, 0.12F, zone));
        const float aspect = safe_div(parameters.noise.scale_y, parameters.noise.scale_x, 1.0F);
        const float2 smoke_scale = 0.54F * float2(1.0F, aspect);
        const float smoke_span = frame_width * metal::max(smoke_scale.x, smoke_scale.y);
        const float4 smoke_site = float4(point * smoke_scale + float2(0.14F * flame_width * coarse, 0.0F), 0.0F, 0.0F);
        const auto smoke = [&](const float4 site, const float span, const uint lane) { return noise_sample(parameters.noise, site, branch(field, lane), span).value; };
        const float smoke_n1 = smoke(smoke_site, smoke_span, 0U);
        const float4 folded = 1.9F * smoke_site + (smoke_n1 - 0.5F) * float4(0.28F, -0.22F * aspect, 0.0F, 0.0F);
        const float smoke_n2 = smoke(folded, 1.9F * smoke_span, 6U);
        const float smoke_width = flame_width * (0.72F + 0.52F * positive_rise);
        const float smoke_across = (2.0F * (point.x + 0.28F * flame_width * (smoke_n1 - 0.5F)) / metal::max(smoke_width, pixel)) + 0.75F * sway;
        const float smoke_radial = metal::saturate(1.0F - smoke_across * smoke_across);
        const float smoke_plume = metal::smoothstep(0.14F, 0.46F, rise) * (1.0F - metal::smoothstep(0.92F, 1.72F, rise));
        const float smoke_billow = metal::smoothstep(0.34F, 0.82F, 0.52F * smoke_n1 + 0.30F * smoke_n2 + 0.24F * smoke_radial);
        const float soot_edge =
            metal::smoothstep(-0.22F, 0.05F, billow) * (1.0F - metal::smoothstep(0.08F, 0.34F, zone)) * metal::smoothstep(-0.02F, 0.16F, rise) * (1.0F - metal::smoothstep(0.94F, 1.16F, rise));
        const float smoke_density = bank * base_cap * metal::max(0.70F * soot_edge * (0.40F + 0.60F * smoke_n2), 0.76F * smoke_plume * smoke_radial * smoke_billow);
        const float smoke_alpha = optical_coverage((0.40F + 0.26F * extinction) * smoke_density);
        const auto smoke_shadow = [&] {
            const float toward = smoke(smoke_site + float4(float2(parameters.lighting) * smoke_scale, 0.0F, 0.0F), smoke_span, 0U);
            return metal::fast::exp2(parameters.shadow * 1.4F * (smoke_n1 - toward));
        };
        const float smoke_shade = parameters.shadow != 0.0F && smoke_alpha > 0.0F ? smoke_shadow() : 1.0F;
        const float under_lit = metal::fast::exp(-2.3F * metal::max(rise - 0.42F, 0.0F)) * smoke_radial * (1.0F - 0.45F * metal::saturate(smoke_shade));
        const float3 smoke_albedo = float3(0.026F, 0.022F, 0.020F) * smoke_shade + glow(float4(1.0F, 1.0F, 1.0F, 0.32F)) * (0.42F * under_lit);
        const float2 glow_delta = (local - float2(0.5F * spine_at(local.y), 0.26F * parameters.flame.y)) / metal::max(float2(0.75F * flame_width, 0.56F * parameters.flame.y), pixel);
        const float glow_r2 = metal::dot(glow_delta, glow_delta);
        const float glow_mask = metal::smoothstep(-0.35F, 0.04F, rise);
        const float halo = glow_mask * (0.24F * metal::fast::exp(-1.6F * glow_r2) + 0.08F * metal::fast::exp(-0.38F * glow_r2)) * (1.0F - 0.70F * flame_alpha);
        return metal::fma(premultiply(float4(smoke_albedo, smoke_alpha)), float4(1.0F - flame_alpha), float4(flame_rgb + glow(float4(1.0F, 1.0F, 1.0F, 0.42F)) * halo, flame_alpha));
    };
    const auto volume = [&] {
        const float4 ink = color(level - rim);
        const float density = bank * ink.a;
        const float opacity = parameters.has_extinction != 0U && density > 0.0F ? optical_coverage(parameters.extinction * density) : density;
        const float3 light = glow(ink) * (parameters.shadow != 0.0F && opacity > 0.0F ? shade() : 1.0F);
        return premultiply(float4(light, opacity));
    };
    const bool leaking = parameters.leaks.levels > 0U;
    const float4 body = burning ? fire() : leaking ? float4(0.0F) : volume();
    const float4 sparks = parameters.sparks.levels > 0U ? embers() : float4(0.0F);
    const float4 lit = metal::fma(body, float4(1.0F - sparks.a), sparks);
    const float4 exposure = leaking ? leak() : float4(0.0F);
    return float4(lit.rgb + exposure.rgb, metal::fma(1.0F - lit.a, exposure.a, lit.a));
}
#endif
