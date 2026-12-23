#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "color.h"
#include "fields.h"
#include "primitives.h"
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float optical_reference_wavelength_um = 0.550F;
constexpr constant float4 optical_bands[] = {
    float4(0.05F, 0.08F, 0.65F, 0.041F), float4(0.08F, 0.35F, 0.30F, 0.040F), float4(0.25F, 0.45F, 0.05F, 0.041F), float4(0.38F, 0.12F, 0.00F, 0.043F), float4(0.24F, 0.00F, 0.00F, 0.045F)
};
constexpr constant uint optical_band_count = sizeof(optical_bands) / sizeof(optical_bands[0]);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_optical_material : uint32_t {
    metal_optical_material_bk7 = 0U,
    metal_optical_material_crown = 1U,
    metal_optical_material_flint = 2U,
    metal_optical_material_diamond = 3U,
    metal_optical_material_water = 4U
} metal_optical_material;

typedef struct metal_light_leak_parameters {
    float angle;
    float time;
    float exposure;
    uint32_t seed;
    float falloff;
    float spread;
    float drift;
    uint32_t lobes;
} metal_light_leak_parameters;

static_assert(sizeof(metal_light_leak_parameters) == 32U && alignof(metal_light_leak_parameters) == 4U);

#ifdef __METAL_VERSION__
struct Optical_refraction {
    packed_float3 normal;
    float depth;
    float base_ior;
    float dispersion;
    metal_optical_material material;
};

struct Rounded_lens {
    float2 half_size;
    float corner_radius;
    float thickness;
    bool continuous;

    auto contour(const float2 point) const -> Field_contour { return sdf_shape_contour(point, half_size, corner_radius, continuous); }
};

struct Optical_surface {
    float3 normal;
    float height;
};

struct Optical_spectrum {
    metal_optical_material material;
    float base_ior;
    float dispersion;
};

struct Sellmeier_coefficients {
    float4 strengths;
    float4 squared_resonances_um;
};

template <typename T>
struct Optical_amplitude {
    T real;
    T imaginary;

    auto power() const -> T { return real * real + imaginary * imaginary; }

    auto reflected_from(const Optical_amplitude other) const -> Optical_amplitude {
        const T sum = real + other.real;
        const T imaginary_sum = imaginary + other.imaginary;
        const T difference = real - other.real;
        const T imaginary_difference = imaginary - other.imaginary;
        const T scale = 1.0F / metal::max(sum * sum + imaginary_sum * imaginary_sum, FLT_MIN);
        return {(difference * sum + imaginary_difference * imaginary_sum) * scale, (imaginary_difference * sum - difference * imaginary_sum) * scale};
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
    const float index = metal::max(refractive_index, 1.0F);
    const float cosine = metal::saturate(cos_theta);
    const float ratio = incident_index / index;
    const float scaled = ratio * cosine;
    const float transmitted_squared = metal::fma(scaled, scaled, (1.0F - ratio) * (1.0F + ratio));
    const float transmitted = metal::sqrt(metal::max(transmitted_squared, 0.0F));
    const float2 incident = cosine * float2(incident_index, index);
    const float2 exit = transmitted * float2(index, incident_index);
    const float2 amplitude = safe_div(incident - exit, incident + exit);
    return index == incident_index ? 0.0F : transmitted_squared <= 0.0F ? 1.0F : 0.5F * metal::dot(amplitude, amplitude);
}

// --- [DISPERSION]

static inline auto sellmeier_coefficients(const metal_optical_material material) -> Sellmeier_coefficients {
    switch (material) {
    case metal_optical_material_bk7:
        return {float4(1.03961212F, 0.231792344F, 1.01046945F, 0.0F), float4(0.00600069867F, 0.0200179144F, 103.560653F, 0.0F)};
    case metal_optical_material_crown:
        return {float4(1.08511833F, 0.199562005F, 0.930511663F, 0.0F), float4(0.00661099503F, 0.024110866F, 111.982777F, 0.0F)};
    case metal_optical_material_flint:
        return {float4(1.73759695F, 0.313747346F, 1.89878101F, 0.0F), float4(0.013188707F, 0.0623068142F, 155.23629F, 0.0F)};
    case metal_optical_material_diamond:
        return {float4(0.3306F, 4.3356F, 0.0F, 0.0F), float4(0.175F * 0.175F, 0.106F * 0.106F, 0.0F, 0.0F)};
    case metal_optical_material_water:
        return {float4(0.5684027565F, 0.1726177391F, 0.02086189578F, 0.1130748688F), float4(0.005101829712F, 0.01821153936F, 0.02620722293F, 10.69792721F)};
    }
}

static inline auto sellmeier_ior(const Sellmeier_coefficients coefficients, const float lambda_um) -> float {
    const float squared = lambda_um * lambda_um;
    return metal::sqrt(1.0F + metal::dot(coefficients.strengths, squared / (squared - coefficients.squared_resonances_um)));
}

static inline auto sellmeier_ior(const metal_optical_material material, const float lambda_um) -> float { return sellmeier_ior(sellmeier_coefficients(material), lambda_um); }

static inline auto optical_reference_ior(const metal_optical_material material, const float authored_index = 0.0F) -> float {
    return authored_index > 0.0F ? metal::max(authored_index, 1.0F) : sellmeier_ior(material, optical_reference_wavelength_um);
}

template <typename Sample, uint... Band>
static inline auto integrate_bands(const Sample sample, metal::integer_sequence<uint, Band...>) {
    const auto band = [&](const uint at) {
        const float wavelength = metal::fma(float(at) - float(optical_band_count - 1U) * 0.5F, 0.055F, optical_reference_wavelength_um);
        return sample(at, wavelength);
    };
    return (... + band(Band));
}

// --- [THIN_FILMS]

template <typename T, typename Response>
static inline auto film_reflectance(const float cosine, const float2 film, const T index, const T extinction, const Response response) -> float3 {
    const float incidence = metal::clamp(cosine, FLT_EPSILON, 1.0F);
    const float film_index_squared = film.y * film.y;
    const float film_axial = metal::sqrt(metal::max(metal::fma(incidence, incidence, (film.y - 1.0F) * (film.y + 1.0F)), 0.0F));
    const Optical_amplitude<T> substrate_squared{index * index - extinction * extinction, 2.0F * index * extinction};
    const Optical_amplitude<T> squared_axial{metal::fma(index - 1.0F, index + 1.0F, metal::fma(-extinction, extinction, T(incidence * incidence))), substrate_squared.imaginary};
    const T axial_major = metal::sqrt(0.5F * (metal::sqrt(squared_axial.power()) + metal::abs(squared_axial.real)));
    const T axial_minor = safe_div(squared_axial.imaginary, 2.0F * axial_major);
    const auto real_dominant = squared_axial.real >= 0.0F;
    const Optical_amplitude<T> substrate_axial{metal::select(axial_minor, axial_major, real_dominant), metal::select(axial_major, axial_minor, real_dominant)};
    const auto s = [&](const float axial) { return Optical_amplitude<T>{T(axial), T(0.0F)}.reflected_from(substrate_axial); };
    const auto p = [&](const float axial, const float index_squared) {
        return Optical_amplitude<T>{axial * substrate_squared.real, axial * substrate_squared.imaginary}.reflected_from(
            {index_squared * substrate_axial.real, index_squared * substrate_axial.imaginary});
    };
    const T bare = 0.5F * (s(incidence).power() + p(incidence, 1.0F).power());
    const auto coated = [&] {
        const float front_s = safe_div(incidence - film_axial, incidence + film_axial);
        const float front_p = safe_div(incidence * film_index_squared - film_axial, incidence * film_index_squared + film_axial);
        const Optical_amplitude<T> back_s = s(film_axial);
        const Optical_amplitude<T> back_p = p(film_axial, film_index_squared);
        const float path = 2.0F * film.x * film_axial;
        const auto band = [&](const uint i, const float wavelength) {
            const float4 sample = optical_bands[i];
            const float turns = path / wavelength;
            const float spread = math_tau * turns * (sample.a / wavelength);
            const float coherence = metal::exp(-0.5F * spread * spread);
            const float fourth = coherence * coherence * coherence * coherence;
            const float2 phase = coherence > 0.0F ? bearing(math_tau * metal::precise::fmod(turns, 1.0F)) : float2(0.0F);
            const auto reflected = [&](const float front, const Optical_amplitude<T> back) {
                const T back_power = metal::saturate(back.power());
                const T round_trip = front * front * back_power;
                const T real = front * (back.real * phase.x - back.imaginary * phase.y);
                const T imaginary = front * (back.real * phase.y + back.imaginary * phase.x);
                const T monochromatic = safe_div(1.0F - round_trip, metal::fma(1.0F + real, 1.0F + real, imaginary * imaginary));
                const T first = -2.0F * real;
                const T second = metal::fma(first, first, -2.0F * round_trip);
                const T averaged = 1.0F + first * coherence + second * fourth + (monochromatic - 1.0F - first - second) * (fourth * fourth * coherence);
                const T transmission = (1.0F - front * front) * (1.0F - back_power) / metal::max(1.0F - round_trip, FLT_EPSILON);
                return metal::saturate(metal::fma(-transmission, averaged, 1.0F));
            };
            return sample.rgb * float3(response(0.5F * (reflected(front_s, back_s) + reflected(front_p, back_p)), bare));
        };
        return integrate_bands(band, metal::make_integer_sequence<uint, optical_band_count>{});
    };
    return film.x == 0.0F || film.y == 1.0F ? float3(response(bare, bare)) : coated();
}

template <typename T>
static inline auto film_interface_reflectance(const float cosine, const float2 film, const T index, const T extinction, const T baseline) -> float3 {
    return film_reflectance(cosine, film, index, extinction, [&](const T coated, const T bare) {
        const T change = coated - bare;
        const auto increased = change >= 0.0F;
        const T headroom = metal::select(bare, 1.0F - bare, increased);
        const T available = metal::select(baseline, 1.0F - baseline, increased);
        return metal::saturate(baseline + available * metal::clamp(safe_div(change, headroom), T(-1.0F), T(1.0F)));
    });
}

// --- [LENSES]

static inline auto relative_illumination(const float axial_squared, const float transverse_squared) -> float {
    const float cosine_squared = safe_div(axial_squared, axial_squared + transverse_squared);
    return cosine_squared * cosine_squared;
}

static inline auto convex_lens_surface(const Rounded_lens lens, const Field_contour contour, const float pixel_width) -> Optical_surface {
    const float bezel = metal::max3(lens.corner_radius, 0.25F * metal::min(lens.half_size.x, lens.half_size.y), 0.75F * pixel_width);
    const float rise = metal::saturate(1.0F + contour.distance / bezel);
    const float edge = rise * rise * (3.0F - 2.0F * rise);
    const float shoulder = metal::sqrt((1.0F + 2.0F * rise) * (1.0F + edge));
    const float slope = contour.distance < 0.0F ? 6.0F * lens.thickness * rise * edge / (bezel * shoulder) : 0.0F;
    return {metal::normalize(float3(slope * contour.slope, 1.0F)), lens.thickness * (1.0F - rise) * shoulder};
}

static inline auto optical_refraction_position(const float2 position, const Optical_refraction optics, const float ior) -> float2 {
    return ior > 1.0F ? position + metal::refract(float3(0.0F, 0.0F, -1.0F), float3(optics.normal), 1.0F / ior).xy * optics.depth : position;
}

template <typename Ray>
static inline auto spectral_refraction(const Ray ray, const Optical_spectrum spectrum) -> float4 {
    const auto dispersed = [&] {
        const Sellmeier_coefficients coefficients = sellmeier_coefficients(spectrum.material);
        const float reference = sellmeier_ior(coefficients, optical_reference_wavelength_um);
        constexpr float share = 1.0F / float(optical_band_count);
        const auto tap = [&](const uint band, const float wavelength) __attribute__((always_inline)) {
            const float3 weight = optical_bands[band].rgb;
            const float ior = metal::fma(spectrum.dispersion, sellmeier_ior(coefficients, wavelength) - reference, spectrum.base_ior);
            const float4 color = ray(ior);
            const float3 light = color.rgb * weight;
            const bool additive = color.a == 0.0F;
            return metal::float3x4(float4(additive ? float3(0.0F) : light, color.a * share), float4(color.a * weight, 0.0F), float4(additive ? light : float3(0.0F), 0.0F));
        };
        const metal::float3x4 integrated = integrate_bands(tap, metal::make_integer_sequence<uint, optical_band_count>{});
        const float4 weighted = integrated[0];
        const float3 emission = integrated[2].rgb;
        const float3 scale = safe_div(float3(weighted.a), integrated[1].rgb);
        return float4(metal::fma(weighted.rgb, scale, emission), weighted.a);
    };
    return spectrum.dispersion != 0.0F ? dispersed() : ray(spectrum.base_ior);
}

template <typename Sampler>
static inline auto spectral_refraction(const Sampler sample, const float2 position, const Optical_refraction optics) -> float4 {
    const auto ray = [&](const float ior) __attribute__((always_inline)) { return float4(sample(optical_refraction_position(position, optics, ior))); };
    return spectral_refraction(ray, {optics.material, optics.base_ior, optics.dispersion});
}

template <typename Sampler>
static inline auto planar_lens_refraction(const Sampler sample, const float2 position, const half4 base, const Optical_surface surface, const Optical_spectrum spectrum) -> half4 {
    const auto ray = [&](const float ior) __attribute__((always_inline)) -> float4 {
        constexpr float3 view_normal(0.0F, 0.0F, 1.0F);
        const float index = metal::max(ior, 1.0F);
        const float3 inside = metal::refract(-view_normal, surface.normal, 1.0F / index);
        const float transmission = (1.0F - dielectric_fresnel(surface.normal.z, index)) * (1.0F - dielectric_fresnel(-inside.z, 1.0F, index));
        const auto escaped = [&] {
            const float2 slope = inside.xy / -inside.z;
            return metal::mix(float4(base), float4(sample(position + surface.height * slope)), transmission);
        };
        return transmission > 0.0F && index > 1.0F ? escaped() : float4(base);
    };
    return surface.height > 0.0F && metal::any(surface.normal.xy != 0.0F) ? half4(spectral_refraction(ray, spectrum)) : base;
}

template <typename Sampler>
static inline auto optical_frost(const Sampler sample, const float2 position, const float radius) -> float4 {
    const auto quarter = [&](const float2 heading) __attribute__((always_inline)) {
        const metal::float2x2 axes = rotation(heading);
        const auto tap = [&](const float x, const float y) __attribute__((always_inline)) { return float4(sample(position + axes * float2(x, y))); };
        return 8.0F * tap(2.0F, 0.0F) + 10.0F * tap(1.0F, 1.0F) + 2.0F * tap(2.0F, 2.0F) + tap(3.0F, 1.0F) + tap(1.0F, 3.0F);
    };
    const float2 reach = float2(0.5F * (radius + metal::min(radius, 1.0F)), 0.0F);
    const float4 center = float4(sample(position));
    return radius > 0.0F ? (8.0F * center + quarter(reach.xy) + quarter(reach.yx) + quarter(-reach.xy) + quarter(-reach.yx)) * (1.0F / 96.0F) : center;
}

// --- [HIGHLIGHTS]

static inline auto optical_highlight(const half4 base, const half3 light, const float strength) -> half4 {
    const half3 intensity = half3(metal::saturate(float3(light) * strength));
    return half4(metal::fma(metal::max(base.a - base.rgb, 0.0H), intensity, base.rgb), base.a);
}

template <typename T>
static inline auto foil_interference(const T phase, const T shift) -> metal::vec<T, 3> {
    const metal::vec<T, 3> wave = metal::cospi(phase + shift + metal::vec<T, 3>(T(0.0F), T(1.0F / 3.0F), T(2.0F / 3.0F)));
    return wave * wave;
}

static inline auto specular_sweep_band(const float2 uv, const float2 direction, const float progress, const float width) -> float {
    const float proj = metal::dot(uv - 0.5F, safe_normalize(direction));
    const float center = metal::mix(-1.0F, 1.0F, progress);
    const float dist = metal::abs(proj - center);
    return 1.0F - metal::smoothstep(0.0F, metal::max(width, FLT_MIN), dist);
}

static inline auto optical_diagonal_band(const float2 local, const float2 half_size, const float3 angle_width_radius) -> float {
    const float min_side = metal::min(half_size.x, half_size.y);
    const float2 axis = metal::max(half_size - half_size.yx, 0.0F);
    const float2 spine = metal::clamp(local, -axis, axis);
    const float2 delta = metal::abs(local) - axis;
    const float cap = metal::max(min_side - metal::max(angle_width_radius.z, 0.0F), 0.0F);
    const float branch = metal::clamp(0.5F * (delta.x + delta.y), 0.0F, cap);
    const float2 diagonal = metal::copysign(axis + branch, local);
    const float2 from_spine = local - spine;
    const float2 from_diagonal = local - diagonal;
    const float2 offset = metal::length_squared(from_spine) <= metal::length_squared(from_diagonal) ? from_spine : from_diagonal;
    const float2 sweep = bearing(angle_width_radius.x);
    const float2 uv = offset / metal::max(2.0F * min_side, 1.0F) + 0.5F;
    return specular_sweep_band(uv, sweep, 0.5F, angle_width_radius.y);
}

#endif
