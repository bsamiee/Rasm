#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/optics.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_pigment {
    packed_float3 color COLOR("Color of an opaque film of this substance alone, linear Rec.709");
    float scattering PARAMETER(parameter_unit_per_meter, 0.0F, 2.0e+6F, "Light turned back per meter of the undiluted substance") USUAL(5.0e+3F, 1.5e+6F);
} metal_pigment;

typedef struct metal_colorant {
    metal_pigment pigment;
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Volume of the substance in a volume of dry film");
} metal_colorant;

static_assert(sizeof(metal_pigment) == 16U && sizeof(metal_colorant) == 20U && alignof(metal_colorant) == 4U);

#ifdef __METAL_VERSION__

struct Band_spectrum {
    float4 shorter;
    float4 longer;

    Band_spectrum(const float level = 0.0F)
        : shorter(level), longer(level) {}

    Band_spectrum(const float4 first, const float4 second)
        : shorter(first), longer(second) {}

    static auto reflecting(const float3 color) -> Band_spectrum;

    template <typename Response>
    static auto sampled(const Response response) -> Band_spectrum {
        return {response(Wavelengths{.length = float4(0.430F, 0.455F, 0.485F, 0.515F)}), response(Wavelengths{.length = float4(0.545F, 0.575F, 0.605F, 0.640F)})};
    }

    auto color(const Band_spectrum light = 1.0F) const -> float3;

    auto emerging(const float index) const -> Band_spectrum;

    template <typename Curve>
    auto mapped(const Curve curve) const -> Band_spectrum {
        return {curve(shorter), curve(longer)};
    }

    template <typename Curve>
    auto mapped(const Band_spectrum other, const Curve curve) const -> Band_spectrum {
        return {curve(shorter, other.shorter), curve(longer, other.longer)};
    }

    friend auto operator+(const Band_spectrum a, const Band_spectrum b) -> Band_spectrum { return {a.shorter + b.shorter, a.longer + b.longer}; }

    friend auto operator*(const Band_spectrum a, const float amount) -> Band_spectrum { return {a.shorter * amount, a.longer * amount}; }
};

struct Pigment {
    Band_spectrum absorption;
    Band_spectrum scattering;

    static auto from(const metal_colorant colorant, const float binder) -> Pigment;

    auto over(const Band_spectrum ground) const -> Band_spectrum;

    auto opaque() const -> Band_spectrum;

    auto direct() const -> Band_spectrum;

    auto hiding() const -> float;

    friend auto operator+(const Pigment a, const Pigment b) -> Pigment { return {a.absorption + b.absorption, a.scattering + b.scattering}; }

    friend auto operator*(const Pigment a, const float amount) -> Pigment { return {a.absorption * amount, a.scattering * amount}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BANDS]

inline auto Band_spectrum::reflecting(const float3 color) -> Band_spectrum {
    constexpr metal::float3x4 shorter(float4(0.02075F, 0.024677F, 0.0F, 0.0F), float4(0.0F, 0.0F, 0.330869F, 0.980899F), float4(0.97925F, 0.975323F, 0.669131F, 0.019101F));
    constexpr metal::float3x4 longer(float4(0.0F, 0.070863F, 0.865028F, 1.0F), float4(1.0F, 0.878856F, 0.132101F, 0.0F), float4(0.0F, 0.050281F, 0.002871F, 0.0F));
    return {shorter * color, longer * color};
}

inline auto Band_spectrum::color(const Band_spectrum light) const -> float3 {
    constexpr metal::float4x3 blue(
        float3(0.041344F, -0.03828F, 0.290212F), float3(0.02459F, -0.043047F, 0.580764F), float3(-0.117598F, 0.090849F, 0.225916F), float3(-0.251463F, 0.325657F, 0.006806F));
    constexpr metal::float4x3 red(
        float3(-0.096711F, 0.430726F, -0.046617F), float3(0.343593F, 0.246425F, -0.037313F), float3(0.60796F, 0.024263F, -0.01525F), float3(0.448285F, -0.036594F, -0.004517F));
    const float3 received = blue * (shorter * light.shorter) + red * (longer * light.longer);
    const float3 white = blue * light.shorter + red * light.longer;
    return metal::saturate(safe_div(received, white));
}

// --- [INTERFACE]

inline auto Band_spectrum::emerging(const float index) const -> Band_spectrum {
    const float returned = mean_dielectric_fresnel(1.0F / index);
    return mapped([&](const float4 within) { return (1.0F - returned) * within / (1.0F - returned * within); });
}

template <typename T>
static inline auto beneath(const T seen, const float index) -> T {
    const float returned = mean_dielectric_fresnel(1.0F / index);
    return seen / (1.0F - returned + returned * seen);
}

// --- [TWO_FLUX]

template <typename T>
static inline auto absorption_ratio(const T reflectance) -> T {
    const T bounded = metal::clamp(reflectance, 1.0e-3F, 1.0F);
    return (1.0F - bounded) * (1.0F - bounded) / (2.0F * bounded);
}

template <typename T>
static inline auto deep_reflectance(const T absorption, const T scattering) -> T {
    return safe_div(scattering, absorption + scattering + metal::sqrt(absorption * (absorption + 2.0F * scattering)));
}

template <typename T>
static inline auto layer_reflectance(const T absorption, const T scattering, const T ground) -> T {
    const T extinction = absorption + scattering;
    const T depth = metal::sqrt(absorption * (absorption + 2.0F * scattering));
    const T crossing = metal::exp(-2.0F * depth);
    const T decay = metal::max(depth * (1.0F + crossing) / metal::max(1.0F - crossing, T(FLT_MIN)), 1.0F);
    return (scattering + ground * (decay - extinction)) / (extinction + decay - scattering * ground);
}

inline auto Pigment::from(const metal_colorant colorant, const float binder) -> Pigment {
    const Band_spectrum body =
        Band_spectrum::reflecting(float3(colorant.pigment.color)).mapped([&](const float4 seen) { return absorption_ratio(beneath(seen, binder)) * colorant.pigment.scattering; });
    return Pigment{body, colorant.pigment.scattering} * colorant.share;
}

inline auto Pigment::over(const Band_spectrum ground) const -> Band_spectrum {
    return {layer_reflectance(absorption.shorter, scattering.shorter, ground.shorter), layer_reflectance(absorption.longer, scattering.longer, ground.longer)};
}

inline auto Pigment::opaque() const -> Band_spectrum {
    return absorption.mapped(scattering, [](const float4 absorbed, const float4 scattered) { return deep_reflectance(absorbed, scattered); });
}

inline auto Pigment::direct() const -> Band_spectrum {
    return (absorption + scattering).mapped([](const float4 depth) { return metal::exp(-2.0F * depth); });
}

inline auto Pigment::hiding() const -> float { return safe_div(over(0.0F).color().y, over(1.0F).color().y, 1.0F); }

// --- [MOISTURE]

static inline auto scattering_ratio(const float grain, const float before, const float after) -> float {
    const float2 relative = grain / float2(before, after);
    const float2 contrast = (relative * relative - 1.0F) / (relative * relative + 2.0F);
    return safe_div(contrast.y * contrast.y, contrast.x * contrast.x, 1.0F);
}

[[gnu::always_inline]] static inline auto wetted(const thread metal_surface_properties& surface, const float open, const float moisture, const float liquid) -> metal_surface_properties {
    constexpr float clearest = 1.0F / 256.0F;
    const float filled = open * metal::saturate(moisture);
    const float bridged = metal::smoothstep(1.0F - open, 1.0F, moisture);
    const float remaining = metal::max(metal::mix(1.0F, scattering_ratio(surface.ior, 1.0F, liquid), filled), clearest);
    const auto soaked = [&](const float4 dry) { return float4(deep_reflectance(absorption_ratio(dry.rgb), float3(remaining)), dry.a); };
    return with<&metal_surface_properties::base,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::diffuse_roughness,
        &metal_surface_properties::coat,
        &metal_surface_properties::coat_ior,
        &metal_surface_properties::coat_roughness>(surface,
        soaked(surface.base),
        soaked(surface.subsurface),
        float4(surface.subsurface_radius.xyz / remaining, surface.subsurface_radius.w),
        surface.diffuse_roughness * (1.0F - filled),
        float4(metal::mix(surface.coat.rgb, 1.0F, bridged), metal::max(surface.coat.a, bridged)),
        metal::mix(surface.coat_ior, liquid, bridged),
        surface.coat_roughness * (1.0F - bridged));
}

#endif
