#pragma once

#include "../../shading/hash.h"
#include "../../shading/medium.h"
#include "../../shading/parameter.h"
#include "../../shading/projections.h"
#include "../../shading/transport.h"
#include "../simulation/combustion.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { fire_spectrum_temperatures = 512, fire_line_count = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct fire_line {
    float wavelength PARAMETER("nm", 380.0F, 780.0F, "Center of the band an excited molecule or atom shines in");
    float width PARAMETER("nm", 0.1F, 100.0F, "Standard deviation of the band");
    float energy PARAMETER("J/kg", 0.0F, __FLT_MAX__, "Light the band gives per kilogram of fuel burned") USUAL(0.0F, 1e5F);
} fire_line;

typedef struct fire_medium {
    fire_line lines MEANING("Light of the burning reaction itself (CH 431 nm, C2 516 nm, sodium 589 nm, copper 510 nm)")[fire_line_count];
    float extinction PARAMETER("m2/kg", 0.0F, 50000.0F, "Light one kilogram of soot or smoke takes at 550 nm") USUAL(1000.0F, 10000.0F);
    float exponent PARAMETER("1", 0.0F, 4.0F, "Power by which extinction falls with wavelength, 1 for fine soot, 0 for large drops");
    packed_float3 tint PARAMETER("1", 0.0F, 10.0F, "Extinction of red, green and blue light over that at 550 nm once the exponent is applied. 1 for smoke, a color for ink");
    packed_float3 albedo PARAMETER("1", 0.0F, 1.0F, "Share of that light scattered, 0.2 for soot and near 1 for steam and oil smoke");
    metal_phase_parameters phase MEANING("Directions smoke scatters light in");
    float hottest PARAMETER("K", 1.0F, 6000.0F, "Top of the temperature range of the spectrum table");
} fire_medium;

typedef struct fire_layer {
    simulation_domain domain;
    packed_float3 origin PARAMETER("m", -__FLT_MAX__, __FLT_MAX__, "First corner of the domain in the scene");
    packed_float3 up MEANING("Direction against gravity, unit length");
    fire_medium medium;
    metal_march_parameters march;
    metal_distant_light sun;
    metal_dome_light dome;
    metal_camera_parameters camera;
    metal_seed_parameters seed;
    float ambient_temperature PARAMETER("K", 1.0F, 1000.0F, "Temperature of the air");
    float refractivity PARAMETER("1", 0.0F, 0.01F, "Refractive index of the air above 1, which bends light where air is hot") USUAL(0.00027F, 0.0003F);
    float reach PARAMETER("m", 0.0F, __FLT_MAX__, "Farthest distance drawn");
    uint32_t shadow_samples PARAMETER("1", 1, 256, "Steps toward each light") USUAL(3, 32);
    float shadow_growth PARAMETER("1", 0.0F, INFINITY, "Length of the last step toward a light over the first") USUAL(1.0F, 50.0F);
    uint32_t frame MEANING("Index that moves every sample, so frames average");
} fire_layer;

static_assert(sizeof(fire_medium) == 104U && alignof(fire_medium) == 4U && __builtin_offsetof(fire_medium, albedo) == 68U);
static_assert(__builtin_offsetof(fire_layer, medium) == 60U && __builtin_offsetof(fire_layer, march) == 164U && __builtin_offsetof(fire_layer, camera) == 228U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

namespace shading {

static inline auto standard_observer(const float wavelength) -> float3 {
    const auto lobe = [&](const float center, const float below, const float above) {
        const float offset = (wavelength - center) / (wavelength < center ? below : above);
        return metal::exp(-0.5F * offset * offset);
    };
    return float3(1.056F * lobe(599.8F, 37.9F, 31.0F) + 0.362F * lobe(442.0F, 16.0F, 26.7F) - 0.065F * lobe(501.1F, 20.4F, 26.2F),
        0.821F * lobe(568.8F, 46.9F, 40.5F) + 0.286F * lobe(530.9F, 16.3F, 31.1F),
        1.217F * lobe(437.0F, 11.8F, 36.0F) + 0.681F * lobe(459.0F, 26.0F, 13.8F));
}

static inline auto photometric_rgb(const float3 xyz) -> float3 {
    constexpr float luminous_efficacy = 683.0F;
    return luminous_efficacy * float3(metal::dot(xyz, float3(3.2404542F, -1.5371385F, -0.4985314F)), metal::dot(xyz, float3(-0.969266F, 1.8760108F, 0.041556F)), metal::dot(xyz, float3(0.0556434F, -0.2040259F, 1.0572252F)));
}

static inline auto blackbody_radiance(const float wavelength, const float temperature) -> float {
    constexpr float first = 1.1910429e20F;
    constexpr float second = 1.4387769e7F;
    const float exponent = second / (wavelength * temperature);
    const float fifth = wavelength * wavelength * wavelength * wavelength * wavelength;
    return exponent < 80.0F ? first / fifth / (metal::exp(exponent) - 1.0F) : 0.0F;
}

template <typename Power>
static inline auto photometric(const Power power) -> float3 {
    constexpr float first = 380.0F;
    constexpr float last = 780.0F;
    constexpr uint samples = 200U;
    constexpr float width = (last - first) / float(samples);
    return photometric_rgb(fold(0U, samples, 1U, float3(0.0F), [&](const uint index, const float3 held) {
        const float wavelength = first + (float(index) + 0.5F) * width;
        return held + width * power(wavelength) * standard_observer(wavelength);
    }));
}

}

struct Fire {
    static constexpr constant float reference_wavelength = 550.0F;

    fire_layer layer;
    Grid_field quantity;
    Grid_field reaction;
    metal_table_texture spectrum;

    auto size() const -> float3 { return float3(layer.domain.size); }

    auto across(const float3 point) const -> float3 { return (point - float3(layer.origin)) / size(); }

    auto extinction() const -> float3 { return float3(layer.medium.tint) * layer.medium.extinction * metal::powr(reference_wavelength * 1e-9F / shading::primary_wavelengths, float3(layer.medium.exponent)); }

    auto glow(const float temperature) const -> float3 {
        const float place = metal::saturate(temperature / layer.medium.hottest) * float(fire_spectrum_temperatures - 1);
        const uint first = metal::min(uint(place), uint(fire_spectrum_temperatures) - 2U);
        return metal::mix(spectrum.read(uint2(first, 0U)).rgb, spectrum.read(uint2(first + 1U, 0U)).rgb, place - float(first));
    }

    auto emitted(const Burning_gas gas, const float rate) const -> float3 { return gas.soot * glow(layer.ambient_temperature + gas.excess) + rate * spectrum.read(uint2(0U, 1U)).rgb; }

    auto operator()(const float3 point) const -> shading::Medium {
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
        const float3 at = across(point);
        const Burning_gas gas = Burning_gas::of(metal::max(quantity.sample(bounded, at), 0.0F));
        const float rate = metal::is_null_texture(reaction) ? 0.0F : reaction.sample(bounded, at).g;
        const float3 taken = gas.soot * extinction();
        const float3 albedo(layer.medium.albedo);
        return {taken * (1.0F - albedo), taken * albedo, emitted(gas, rate)};
    }

    auto inside(const float3 point, const float3 toward) const -> shading::Ray_interval { return shading::box_interval(point, toward, float3(layer.origin), float3(layer.origin) + size()); }

    auto depth(const float3 point, const float3 toward, const float distance, const uint samples, const float offset) const -> float3 {
        const shading::Ray_interval held = inside(point, toward);
        const shading::Ray_path path{{held.first, metal::min(held.last, distance)}, {0.0F, 0.0F}};
        return shading::optical_depth(path, samples, layer.shadow_growth, offset, [&](const float travelled, const float) { return (*this)(point + toward * travelled); });
    }
};

#endif
