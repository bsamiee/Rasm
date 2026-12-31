#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float3 rgb_wavelengths(0.6114F, 0.5491F, 0.4642F);
constexpr constant float conductor_edge_cosine = 1.0F / 7.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Film {
    float weight;
    shading_thin_film layer;

    auto active() const -> bool { return weight > 0.0F && layer.thickness > 0.0F; }

    template <typename Beneath>
    [[gnu::noinline]] auto coated(const float cosine, const float ambient, const Beneath& beneath, const Seen_bundle& light, const bool split, const float3 bare) const -> float3 {
        const float incidence = metal::clamp(cosine, FLT_EPSILON, 1.0F);
        const auto reflected = [](const Phasor above, const Phasor below) { return (above - below).power() / (above + below).power(); };
        const auto changed = [&](const Wavelengths at) {
            const Phasor under = beneath(at);
            const Phasor squared = under * under;
            const Phasor axial = (squared - Phasor(ambient * ambient * (1.0F - incidence * incidence))).root();
            return film_light(cosine, at, layer, under, ambient).reflected
                   - metal::saturate(0.5F * (reflected(Phasor(ambient * incidence), axial) + reflected(axial * float4(ambient), squared * float4(incidence))));
        };
        const float3 change = split ? light(changed(light.at)) : observed(shading_spectrum_samples(shading_spectrum_samples_visible), shading_spectrum_daylight_d65, changed).reflectance();
        return metal::clamp(bare + weight * change, 0.0F, metal::max(bare, 1.0F));
    }

    template <typename Beneath>
    auto operator()(const float cosine, const float ambient, const Beneath& beneath, const Seen_bundle& light, const bool split, const float3 bare) const -> float3 {
        return active() ? coated(cosine, ambient, beneath, light, split, bare) : bare;
    }
};

struct Conductor {
    float3 reflectance;
    float3 edge;

    template <typename Index, typename Extinction, typename Layer = shading_thin_film>
    static auto measured(const Index& index,
        const Extinction& extinction,
        const Layer& film = {.index = 1.0F},
        const shading_spectrum_samples samples = shading_spectrum_samples_visible,
        const shading_color_gamut gamut = shading_color_gamut_rec709) -> Conductor;

    auto grazing() const -> float3;

    auto dip() const -> float3 {
        constexpr float away = 1.0F - conductor_edge_cosine;
        return grazing() * (1.0F - edge) / (conductor_edge_cosine * away * away * away * away * away * away);
    }

    auto mean() const -> float3 { return metal::max((20.0F * reflectance + 1.0F) / 21.0F - dip() / 126.0F, 0.0F); }

    auto operator()(const float cosine) const -> float3;

    auto refractive_index(const Wavelengths at) const -> Phasor {
        constexpr float brightest = 1.0F - 0x1p-12F;
        constexpr float cosine = conductor_edge_cosine;
        constexpr float across = 1.0F - cosine * cosine;
        const float3 facing = metal::clamp(reflectance, 0.0F, brightest);
        const float3 contrast = (1.0F + facing) / (1.0F - facing);
        const float3 perpendicular = contrast + cosine;
        const float3 parallel = cosine * (contrast * cosine + 1.0F);
        const float3 passed = 2.0F * (1.0F - metal::min(edge * grazing(), brightest));
        const float3 quadratic = passed * perpendicular * parallel - 2.0F * cosine * (perpendicular + parallel);
        const float3 linear = passed * across * (perpendicular - parallel);
        const float3 root = metal::sqrt(metal::max(linear * linear + 4.0F * quadratic * passed * (across * across), 0.0F));
        const float3 amplitude = metal::sqrt(facing);
        const float3 index = metal::clamp(-(linear + root) / (4.0F * quadratic), (1.0F - amplitude) / (1.0F + amplitude), (1.0F + amplitude) / (1.0F - amplitude));
        const float3 rise = index + 1.0F;
        const float3 fall = index - 1.0F;
        const float3 extinction = metal::sqrt(metal::max((facing * rise * rise - fall * fall) / (1.0F - facing), 0.0F));
        const float4 toward_green = metal::saturate((at.length - rgb_wavelengths.b) / (rgb_wavelengths.g - rgb_wavelengths.b));
        const float4 toward_red = metal::saturate((at.length - rgb_wavelengths.g) / (rgb_wavelengths.r - rgb_wavelengths.g));
        const auto spread = [&](const float3 channels) { return metal::mix(metal::mix(float4(channels.b), float4(channels.g), toward_green), float4(channels.r), toward_red); };
        return {spread(index), spread(extinction)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRESNEL]

template <typename T>
static inline auto fresnel_schlick(const float cos_theta, const T f0) -> T {
    const float one_minus = metal::saturate(1.0F - cos_theta);
    const float sq = one_minus * one_minus;
    return metal::mix(f0, T(1.0F), sq * sq * one_minus);
}

static inline auto dielectric_fresnel(const float cos_theta, const float refractive_index, const float incident_index = 1.0F) -> float {
    const float cosine = metal::saturate(cos_theta);
    const float transmitted = refraction_cosine(cosine, refractive_index / incident_index);
    const float2 incident = cosine * float2(incident_index, refractive_index);
    const float2 exit = transmitted * float2(refractive_index, incident_index);
    const float2 amplitude = safe_div(incident - exit, incident + exit);
    const float reflected = metal::select(0.5F * metal::dot(amplitude, amplitude), 1.0F, transmitted == 0.0F);
    return metal::select(reflected, 0.0F, refractive_index == incident_index);
}

static inline auto mean_dielectric_fresnel(const float refractive_index) -> float {
#pragma METAL fp math_mode(safe)
    const float n = metal::max(refractive_index, 1.0F / refractive_index);
    const float rise = n - 1.0F;
    const float span = n + 1.0F;
    const float contrast = rise / span;
    const float logarithm = metal::precise::log(metal::max(contrast, FLT_MIN));
    const auto near_index_match = [&] {
        const float second = 23.0F / 6.0F + 2.0F * logarithm;
        const float fourth = -191.0F / 15.0F - 10.0F * logarithm;
        return contrast * (2.0F / 3.0F + contrast * (second + contrast * (-23.0F / 15.0F + contrast * fourth)));
    };
    const auto general_solution = [&] {
        const float squared = n * n;
        const float sum = squared + 1.0F;
        const float difference = rise * span;
        const float level = 0.5F + rise * (3.0F * n + 1.0F) / (6.0F * span * span) - 2.0F * n * squared * (squared + 2.0F * n - 1.0F) / (sum * sum * difference);
        const float across = squared * difference * difference * logarithm;
        const float along = 8.0F * squared * squared * (squared * squared + 1.0F) / (difference * difference) * metal::precise::log(n);
        return level + (across + along) / (sum * sum * sum);
    };
    const float entering = contrast < 0x1p-5F ? near_index_match() : general_solution();
    const float leaving = metal::fma(refractive_index * refractive_index, entering, (1.0F - refractive_index) * (1.0F + refractive_index));
    return metal::saturate(metal::select(entering, leaving, refractive_index < 1.0F));
}

// --- [CONDUCTORS]

template <typename Index, typename Extinction, typename Layer>
inline auto Conductor::measured(const Index& index, const Extinction& extinction, const Layer& film, const shading_spectrum_samples samples, const shading_color_gamut gamut) -> Conductor {
    const auto exact = [&](const float cosine) {
        return observed(samples, shading_spectrum_daylight_d65, [&](const Wavelengths at) { return film_light(cosine, at, film, Phasor(index(at), extinction(at))).reflected; }).reflectance(gamut);
    };
    const float3 facing = exact(1.0F);
    return {facing, exact(conductor_edge_cosine) / fresnel_schlick(conductor_edge_cosine, facing)};
}

inline auto Conductor::grazing() const -> float3 { return fresnel_schlick(conductor_edge_cosine, reflectance); }

inline auto Conductor::operator()(const float cosine) const -> float3 {
    const float away = metal::saturate(1.0F - cosine);
    const float cubed = away * away * away;
    return metal::max(fresnel_schlick(cosine, reflectance) - dip() * (cosine * cubed * cubed), 0.0F);
}

// --- [LENSES]

static inline auto relative_illumination(const float axial_squared, const float transverse_squared) -> float {
    const float cosine_squared = safe_div(axial_squared, axial_squared + transverse_squared);
    return cosine_squared * cosine_squared;
}

#endif
