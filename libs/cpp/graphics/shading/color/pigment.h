#pragma once

#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "spectra.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/properties.h"
#include "spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_pigment {
    packed_float3 color COLOR("Color of an opaque film of this substance alone in a binder of index 1.5, linear Rec.709. Used where no band is measured");
    float scattering PARAMETER(parameter_unit_per_meter, 0.0F, 2.0e+6F, "Light turned back per meter of the undiluted substance, in green light and a binder of index 1.5") USUAL(5.0e+3F, 1.5e+6F);
    float index PARAMETER(parameter_unit_one, 0.0F, 5.0F, "Refractive index of its grains, which decides how much a binder hides them, 0 where unknown") USUAL(1.4F, 3.0F);
    float grain PARAMETER(parameter_unit_micrometer, 0.0F, 200.0F, "Diameter of the grains that were measured, 0 where unknown") USUAL(0.1F, 50.0F);
    float packing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Volume share of all grains in the film whose scattering was measured, 0 where unknown") USUAL(0.05F, 0.6F);
    float reflectance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Reflectance measured on that opaque film in each band, shortest first, 0 throughout for a color alone")[metal_spectral_bands];
} metal_pigment;

typedef struct metal_colorant {
    metal_pigment pigment;
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Volume of the substance in a volume of dry film");
    float grind PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Doublings of its grains from the size that was measured, finer below 0") USUAL(-3.0F, 5.0F);
} metal_colorant;

ROWS(metal_colorant);

typedef struct metal_dissolved_colorant {
    float oxidized PARAMETER(
        parameter_unit_per_meter, 0.0F, 1.0e+7F, "Light absorbed per meter of melt in each band, shortest first, at a share of 1 with its ion fully oxidized")[metal_spectral_bands];
    float reduced PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e+7F, "The same with its ion fully reduced")[metal_spectral_bands];
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight of the substance in a weight of melt") USUAL(0.0F, 0.1F);
} metal_dissolved_colorant;

ROWS(metal_dissolved_colorant);

static_assert(sizeof(metal_pigment) == 60U && sizeof(metal_colorant) == 68U && alignof(metal_colorant) == 4U);
static_assert(sizeof(metal_dissolved_colorant) == 68U && alignof(metal_dissolved_colorant) == 4U);

#ifdef __METAL_VERSION__

struct Pigment {
    Band_spectrum absorption;
    Band_spectrum scattering;

    static auto from(const float3 color, const float scattering = 1.0F) -> Pigment;

    static auto from(const metal_colorant colorant, const float binder, const float solids) -> Pigment;

    static auto dissolved(const metal_dissolved_colorant colorant, const float reduction) -> Pigment;

    auto over(const Band_spectrum ground) const -> Band_spectrum;

    auto opaque() const -> Band_spectrum;

    auto direct() const -> Band_spectrum;

    auto hiding() const -> float;

    friend auto operator+(const Pigment a, const Pigment b) -> Pigment { return {a.absorption + b.absorption, a.scattering + b.scattering}; }

    friend auto operator*(const Pigment a, const float amount) -> Pigment { return {a.absorption * amount, a.scattering * amount}; }

    friend auto mix(const Pigment a, const Pigment b, const float share) -> Pigment { return a * (1.0F - share) + b * share; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERFACE]

template <typename T>
static inline auto saunderson_external(const T within, const float index, const float outer = 0.0F, const float highlight = 0.0F) -> T {
    const float inner = mean_dielectric_fresnel(1.0F / index);
    return highlight * outer + (1.0F - outer) * (1.0F - inner) * within / (1.0F - inner * within);
}

template <typename T>
static inline auto saunderson_internal(const T seen, const float index, const float outer = 0.0F, const float highlight = 0.0F) -> T {
    const float inner = mean_dielectric_fresnel(1.0F / index);
    const T reached = metal::max(seen - highlight * outer, T(0.0F));
    return reached / ((1.0F - outer) * (1.0F - inner) + inner * reached);
}

// --- [TWO_FLUX]

template <typename T>
static inline auto attainable(const T reflectance) -> T {
    return metal::clamp(reflectance, 1.0e-3F, 1.0F);
}

template <typename T>
static inline auto kubelka_munk_ratio(const T reflectance) -> T {
    const T bounded = attainable(reflectance);
    return (1.0F - bounded) * (1.0F - bounded) / (2.0F * bounded);
}

template <typename T>
static inline auto kubelka_munk_reflectance(const T absorption, const T scattering) -> T {
    return safe_div(scattering, absorption + scattering + metal::sqrt(absorption * (absorption + 2.0F * scattering)));
}

template <typename T>
static inline auto kubelka_munk_reflectance(const T absorption, const T scattering, const T ground) -> T {
    const T depth = 2.0F * metal::sqrt(absorption * (absorption + 2.0F * scattering));
    const T passed = metal::exp(-depth);
    const T rate = 1.0F / exprel(-depth, passed);
    const T turned = scattering * kubelka_munk_reflectance(absorption, scattering);
    return (scattering + ground * (rate * passed - turned)) / (rate + turned - scattering * ground);
}

template <typename T>
static inline auto kubelka_munk_transmittance(const T absorption, const T scattering) -> T {
    const T depth = metal::sqrt(absorption * (absorption + 2.0F * scattering));
    const T passed = metal::exp(-depth);
    const T rate = 1.0F / exprel(-2.0F * depth, passed * passed);
    return rate * passed / (rate + scattering * kubelka_munk_reflectance(absorption, scattering));
}

template <typename T>
static inline auto reflectance_scaled(const T color, const T absorption, const T scattering = T(1.0F)) -> T {
    return metal::select(kubelka_munk_reflectance(kubelka_munk_ratio(color) * absorption, scattering) + (color - attainable(color)), color, absorption == scattering);
}

static inline auto pigment_mix(const float3 from, const float3 to, const float share) -> float3 {
    const float stirred = metal::saturate(share);
    const auto mixed = [&](const float4 a, const float4 b) {
        const float4 beyond = metal::mix(a - attainable(a), b - attainable(b), stirred);
        return kubelka_munk_reflectance(metal::mix(kubelka_munk_ratio(a), kubelka_munk_ratio(b), stirred), float4(1.0F)) + beyond;
    };
    return Band_spectrum::reflecting(from).mapped(Band_spectrum::reflecting(to), mixed).color();
}

// --- [GRAINS]

static inline auto grain_contrast(const float index, const float surrounding) -> float {
    const float ratio = index / surrounding;
    const float amplitude = (ratio * ratio - 1.0F) / (ratio * ratio + 2.0F);
    return amplitude * amplitude;
}

static inline auto grain_scattering(const float index, const float surrounding, const float grain, const float4 wavelength) -> float4 {
    constexpr float3 regimes(4.0F, 5.5F, 3.2F);
    constexpr float flawed = 0x1p-10F;
    const float contrast = grain_contrast(index, surrounding) + flawed;
    const float4 size = M_PI_F * grain * surrounding / wavelength;
    return metal::min3(regimes.x * contrast * (size * size) * (size * size), regimes.y * contrast * metal::sqrt(size), float4(regimes.z * metal::sqrt(contrast))) / grain;
}

static inline auto crowding(const float solids) -> float {
    constexpr float densest = 0.64F;
    return 1.0F - metal::powr(metal::min(solids, densest), 1.0F / 3.0F);
}

// --- [PIGMENTS]

inline auto Pigment::from(const float3 color, const float scattering) -> Pigment {
    return {Band_spectrum::reflecting(color).mapped([&](const float4 seen) { return kubelka_munk_ratio(seen) * scattering; }), scattering};
}

inline auto Pigment::from(const metal_colorant colorant, const float binder, const float solids) -> Pigment {
    constexpr float reference = 1.5F;
    const thread metal_pigment& body = colorant.pigment;
    const Band_spectrum measured = Band_spectrum::loaded(&body.reflectance[0]);
    const Band_spectrum seen = measured.total() > 0.0F ? measured : Band_spectrum::reflecting(float3(body.color));
    const Band_spectrum ratio = seen.mapped([&](const float4 band) { return kubelka_munk_ratio(saunderson_internal(band, reference)); });
    const float coarser = metal::exp2(colorant.grind);
    const bool resolved = body.index * body.grain > 0.0F;
    const auto turned = [&](const float surrounding, const float grain) {
        const float standard = grain_scattering(body.index, reference, body.grain, float4(photopic_wavelength)).x;
        return Band_spectrum::sampled([&](const Wavelengths at) { return grain_scattering(body.index, surrounding, grain, at.length) / standard; });
    };
    const Band_spectrum absorption = ratio * (resolved ? turned(reference, body.grain) : Band_spectrum(1.0F)) * body.scattering;
    const Band_spectrum scattering = (resolved ? turned(binder, body.grain * coarser) : Band_spectrum(1.0F / coarser)) * body.scattering;
    const float packed = body.packing > 0.0F ? crowding(solids) / crowding(body.packing) : 1.0F;
    const auto shadowed = [&](const float4 absorbed) {
        constexpr float meters = 1.0e-6F;
        return absorbed / (1.0F + metal::min(absorbed * (body.grain * meters / 3.0F), 1.0F) * (coarser - 1.0F));
    };
    return {absorption.mapped(shadowed) * colorant.share, scattering * (packed * colorant.share)};
}

inline auto Pigment::dissolved(const metal_dissolved_colorant colorant, const float reduction) -> Pigment {
    return {mix(Band_spectrum::loaded(&colorant.oxidized[0]), Band_spectrum::loaded(&colorant.reduced[0]), reduction) * colorant.share, 0.0F};
}

inline auto Pigment::over(const Band_spectrum ground) const -> Band_spectrum {
    return {kubelka_munk_reflectance(absorption.shorter, scattering.shorter, ground.shorter), kubelka_munk_reflectance(absorption.longer, scattering.longer, ground.longer)};
}

inline auto Pigment::opaque() const -> Band_spectrum {
    return absorption.mapped(scattering, [](const float4 absorbed, const float4 scattered) { return kubelka_munk_reflectance(absorbed, scattered); });
}

inline auto Pigment::direct() const -> Band_spectrum {
    return (absorption + scattering).mapped([](const float4 depth) { return metal::exp(-2.0F * depth); });
}

inline auto Pigment::hiding() const -> float { return safe_div(rec709_luma(over(0.0F).color()), rec709_luma(over(1.0F).color()), 1.0F); }

// --- [MOISTURE]

static inline auto scattering_ratio(const float grain, const float before, const float after) -> float { return safe_div(grain_contrast(grain, after), grain_contrast(grain, before), 1.0F); }

[[gnu::always_inline]] static inline auto wetted(const thread metal_surface_properties& surface, const float open, const float moisture, const float liquid) -> metal_surface_properties {
    constexpr float clearest = 1.0F / 256.0F;
    const float filled = open * metal::saturate(moisture);
    const float bridged = metal::smoothstep(1.0F - open, 1.0F, moisture);
    const float covered = metal::max(surface.coat.a, bridged);
    const float remaining = metal::max(metal::mix(1.0F, scattering_ratio(surface.ior, 1.0F, liquid), filled), clearest);
    const auto soaked = [&](const float4 dry) { return float4(reflectance_scaled(dry.rgb, float3(1.0F), float3(remaining)), dry.a); };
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
        float4(metal::mix(float3(1.0F), surface.coat.rgb, safe_div(surface.coat.a, covered, 1.0F)), covered),
        metal::mix(surface.coat_ior, liquid, bridged),
        surface.coat_roughness * (1.0F - bridged));
}

#endif
