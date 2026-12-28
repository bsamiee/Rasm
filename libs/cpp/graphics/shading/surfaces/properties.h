#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_surface_properties {
    simd_float4 base;
    simd_float4 conductor;
    packed_float3 edge;
    float diffuse_roughness;
    simd_float4 specular;
    float roughness;
    float ior;
    simd_float2 anisotropy;
    float haze;
    float haze_spread;
    float retroreflection;
    float opacity;
    simd_float4 transmission;
    simd_float4 scattering;
    float transmission_depth;
    float dispersion;
    float thickness;
    float thin_wall;
    simd_float4 subsurface;
    simd_float4 subsurface_radius;
    simd_float4 coat;
    float coat_roughness;
    float coat_ior;
    simd_float2 coat_anisotropy;
    float coat_darkening;
    float coat_thickness;
    float fuzz_roughness;
    float film_weight;
    simd_float4 fuzz;
    float film_thickness;
    float film_ior;
    float conductor_weight;
    float haze_crossing;
    simd_float4 emission;
} metal_surface_properties;

static_assert(sizeof(metal_surface_properties) == 272U && alignof(metal_surface_properties) == 16U);
static_assert(__builtin_offsetof(metal_surface_properties, anisotropy) == 72U && __builtin_offsetof(metal_surface_properties, transmission) == 96U);
static_assert(__builtin_offsetof(metal_surface_properties, coat) == 176U && __builtin_offsetof(metal_surface_properties, emission) == 256U);

// --- [PRESETS] -------------------------------------------------------------------------

PRESET metal_surface_properties metal_surface_properties_dielectric = {
    .base = {1.0F, 1.0F, 1.0F, 1.0F},
    .conductor = {1.0F, 1.0F, 1.0F, 0.0F},
    .edge = {1.0F, 1.0F, 1.0F},
    .specular = {1.0F, 1.0F, 1.0F, 1.0F},
    .roughness = 0.3F,
    .ior = 1.5F,
    .opacity = 1.0F,
    .transmission = {1.0F, 1.0F, 1.0F, 0.0F},
    .subsurface = {1.0F, 1.0F, 1.0F, 0.0F},
    .subsurface_radius = {0.001F, 0.0005F, 0.00025F, 0.0F},
    .coat = {1.0F, 1.0F, 1.0F, 0.0F},
    .coat_ior = 1.6F,
    .coat_darkening = 1.0F,
    .fuzz_roughness = 0.5F,
    .fuzz = {1.0F, 1.0F, 1.0F, 0.0F},
    .film_ior = 1.4F,
    .conductor_weight = 1.0F,
    .emission = {1.0F, 1.0F, 1.0F, 0.0F},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

constexpr constant float least_lobe_distance = 0x1p-16F;

static inline auto surface_color(const float4 base, const float4 conductor, const float weight) -> float3 { return metal::mix(base.rgb * base.a, conductor.rgb * weight, conductor.a); }

static inline auto surface_color(const thread metal_surface_properties& surface) -> float3 { return surface_color(surface.base, surface.conductor, surface.conductor_weight); }

static inline auto normal_reflectance(const float index) -> float {
    const float amplitude = (index - 1.0F) / (index + 1.0F);
    return amplitude * amplitude;
}

static inline auto slope_moment(const float anisotropy, const float angle) -> float2 {
    const float narrowing = (1.0F - anisotropy) * (1.0F - anisotropy);
    return (1.0F - narrowing) / (1.0F + narrowing) * bearing(2.0F * angle);
}

static inline auto dielectric_surface(const float3 color = metal_surface_properties_dielectric.base.rgb, const float roughness = metal_surface_properties_dielectric.roughness)
    -> metal_surface_properties {
    return with<&metal_surface_properties::base, &metal_surface_properties::roughness>(metal_surface_properties_dielectric, float4(color, metal_surface_properties_dielectric.base.a), roughness);
}

struct Mixture {
    float2 weights;

    static auto of(const float share, const float2 carried) -> Mixture {
        const float2 split(1.0F - share, share);
        const float2 received = split * carried;
        const bool earlier = received.x < received.y;
        const float lesser = safe_div(metal::min(received.x, received.y), received.x + received.y, earlier ? split.x : split.y);
        const float2 shares(lesser, 1.0F - lesser);
        return {earlier ? shares : shares.yx};
    }

    template <typename T>
    auto mean(const T first, const T second) const -> T {
        return weights.x * first + weights.y * second;
    }
};

struct Highlight {
    float share;
    float roughness;
    float2 moment;
};

[[gnu::always_inline]] static inline auto phase_mixed(const metal_surface_properties first, const metal_surface_properties second, const float share) -> metal_surface_properties {
    const auto blended = [&]() -> metal_surface_properties {
        const auto shares = [&](const auto light) { return Mixture::of(share, {first.opacity * light(first), second.opacity * light(second)}).weights; };
        const auto mean = [](const float2 by, const auto a, const auto b) { return by.x * a + by.y * b; };
        const auto tint = [&](const float2 weighed, const float2 reached, const float4 a, const float4 b) { return float4(mean(weighed, a.rgb, b.rgb), mean(reached, a.a, b.a)); };
        const auto fourth = [](const auto value) { return value * value * (value * value); };
        const auto dielectric = [](const thread metal_surface_properties& at) { return 1.0F - at.conductor.a; };
        const auto metallic = [](const thread metal_surface_properties& at) { return at.conductor.a; };
        const auto opaque = [&](const thread metal_surface_properties& at) { return dielectric(at) * (1.0F - at.transmission.a); };
        const auto reflected = [&](const thread metal_surface_properties& at) {
            return metal::mix(at.specular.a * normal_reflectance(at.ior), at.conductor_weight * metal::dot(at.conductor.rgb, float3(1.0F / 3.0F)), at.conductor.a);
        };

        const float2 seen = shares([](const thread metal_surface_properties&) { return 1.0F; });
        const float2 insulating = shares(dielectric);
        const float2 based = shares([&](const thread metal_surface_properties& at) { return dielectric(at) * at.base.a; });
        const float2 fuzzed = shares([](const thread metal_surface_properties& at) { return at.fuzz.a; });
        const float2 emitted = shares([](const thread metal_surface_properties& at) { return at.emission.a; });
        const float2 interface = shares([&](const thread metal_surface_properties& at) { return dielectric(at) * at.specular.a; });
        const float2 diffuse = shares([&](const thread metal_surface_properties& at) { return opaque(at) * at.base.a * (1.0F - at.subsurface.a); });
        const float2 clear = shares([&](const thread metal_surface_properties& at) { return dielectric(at) * at.transmission.a; });
        const float2 diffusing = shares([&](const thread metal_surface_properties& at) { return opaque(at) * at.subsurface.a; });
        const float2 coated = shares([](const thread metal_surface_properties& at) { return at.coat.a; });
        const float2 filmed = shares([](const thread metal_surface_properties& at) { return at.film_weight; });
        const float2 conducting = shares([&](const thread metal_surface_properties& at) { return metallic(at) * at.conductor_weight; });
        const float2 mirrored = shares(reflected);

        const auto broadened = [](const thread metal_surface_properties& at) { return metal::mix(at.roughness, 1.0F, at.haze_spread); };
        const auto crossed = [](const thread metal_surface_properties& at) { return (1.0F - 2.0F * at.haze_crossing) * at.anisotropy; };
        const float2 haze(first.haze, second.haze);
        const float4 lobes(mirrored * (1.0F - haze), mirrored * haze);
        const float4 widths(first.roughness, second.roughness, broadened(first), broadened(second));
        const metal::float2x4 moments = metal::transpose(metal::float4x2(first.anisotropy, second.anisotropy, crossed(first), crossed(second)));
        const metal::float3x4 shapes(widths, widths * moments[0], widths * moments[1]);
        const float3 center = lobes * shapes;
        const metal::float3x4 offsets(shapes[0] - center.x, shapes[1] - center.y, shapes[2] - center.z);
        const float4 distances = lobes * (offsets[0] * offsets[0] + offsets[1] * offsets[1] + offsets[2] * offsets[2]);
        const float2 farther = metal::max(distances.xy, distances.zw);
        const uint side = farther.x >= farther.y ? 0U : 1U;
        const uint outlier = distances[side] >= distances[side + 2U] ? side : side + 2U;
        const bool4 beyond = offsets * float3(offsets[0][outlier], offsets[1][outlier], offsets[2][outlier]) > least_lobe_distance;
        const bool4 joined = beyond == bool4(beyond.x);
        const auto gathered = [&](const float4 by) -> Highlight {
            const float held = metal::dot(by, float4(1.0F));
            const float3 variance = (by * fourth(widths)) * metal::float3x4(float4(1.0F), moments[0], moments[1]);
            return {held, metal::sqrt(metal::sqrt(safe_div(variance.x, held))), safe_div(variance.yz, float2(variance.x))};
        };
        const Highlight leading = gathered(metal::select(float4(0.0F), lobes, joined));
        const Highlight following = gathered(metal::select(lobes, float4(0.0F), joined));
        const bool narrower = following.share > 0.0F && (leading.share <= 0.0F || leading.roughness - following.roughness > least_lobe_distance);
        const Highlight core = narrower ? following : leading;
        const Highlight broad = narrower ? leading : following;
        const bool paired = broad.share > 0.0F;
        const float along = safe_div(metal::dot(broad.moment, core.moment), metal::length_squared(core.moment), 1.0F);
        const float2 coat_turned = coated * fourth(float2(first.coat_roughness, second.coat_roughness));

        const float depth = mean(clear, first.transmission_depth, second.transmission_depth);
        const auto extinction = [](const thread metal_surface_properties& at) { return -metal::log(metal::max(at.transmission.rgb, FLT_MIN)) / at.transmission_depth; };
        const bool absorbing = metal::min(first.transmission_depth, second.transmission_depth) > 0.0F;
        const float3 cleared = absorbing ? metal::exp(-depth * mean(clear, extinction(first), extinction(second))) : mean(clear, first.transmission.rgb, second.transmission.rgb);
        const auto facing = [](const thread metal_surface_properties& at) { return metal::copysign(normal_reflectance(at.ior), at.ior - 1.0F); };
        const float turned = mean(interface, facing(first), facing(second));
        const float amplitude = metal::copysign(metal::sqrt(metal::abs(turned)), turned);

        return {
            .base = tint(based, insulating, first.base, second.base),
            .conductor = float4(mean(conducting, first.conductor.rgb, second.conductor.rgb), mean(seen, first.conductor.a, second.conductor.a)),
            .edge = mean(conducting, float3(first.edge), float3(second.edge)),
            .diffuse_roughness = mean(diffuse, first.diffuse_roughness, second.diffuse_roughness),
            .specular = tint(interface, insulating, first.specular, second.specular),
            .roughness = core.roughness,
            .ior = (1.0F + amplitude) / (1.0F - amplitude),
            .anisotropy = core.moment,
            .haze = broad.share,
            .haze_spread = paired ? metal::saturate(safe_div(broad.roughness - core.roughness, 1.0F - core.roughness)) : 0.0F,
            .retroreflection = mean(mirrored, first.retroreflection, second.retroreflection),
            .opacity = metal::mix(first.opacity, second.opacity, share),
            .transmission = float4(cleared, mean(insulating, first.transmission.a, second.transmission.a)),
            .scattering = mean(clear, first.scattering, second.scattering),
            .transmission_depth = depth,
            .dispersion = mean(clear, first.dispersion, second.dispersion),
            .thickness = mean(seen, first.thickness, second.thickness),
            .thin_wall = mean(seen, first.thin_wall, second.thin_wall),
            .subsurface = tint(diffusing, shares(opaque), first.subsurface, second.subsurface),
            .subsurface_radius = mean(diffusing, first.subsurface_radius, second.subsurface_radius),
            .coat = tint(coated, seen, first.coat, second.coat),
            .coat_roughness = metal::sqrt(metal::sqrt(coat_turned.x + coat_turned.y)),
            .coat_ior = mean(coated, first.coat_ior, second.coat_ior),
            .coat_anisotropy = safe_div(mean(coat_turned, first.coat_anisotropy, second.coat_anisotropy), float2(coat_turned.x + coat_turned.y)),
            .coat_darkening = mean(coated, first.coat_darkening, second.coat_darkening),
            .coat_thickness = mean(coated, first.coat_thickness, second.coat_thickness),
            .fuzz_roughness = mean(fuzzed, first.fuzz_roughness, second.fuzz_roughness),
            .film_weight = mean(seen, first.film_weight, second.film_weight),
            .fuzz = tint(fuzzed, seen, first.fuzz, second.fuzz),
            .film_thickness = mean(filmed, first.film_thickness, second.film_thickness),
            .film_ior = mean(filmed, first.film_ior, second.film_ior),
            .conductor_weight = mean(shares(metallic), first.conductor_weight, second.conductor_weight),
            .haze_crossing = paired ? metal::saturate(0.5F - 0.5F * along) : 0.0F,
            .emission = tint(emitted, seen, first.emission, second.emission),
        };
    };
    return share <= 0.0F ? first : share >= 1.0F ? second : blended();
}

#endif
