#pragma once

#include "primitives.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct metal_brdf_parameters {
    packed_float3 base_color;
    float roughness;
    float metalness;
    float anisotropy;
    float clear_coat;
    float coat_roughness;
    float sheen;
    float film_thickness;
    float film_ior;
    float substrate_ior;
    float film_strength;
    uint32_t reserved;
} metal_brdf_parameters;

static_assert(sizeof(metal_brdf_parameters) == 56U && alignof(metal_brdf_parameters) == 4U);
static_assert(__builtin_offsetof(metal_brdf_parameters, base_color) == 0U && __builtin_offsetof(metal_brdf_parameters, roughness) == 12U);
static_assert(__builtin_offsetof(metal_brdf_parameters, reserved) == 52U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "optics.h"

namespace shading {

struct Brdf_lobes {
    metal::float3x3 frame;
    float3 view;
    float3 conductor_f0;
    float3 diffuse;
    float3 cloth;
    float4 film;
    float2 width_squared;
    float dielectric_f0;
    float metalness;
    float sheen;
    float cloth_exponent;
    float coat;
    float coat_width_squared;
};

static inline auto thin_film_reflectance(const float angle, const float3 optical) -> float3 {
    const float cosine = metal::saturate(angle);
    const float film_index = metal::max(1.001F, optical.y);
    const float substrate_index = metal::max(1.001F, optical.z);
    const float sine_squared = 1.0F - cosine * cosine;
    const float film_cosine = metal::sqrt(1.0F - sine_squared / (film_index * film_index));
    const float base_cosine = metal::sqrt(1.0F - sine_squared / (substrate_index * substrate_index));
    const float2 front = float2(cosine, film_index * cosine);
    const float2 film = float2(film_index * film_cosine, film_cosine);
    const float2 back = float2(substrate_index * base_cosine, film_index * base_cosine);
    const float2 boundary = float2(film.x, substrate_index * film_cosine);
    const float2 first = (front - film) / (front + film);
    const float2 second = (boundary - back) / (boundary + back);
    const float2 sum_squared = first * first + second * second;
    const float2 product = first * second;
    const float path = 2.0F * film_index * optical.x * film_cosine;
    const auto wavelength = [&](const uint band) {
        const float lambda = optical_cie_d65_lambdas[band];
        const float sigma = 2.0F * M_PI_F * path * optical_bandwidths[band] / (lambda * lambda);
        const float phase = 2.0F * metal::fast::exp(-0.5F * sigma * sigma) * metal::fast::cospi(2.0F * path / lambda);
        const float2 power = metal::saturate((sum_squared + product * phase) / (1.0F + product * product + product * phase));
        return optical_cie_d65_weights[band] * (0.5F * (power.x + power.y));
    };
    return integrate_bands(wavelength, metal::make_integer_sequence<uint, optical_band_count>{});
}

static inline auto ggx_normal_distribution(const float3 half_vector, const float2 roughness) -> float {
    const float3 stretched = half_vector / float3(roughness, 1.0F);
    const float quadratic = metal::dot(stretched, stretched);
    return half_vector.z > 0.0F ? M_1_PI_F / (roughness.x * roughness.y * quadratic * quadratic) : 0.0F;
}

static inline auto ggx_smith_visibility(const float3 view, const float3 light, const float2 alpha) -> float {
    const float first = light.z * metal::fast::length(view * float3(alpha, 1.0F));
    const float second = metal::max(view.z, 0.0F) * metal::fast::length(light * float3(alpha, 1.0F));
    return 0.5F / metal::max(first + second, 1e-5F);
}

static inline auto ggx_isotropic_lobe(const float3 normal, const float3 view, const float3 base, const float roughness, const float4 source) -> float3 {
#pragma METAL fp math_mode(safe)
    const float3 light = safe_normalize(source.xyz);
    const float n_dot_l = metal::dot(normal, light);
    const auto lit = [&]() -> float3 {
        const float3 half_vec = safe_normalize(view + light);
        const float n_dot_v = metal::max(metal::dot(normal, view), 1e-4F);
        const float n_dot_h = metal::saturate(metal::dot(normal, half_vec));
        const float v_dot_h = metal::saturate(metal::dot(view, half_vec));
        const float alpha = metal::max(0.02F, roughness * roughness);
        const float broad = metal::min(metal::fast::sqrt(alpha * alpha + source.w * source.w), 1.0F);
        const float a2 = broad * broad;
        const float denom = n_dot_h * n_dot_h * (a2 - 1.0F) + 1.0F;
        const float ndf = a2 * M_1_PI_F / metal::max(denom * denom, 1e-5F);
        const float vis = 0.5F / metal::max(n_dot_l * metal::fast::sqrt(n_dot_v * n_dot_v * (1.0F - a2) + a2) + n_dot_v * metal::fast::sqrt(n_dot_l * n_dot_l * (1.0F - a2) + a2), 1e-5F);
        const float3 fresnel = fresnel_schlick(v_dot_h, float3(0.04F));
        const float3 diffuse = base * M_1_PI_F * (1.0F - fresnel);
        return (diffuse + fresnel * (ndf * vis)) * metal::min(n_dot_l, 1.0F);
    };
    return n_dot_l > 0.0F ? lit() : float3(0.0F);
}

static inline auto make_brdf_lobes(const float3 normal, const float3 tangent, const float3 view, const metal_brdf_parameters material, const float dielectric_f0 = 0.04F) -> Brdf_lobes {
    const metal::float3x3 frame = metal::float3x3(tangent, metal::cross(normal, tangent), normal);
    const float alpha = metal::max(0.0025F, material.roughness * material.roughness);
    const float aspect = metal::sqrt(1.0F - 0.9F * metal::abs(material.anisotropy));
    const float2 stretched = material.anisotropy >= 0.0F ? float2(alpha / aspect, alpha * aspect) : float2(alpha * aspect, alpha / aspect);
    const float cloth_alpha = metal::max(0.2F, material.roughness);
    const float3 base(material.base_color);
    const float metalness = metal::saturate(material.metalness);
    const float sheen = metal::saturate(material.sheen);
    const float coat_alpha = metal::max(0.0025F, material.coat_roughness * material.coat_roughness);
    return {
        frame,
        view * frame,
        metal::saturate(base),
        base * ((1.0F - metalness) * M_1_PI_F),
        metal::sqrt(metal::saturate(base)) * (sheen * (2.0F + 1.0F / cloth_alpha) * (0.5F * M_1_PI_F)),
        float4(material.film_thickness, material.film_ior, material.substrate_ior, material.film_strength),
        stretched * stretched,
        dielectric_f0,
        metalness,
        sheen,
        0.5F / cloth_alpha,
        metal::saturate(material.clear_coat),
        coat_alpha * coat_alpha
    };
}

template <typename T>
static inline auto film_adjusted_fresnel(const Brdf_lobes surface, const float cosine, const T f0, const T index, const T extinction) -> float3 {
    const T bare = fresnel_schlick(cosine, f0);
    return surface.film.w > 0.0F && surface.film.x > 0.0F && surface.film.y > 1.0F
               ? metal::mix(float3(bare), film_interface_reflectance(cosine, surface.film.xy, index, extinction, bare), surface.film.w)
               : float3(bare);
}

static inline auto dielectric_reflection(const Brdf_lobes surface, const float cosine) -> float3 {
    return film_adjusted_fresnel(surface, cosine, surface.dielectric_f0, metal::max(surface.film.z, 1.0F), 0.0F);
}

static inline auto base_reflection(const Brdf_lobes surface, const float cosine, const float3 dielectric) -> float3 {
    const auto conductor = [&] {
        const float3 f0 = surface.conductor_f0;
        const float3 extinction = metal::sqrt(4.0F * f0 / metal::max(1.0F - f0, FLT_EPSILON));
        return film_adjusted_fresnel(surface, cosine, f0, float3(1.0F), extinction);
    };
    return surface.metalness > 0.0F ? metal::mix(dielectric, conductor(), surface.metalness) : dielectric;
}

static inline auto coat_reflection(const float cosine) -> float { return fresnel_schlick(cosine, 0.04F); }

static inline auto substrate_throughput(const Brdf_lobes surface, const float light_cosine) -> float {
    return metal::mix(1.0F, (1.0F - coat_reflection(surface.view.z)) * (1.0F - coat_reflection(light_cosine)), surface.coat);
}

static inline auto cloth_throughput(const Brdf_lobes surface, const float light_cosine) -> float {
    const float grazing = metal::saturate(1.0F - metal::min(surface.view.z, light_cosine));
    return 1.0F - surface.sheen * grazing * grazing;
}

static inline auto cloth_reflection(const Brdf_lobes surface, const float light_cosine, const float half_cosine) -> float3 {
    const float visibility = 4.0F * (light_cosine + surface.view.z - light_cosine * surface.view.z);
    return surface.sheen > 0.0F ? surface.cloth * metal::fast::powr(metal::saturate(1.0F - half_cosine * half_cosine), surface.cloth_exponent) / metal::max(visibility, FLT_EPSILON) : float3(0.0F);
}

static inline auto evaluate_brdf_lobe(const Brdf_lobes surface, const float4 source) -> float3 {
    const float3 view = surface.view;
    const float3 light = safe_normalize(source.xyz) * surface.frame;
    const auto facing = [&] {
        const float3 half_vector = safe_normalize(view + light);
        const float vo_h = metal::saturate(metal::dot(view, half_vector));
        const float3 dielectric = surface.metalness < 1.0F ? dielectric_reflection(surface, vo_h) : float3(0.0F);
        const auto specular = [&](const float3 reflectance, const float2 width_squared) {
            const float2 alpha = metal::min(metal::sqrt(width_squared + source.w * source.w), 1.0F);
            return reflectance * (ggx_normal_distribution(half_vector, alpha) * ggx_smith_visibility(view, light, alpha));
        };
        const float3 base = surface.diffuse * (1.0F - dielectric) + specular(base_reflection(surface, vo_h, dielectric), surface.width_squared);
        const float3 coat = surface.coat > 0.0F ? specular(float3(surface.coat * coat_reflection(vo_h)), float2(surface.coat_width_squared)) : float3(0.0F);
        const float3 reflected = cloth_reflection(surface, light.z, half_vector.z) + cloth_throughput(surface, light.z) * (coat + substrate_throughput(surface, light.z) * base);
        return reflected * metal::min(light.z, 1.0F);
    };
    return light.z > 0.0F && view.z > 0.0F ? facing() : float3(0.0F);
}

template <typename Integrand>
static inline auto hemisphere_quadrature(const Integrand sample) -> float3 {
    constexpr uint sectors = 4U;
    constexpr uint rings = 2U;
    const auto tap = [&](const uint i) {
        const float ring = float(i / sectors);
        const float angle = (2.0F * M_PI_F / float(sectors)) * (float(i % sectors) + ring / float(rings));
        return sample(bearing(angle), (ring + 0.5F) / float(rings));
    };
    return integrate_bands(tap, metal::make_integer_sequence<uint, sectors * rings>{}) / float(sectors * rings);
}

template <typename Radiance>
static inline auto environment_brdf_lobe(const Brdf_lobes surface, const Radiance incoming) -> float3 {
    const float3 view = surface.view;
    const auto reflected = [&] {
        const auto incident = [&](const float3 light) { return incoming(surface.frame * light); };
        const auto microsurface = [&](const float2 alpha, const auto reflectance) {
            const float3 stretched = view * float3(alpha, 1.0F);
            const float length = metal::length(stretched);
            const float3 visible = stretched / length;
            return hemisphere_quadrature([&](const float2 azimuth, const float fraction) {
                const float z = metal::fma(-fraction, 1.0F + visible.z, 1.0F);
                const float3 cap(azimuth * metal::sqrt(metal::saturate(1.0F - z * z)), z);
                const float3 half_vector = safe_normalize((cap + visible) * float3(alpha, 1.0F));
                const float vo_h = metal::saturate(metal::dot(view, half_vector));
                const float3 light = metal::reflect(-view, half_vector);
                const auto lit = [&] {
                    const float visibility = 2.0F * light.z * (view.z + length) * ggx_smith_visibility(view, light, alpha);
                    return incident(light) * reflectance(light.z, vo_h) * (visibility * cloth_throughput(surface, light.z));
                };
                return light.z > 0.0F ? lit() : float3(0.0F);
            });
        };
        const auto diffuse = [&] {
            return hemisphere_quadrature([&](const float2 azimuth, const float fraction) {
                const float3 light(azimuth * metal::sqrt(fraction), metal::sqrt(1.0F - fraction));
                const float3 half_vector = safe_normalize(view + light);
                const float cosine = metal::saturate(metal::dot(view, half_vector));
                const float3 body = surface.metalness < 1.0F ? surface.diffuse * (1.0F - dielectric_reflection(surface, cosine)) : float3(0.0F);
                return (M_PI_F * incident(light)) * (cloth_reflection(surface, light.z, half_vector.z) + cloth_throughput(surface, light.z) * substrate_throughput(surface, light.z) * body);
            });
        };
        const float3 body = microsurface(metal::min(metal::sqrt(surface.width_squared), 1.0F), [&](const float light_cosine, const float half_cosine) {
            const float3 dielectric = surface.metalness < 1.0F ? dielectric_reflection(surface, half_cosine) : float3(0.0F);
            return substrate_throughput(surface, light_cosine) * base_reflection(surface, half_cosine, dielectric);
        });
        const auto coated = [&] {
            return microsurface(float2(metal::sqrt(surface.coat_width_squared)), [&](const float, const float half_cosine) { return float3(surface.coat * coat_reflection(half_cosine)); });
        };
        const float3 diffuse_and_cloth = surface.metalness < 1.0F || surface.sheen > 0.0F ? diffuse() : float3(0.0F);
        return body + diffuse_and_cloth + (surface.coat > 0.0F ? coated() : float3(0.0F));
    };
    return view.z > 0.0F ? reflected() : float3(0.0F);
}

}

#endif
