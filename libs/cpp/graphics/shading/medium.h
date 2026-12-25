#pragma once

#include "parameter.h"
#include "primitives.h"
#ifndef __METAL_VERSION__
#include <math.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace shading {

constexpr constant float isotropic_phase = 0.25F * M_1_PI_F;
constexpr constant float3 primary_wavelengths(611.4e-9F, 549.1e-9F, 464.2e-9F);

}
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct metal_phase_lobe {
    float asymmetry PARAMETER("1", -1.0F, 1.0F, "Lean of the lobe. 1 is forward, 0 even, -1 back toward the light") USUAL(-0.5F, 0.98F);
    float alpha PARAMETER("1", 0.0F, INFINITY, "Weight of the squared cosine. 0 is Henyey-Greenstein, 1 with no asymmetry is Rayleigh") USUAL(0.0F, 50.0F);
} metal_phase_lobe;

typedef struct metal_phase_parameters {
    metal_phase_lobe first;
    metal_phase_lobe second;
    float share PARAMETER("1", 0.0F, 1.0F, "Light the second lobe scatters");
} metal_phase_parameters;

typedef enum metal_medium_code : uint32_t { metal_medium_code_coefficients, metal_medium_code_tint, metal_medium_code_free_path, metal_medium_code_droplets } metal_medium_code;

typedef struct metal_medium_coefficients {
    packed_float3 absorption PARAMETER("1/m", 0.0F, INFINITY, "Light turned to heat along each meter");
    packed_float3 scattering PARAMETER("1/m", 0.0F, INFINITY, "Light sent another way along each meter");
} metal_medium_coefficients;

typedef struct metal_medium_tint {
    packed_float3 color PARAMETER("1", 0.0F, 1.0F, "Share of white light left at the depth");
    float depth PARAMETER("m", 0.0F, INFINITY, "Distance at which light reaches the color");
    packed_float3 albedo PARAMETER("1", 0.0F, 1.0F, "Share of removed light that scatters") USUAL(0.0F, 1.0F);
} metal_medium_tint;

typedef struct metal_medium_free_path {
    packed_float3 length PARAMETER("m", 0.0F, INFINITY, "Mean distance light travels between two events");
    packed_float3 albedo PARAMETER("1", 0.0F, 1.0F, "Share of events that scatter") USUAL(0.9F, 1.0F);
} metal_medium_free_path;

typedef struct metal_medium_droplets {
    float diameter PARAMETER("m", 0.0F, 50.0e-6F, "Width of a drop") USUAL(2.0e-6F, 30.0e-6F);
    float content PARAMETER("kg/m³", 0.0F, INFINITY, "Liquid held by a cubic meter of air. 0.05e-3 in fog, 0.3e-3 in cumulus") USUAL(0.01e-3F, 3.0e-3F);
    float liquid_density PARAMETER("kg/m³", 0.0F, INFINITY, "Mass of the liquid. 1000 for water");
    float liquid_ior PARAMETER("1", 1.0F, 2.0F, "Index of the liquid. 1.333 for water");
    packed_float3 liquid_absorption PARAMETER("1/m", 0.0F, INFINITY, "Absorption inside the liquid");
} metal_medium_droplets;

typedef struct metal_medium_parameters {
    metal_medium_code code;
    metal_phase_parameters phase MEANING("Directions the medium scatters into. Droplets derive theirs from the diameter");
    packed_float3 emission PARAMETER("W/(m³ sr)", 0.0F, INFINITY, "Light the medium gives off along each meter");

    union {
        metal_medium_coefficients coefficients;
        metal_medium_tint tint;
        metal_medium_free_path free_path;
        metal_medium_droplets droplets;
    };
} metal_medium_parameters;

static_assert(sizeof(metal_phase_parameters) == 20U && alignof(metal_phase_parameters) == 4U);
static_assert(sizeof(metal_medium_coefficients) == 24U && sizeof(metal_medium_tint) == 28U && sizeof(metal_medium_free_path) == 24U && sizeof(metal_medium_droplets) == 28U);
static_assert(sizeof(metal_medium_parameters) == 64U && alignof(metal_medium_parameters) == 4U);
static_assert(__builtin_offsetof(metal_medium_parameters, emission) == 24U && __builtin_offsetof(metal_medium_parameters, coefficients) == 36U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
namespace shading {

// --- [PHASES]

template <typename T>
static inline auto draine(const float cosine, const T asymmetry, const float alpha) -> T {
    const T lean = metal::abs(asymmetry);
    const T squared = asymmetry * asymmetry;
    const T away = metal::max(1.0F - cosine * metal::copysign(T(1.0F), asymmetry), T(0.0F));
    const T axis = metal::max(metal::fma(2.0F * lean, away, (1.0F - lean) * (1.0F - lean)), T(FLT_EPSILON * FLT_EPSILON));
    return isotropic_phase * (1.0F - squared) * metal::fma(alpha, cosine * cosine, 1.0F) / ((1.0F + alpha * (1.0F + 2.0F * squared) / 3.0F) * axis * metal::sqrt(axis));
}

static inline auto draine(const float cosine, const metal_phase_lobe lobe) -> float { return draine(cosine, lobe.asymmetry, lobe.alpha); }

static inline auto mean_cosine(const metal_phase_lobe lobe) -> float {
    const float squared = lobe.asymmetry * lobe.asymmetry;
    return lobe.asymmetry * (1.0F + lobe.alpha * (3.0F + 2.0F * squared) / 5.0F) / (1.0F + lobe.alpha * (1.0F + 2.0F * squared) / 3.0F);
}

struct Lobed_phase {
    metal_phase_parameters lobes;

    auto operator()(const float cosine) const -> float3 { return metal::mix(draine(cosine, lobes.first), draine(cosine, lobes.second), lobes.share); }

    auto asymmetry() const -> float3 { return metal::mix(mean_cosine(lobes.first), mean_cosine(lobes.second), lobes.share); }
};

struct Tabulated_phase {
    metal_table_texture table;

    auto operator()(const float cosine) const -> float3 {
        const float at = metal::acos(metal::clamp(cosine, -1.0F, 1.0F)) * M_1_PI_F * float(table.get_width() - 1U);
        const uint first = metal::min(uint(at), table.get_width() - 2U);
        return metal::mix(table.read(uint2(first, 0U)).rgb, table.read(uint2(first + 1U, 0U)).rgb, at - float(first));
    }

    auto asymmetry() const -> float3 { return table.read(uint2(0U, 1U)).rgb; }

    auto cosine(const float draw) const -> float {
        const uint last = table.get_width() - 1U;
        const uint next = metal::clamp(partition_point(0U, last, [&](const uint index) { return table.read(uint2(index, 0U)).a < draw; }), 1U, last);
        const float2 bounds(table.read(uint2(next - 1U, 0U)).a, table.read(uint2(next, 0U)).a);
        return metal::mix(metal::cospi(float(next - 1U) / float(last)), metal::cospi(float(next) / float(last)), metal::saturate(safe_div(draw - bounds.x, bounds.y - bounds.x)));
    }
};

static inline auto droplet_phase(const float diameter) -> metal_phase_parameters {
    const float d = diameter * 1e6F;
    const float log_d = metal::log(d);
    const auto molecular = [&] { return float4(13.8F * d * d, 1.1456F * d * metal::sin(9.29044F * d), 250.0F, 0.252977F - 312.983F * metal::powr(d, 4.3F)); };
    const auto aerosol = [&] {
        const float turn = (log_d - 0.238604F) * (log_d + 1.00667F) / (0.507522F - 0.15677F * log_d);
        const float lean = 1.19692F * metal::cos(turn) + 1.37932F * log_d + 0.0625835F;
        return float4(0.862F - 0.143F * log_d * log_d, 0.379685F * metal::cos(lean) + 0.344213F, 250.0F, 0.146209F * metal::cos(3.38707F * log_d + 2.11193F) + 0.316072F + 0.0778917F * log_d);
    };
    const auto mist = [&] {
        const float double_log = metal::log(log_d);
        return float4(0.0604931F * double_log + 0.940256F,
            0.500411F - 0.081287F / (metal::tan(log_d) - 2.0F * log_d + 1.27551F),
            7.30354F * log_d + 6.31675F,
            0.026914F * (log_d - metal::cos(5.68947F * (double_log - 0.0292149F))) + 0.3764F);
    };
    const auto fog = [&] {
        constexpr float4 scale(-0.0990567F, -2.20679F, -8.29288F, -0.599085F);
        constexpr float4 shift(-1.67154F, 3.91029F, 5.52825F, -0.641583F);
        constexpr float4 level(0.0F, -0.428934F, 3.62489F, -0.665888F);
        return metal::exp(scale / (d + shift) + level);
    };
    const float4 fit = d <= 0.1F ? molecular() : d < 1.5F ? aerosol() : d < 5.0F ? mist() : fog();
    return {{fit.x, 0.0F}, {fit.y, fit.z}, fit.w};
}

// --- [MEDIA]

static inline auto channel_mean(const float3 spectrum) -> float { return metal::dot(spectrum, 1.0F / 3.0F); }

static inline auto swung(const float level, const float variation) -> float { return metal::max(metal::fma(variation, 2.0F * level - 1.0F, 1.0F), 0.0F); }

struct Medium {
    float3 absorption;
    float3 scattering;
    float3 emission;

    auto extinction() const -> float3 { return absorption + scattering; }

    friend auto operator*(const Medium medium, const float density) -> Medium { return {medium.absorption * density, medium.scattering * density, medium.emission * density}; }

    friend auto operator+(const Medium a, const Medium b) -> Medium { return {a.absorption + b.absorption, a.scattering + b.scattering, a.emission + b.emission}; }
};

static inline auto extinguishing(const float3 extinction, const float3 albedo) -> Medium { return {extinction * (1.0F - albedo), extinction * albedo, float3(0.0F)}; }

static inline auto medium_of(const metal_medium_coefficients medium) -> Medium { return {float3(medium.absorption), float3(medium.scattering), float3(0.0F)}; }

static inline auto medium_of(const metal_medium_tint medium) -> Medium {
    return extinguishing(-metal::log(metal::clamp(float3(medium.color), FLT_MIN, 1.0F)) / metal::max(medium.depth, FLT_EPSILON), float3(medium.albedo));
}

static inline auto medium_of(const metal_medium_free_path medium) -> Medium { return extinguishing(1.0F / metal::max(float3(medium.length), FLT_EPSILON), float3(medium.albedo)); }

static inline auto extinction_efficiency(const float diameter, const float ior, const float3 wavelengths) -> float3 {
    const float3 shift = (math_tau * diameter * (ior - 1.0F)) / wavelengths;
    const float3 half_sine = metal::sin(0.5F * shift) / shift;
    const float3 shallow = shift * shift * (0.5F - shift * shift / 36.0F);
    return metal::select(2.0F - 4.0F * metal::sin(shift) / shift + 8.0F * half_sine * half_sine, shallow, shift < 0.1F);
}

static inline auto medium_of(const metal_medium_droplets drops) -> Medium {
    const float fraction = safe_div(drops.content, drops.liquid_density);
    const float3 scattering = (1.5F * fraction / metal::max(drops.diameter, FLT_MIN)) * extinction_efficiency(drops.diameter, drops.liquid_ior, primary_wavelengths);
    return {fraction * float3(drops.liquid_absorption), scattering, float3(0.0F)};
}

static inline auto medium_of(const metal_medium_parameters parameters) -> Medium {
    const auto held = [&] {
        switch (parameters.code) {
        case metal_medium_code_coefficients:
            return medium_of(parameters.coefficients);
        case metal_medium_code_tint:
            return medium_of(parameters.tint);
        case metal_medium_code_free_path:
            return medium_of(parameters.free_path);
        case metal_medium_code_droplets:
            return medium_of(parameters.droplets);
        }
    };
    return held() + Medium{float3(0.0F), float3(0.0F), float3(parameters.emission)};
}

static inline auto phase_of(const metal_medium_parameters parameters) -> Lobed_phase {
    return {parameters.code == metal_medium_code_droplets ? droplet_phase(parameters.droplets.diameter) : parameters.phase};
}

}
#endif
