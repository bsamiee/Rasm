#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

#ifdef __METAL_VERSION__
#include "../../shading/fields.h"
#endif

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
[[gnu::always_inline]] static inline auto light_leak(const metal_scatter_parameters leaks, const float2 point, const float2 half_frame, const float pixel, const Read read, const Tint tint) -> float4 {
    constexpr float bloom_edge = 1.35F;
    constexpr float2 stretch_range(0.32F, 0.68F);
    constexpr float inset_scale = 0.7F;
    const auto reach = [=](const float size, const float, const Scatter_lattice) { return bloom_edge * size / metal::min(stretch_range.x, inset_scale); };
    const int largest = leaks.growth >= 0.0F ? int(leaks.levels) - 1 : scatter_start(leaks);
    const auto bound = [&] { return bloom_edge * metal::max(pixel, scatter_attribute_bound(leaks, scatter_lattice(leaks, largest)).x); };
    const float limit = leaks.levels > 0U && leaks.spacing > 0.0F && leaks.density.value > 0.0F ? bound() : 0.0F;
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
    const float3 burned = edge(float2(-1.0F, 0.0F)) + edge(float2(1.0F, 0.0F)) + edge(float2(0.0F, -1.0F)) + edge(float2(0.0F, 1.0F));
    const float peak = metal::max3(burned.r, burned.g, burned.b);
    return float4(burned, optical_coverage(0.55F * peak));
}

template <typename Color, typename Glow, typename Read>
[[gnu::always_inline]] static inline auto noise_light(const Noise_layer parameters, const float2 position, const float2 extent, const Color color, const Glow glow, const Read read) -> float4 {
    const uint field = seeded(parameters.seed);
    const metal::float3x2 affine = transform(parameters.frame);
    const float2 local = affine * float3(position, 1.0F);
    const bool burning = parameters.flame.y > 0.0F;
    const float rise = burning ? local.y / parameters.flame.y : 0.0F;
    const float height = metal::saturate(rise);
    const float spine = burning ? parameters.lean * local.y * (0.65F + 0.55F * metal::max(rise, 0.0F)) : 0.0F;
    const float2 point = burning ? float2(local.x - spine, local.y / (1.0F + 0.65F * metal::max(rise, 0.0F))) : local;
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
    const float footprint = parameters.warp == 0.0F && parameters.has_vortex_shape == 0U && !burning ? noise_footprint(affine) : 0.0F;
    const auto sample = [&](const float4 site) { return noise_sample(parameters.noise, site, branch(field, 0U), footprint).value; };
    const float noise = sample(at);
    const float level = (noise - 0.5F) * parameters.contrast + 0.5F;
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const auto shade = [&] {
        const float toward = sample(at + float4(float2(parameters.lighting), 0.0F, 0.0F));
        return metal::fast::exp2(parameters.shadow * (noise - toward));
    };
    const auto leak = [&] {
        const float2 frame = pixel * extent;
        const auto tint = [&](const float radius) { return premultiply(color(radius)).rgb; };
        const float4 burned = light_leak(parameters.leaks, (position + 0.5F) * pixel - frame / 2.0F, frame / 2.0F, pixel, varied_across(extent), tint);
        const float modulation = metal::saturate(0.35F + 0.65F * level);
        return float4(burned.rgb * modulation, burned.a * modulation);
    };
    const auto embers = [&]() -> float4 {
        constexpr float halo_edge = 3.1F;
        constexpr float2 stretch(1.15F, 0.72F);
        constexpr float tilt_variation = 0.25F;
        const float maximum_tilt = metal::abs(parameters.lean) + tilt_variation * 0.5F;
        const float2 inverse = 1.0F / stretch;
        const float reach_per_radius = halo_edge * metal::max(metal::length(float2(inverse.x, maximum_tilt * inverse.y)), inverse.y);
        const auto reach = [=](const float size, const float, const Scatter_lattice) { return size * reach_per_radius; };
        const float width = parameters.flame.x * (0.52F + 0.78F * metal::max(rise, 0.0F));
        const float column_fade = burning ? metal::smoothstep(-0.04F, 0.12F, rise) * (1.0F - metal::smoothstep(1.15F, 1.85F, rise)) : 1.0F;
        return scatter_fold(parameters.sparks, local, reach, pixel, read, float4(0.0F), [&](const float4 held, const Scattered spark, const float2 offset, const Scatter_lattice) {
            const float lean_tilt = parameters.lean + tilt_variation * (spark.draw.x - 0.5F);
            const float2 tilted = float2(offset.x - lean_tilt * offset.y, offset.y);
            const float2 stretched = tilted * stretch;
            const float dist = metal::fast::length(stretched);
            const float core = scatter_disc(spark, stretched, 0.40F, pixel);
            const float radial = dist / metal::max(spark.size, pixel);
            const float heart = core * (1.0F - metal::smoothstep(0.42F, 0.96F, radial));
            const float halo = metal::fast::exp(-1.7F * radial * radial) * (1.0F - metal::smoothstep(1.8F, halo_edge, radial));
            const float spine_at = burning ? parameters.lean * spark.site.y * (0.65F + 0.55F * metal::max(spark.site.y / parameters.flame.y, 0.0F)) : 0.0F;
            const float column = burning ? (1.0F - metal::smoothstep(0.22F * width, width, metal::abs(spark.site.x - spine_at))) * column_fade : 1.0F;
            const float weight = column * spark.share;
            const float temp = metal::saturate(0.18F + 0.76F * (1.0F - spark.age));
            const float3 tint = glow(color(temp));
            const float body_alpha = metal::saturate(core * 0.96F * weight);
            const float3 emitted = tint * ((3.4F * heart + 0.48F * halo) * spark.gain * weight);
            const float3 body = float3(0.018F, 0.014F, 0.011F) * body_alpha;
            return float4(held.rgb * (1.0F - body_alpha) + body + emitted, held.a + body_alpha * (1.0F - held.a));
        });
    };
    const auto fire = [&]() -> float4 {
        const float width = parameters.flame.x;
        const float coarse = noise_sample(parameters.noise, at * 0.42F, branch(field, 3U)).value - 0.5F;
        const float fine = noise_sample(parameters.noise, at * 2.15F, branch(field, 4U)).value - 0.5F;
        const float detail = noise_sample(parameters.noise, at * 3.8F, branch(field, 5U)).value - 0.5F;
        const float positive_rise = metal::max(rise, 0.0F);
        const float base_cap = metal::smoothstep(-0.10F, 0.05F, rise);
        const float taper = metal::mix(1.0F, 0.22F, height > 0.0F ? metal::fast::powr(height, 1.32F) : 0.0F);
        const float sway = parameters.flicker * (0.22F + 1.25F * positive_rise) * (0.65F * coarse + 0.35F * (noise - 0.5F));
        const float drift = metal::mix(point.x, at.x, 0.38F + 0.62F * height);
        const float across = (2.0F * (drift + 0.15F * width * fine * (0.3F + height)) / metal::max(width * taper, pixel)) + sway;
        const float radial = metal::saturate(1.0F - across * across);
        const float turbulence = (noise - 0.5F) * 0.85F + fine * 0.58F + coarse * 0.38F;
        const float billow = radial * (1.10F + (0.76F + 1.08F * height) * parameters.flicker * turbulence) - 0.94F * (height > 0.0F ? metal::fast::powr(height, 0.88F) : 0.0F);
        const float raw = base_cap * billow * (1.0F - metal::smoothstep(0.92F, 1.08F, rise));
        const float signal = metal::saturate(raw * (0.55F + 0.45F * parameters.contrast));
        const float4 ink = color(signal - (metal::any(float2(parameters.envelope_reciprocal) != 0.0F) ? rim() : 0.0F));
        const float bank = parameters.bank > 0.0F ? 1.0F - metal::smoothstep(0.0F, parameters.bank, local.y) : 1.0F;
        const float zone = bank * metal::saturate(ink.a);
        const float extinction = parameters.has_extinction != 0U ? parameters.extinction : 3.5F;
        const float flame_alpha = optical_coverage(extinction * metal::smoothstep(0.0F, 0.28F, zone));
        const float folds = metal::saturate(0.50F + 0.90F * (fine * 0.55F + detail * 0.45F) - 0.45F * metal::abs(coarse));
        const float inner_heart = radial * radial * (1.0F - metal::smoothstep(0.16F, 0.66F, height)) * metal::smoothstep(0.26F, 0.82F, folds);
        const float temp = metal::saturate(metal::mix(0.16F, 0.78F, zone > 0.0F ? metal::fast::powr(zone, 0.88F) : 0.0F) * (0.76F + 0.34F * folds) + 0.44F * inner_heart);
        const float3 flame_rgb = glow(float4(ink.rgb, temp)) * ((1.08F + 2.05F * temp * temp * temp) * metal::smoothstep(0.0F, 0.12F, zone));
        const float aspect = parameters.noise.scale_y / metal::max(parameters.noise.scale_x, 1e-4F);
        const float4 smoke_site = float4(point.x * 0.54F + 0.14F * width * coarse, point.y * 0.54F * aspect, 0.0F, 0.0F);
        const float smoke_n1 = sample(smoke_site);
        const float smoke_n2 = noise_sample(parameters.noise, smoke_site * 1.9F + float4(0.28F * (smoke_n1 - 0.5F), -0.22F * (smoke_n1 - 0.5F) * aspect, 0.0F, 0.0F), branch(field, 6U)).value;
        const float smoke_width = width * (0.72F + 0.52F * positive_rise);
        const float smoke_across = (2.0F * (point.x + 0.28F * width * (smoke_n1 - 0.5F)) / metal::max(smoke_width, pixel)) + 0.75F * sway;
        const float smoke_radial = metal::saturate(1.0F - smoke_across * smoke_across);
        const float smoke_plume = metal::smoothstep(0.14F, 0.46F, rise) * (1.0F - metal::smoothstep(0.92F, 1.72F, rise));
        const float smoke_billow = metal::smoothstep(0.34F, 0.82F, 0.52F * smoke_n1 + 0.30F * smoke_n2 + 0.24F * smoke_radial);
        const float soot_edge =
            metal::smoothstep(-0.22F, 0.05F, billow) * (1.0F - metal::smoothstep(0.08F, 0.34F, zone)) * metal::smoothstep(-0.02F, 0.16F, rise) * (1.0F - metal::smoothstep(0.94F, 1.16F, rise));
        const float smoke_density = bank * base_cap * metal::max(0.70F * soot_edge * (0.40F + 0.60F * smoke_n2), 0.76F * smoke_plume * smoke_radial * smoke_billow);
        const float smoke_alpha = optical_coverage((0.40F + 0.26F * extinction) * smoke_density);
        const float smoke_toward = parameters.shadow != 0.0F && smoke_alpha > 0.0F ? sample(smoke_site + float4(float2(parameters.lighting) * float2(0.54F, 0.54F * aspect), 0.0F, 0.0F)) : smoke_n1;
        const float smoke_shade = parameters.shadow != 0.0F && smoke_alpha > 0.0F ? metal::fast::exp2(parameters.shadow * 1.4F * (smoke_n1 - smoke_toward)) : 1.0F;
        const float under_lit = metal::fast::exp(-2.3F * metal::max(rise - 0.42F, 0.0F)) * smoke_radial * (0.55F + 0.45F * (1.0F - smoke_shade));
        const float3 smoke_albedo = float3(0.026F, 0.022F, 0.020F) * smoke_shade + glow(float4(1.0F, 1.0F, 1.0F, 0.32F)) * (0.42F * under_lit);
        const float3 smoke_rgb = smoke_albedo * smoke_alpha;
        const float2 glow_delta = float2((local.x - 0.5F * spine) / metal::max(0.75F * width, pixel), (local.y - 0.26F * parameters.flame.y) / metal::max(0.56F * parameters.flame.y, pixel));
        const float glow_r2 = metal::dot(glow_delta, glow_delta);
        const float glow_mask = metal::smoothstep(-0.35F, 0.04F, rise);
        const float halo = glow_mask * (0.24F * metal::fast::exp(-1.6F * glow_r2) + 0.08F * metal::fast::exp(-0.38F * glow_r2)) * (1.0F - 0.70F * flame_alpha);
        const float3 halo_rgb = glow(float4(1.0F, 1.0F, 1.0F, 0.42F)) * halo;
        const float3 lit_body = flame_rgb + smoke_rgb * (1.0F - 0.86F * flame_alpha) + halo_rgb;
        const float body_alpha = flame_alpha + smoke_alpha * (1.0F - flame_alpha);
        const float4 sparks = parameters.sparks.levels > 0U ? embers() : float4(0.0F);
        return float4(lit_body * (1.0F - sparks.a) + sparks.rgb, body_alpha + sparks.a * (1.0F - body_alpha));
    };
    const auto volume = [&] {
        const float4 ink = color(level - (metal::any(float2(parameters.envelope_reciprocal) != 0.0F) ? rim() : 0.0F));
        const float bank = parameters.bank > 0.0F ? 1.0F - metal::smoothstep(0.0F, parameters.bank, local.y) : 1.0F;
        const float density = bank * ink.a;
        const float opacity = parameters.has_extinction != 0U && density > 0.0F ? optical_coverage(parameters.extinction * density) : density;
        const float3 light = glow(ink) * (parameters.shadow != 0.0F && opacity > 0.0F ? shade() : 1.0F);
        const float4 sparks = parameters.sparks.levels > 0U ? embers() : float4(0.0F);
        return float4(light * opacity * (1.0F - sparks.a) + sparks.rgb, opacity + sparks.a * (1.0F - opacity));
    };
    return parameters.leaks.levels > 0U ? leak() : burning ? fire() : volume();
}
#endif
