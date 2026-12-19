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

constexpr constant float brdf_film_bandwidths[optical_band_count] = {0.041F, 0.040F, 0.041F, 0.043F, 0.045F};

struct Brdf_lobes {
    metal::float3x3 frame;
    float3 view;
    float3 f0;
    float3 diffuse;
    float3 cloth;
    float4 film;
    float2 width_squared;
    float cloth_exponent;
    float coat;
    float coat_alpha;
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
        const float sigma = 2.0F * M_PI_F * path * brdf_film_bandwidths[band] / (lambda * lambda);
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
    const float3 base = float3(material.base_color);
    return {
        frame,
        view * frame,
        metal::mix(float3(dielectric_f0), base, material.metalness),
        base * ((1.0F - material.metalness) * M_1_PI_F),
        metal::sqrt(metal::max(base, 0.0F)) * (material.sheen * (2.0F + 1.0F / cloth_alpha) * (0.5F * M_1_PI_F)),
        float4(material.film_thickness, material.film_ior, material.substrate_ior, material.film_strength),
        stretched * stretched,
        0.5F / cloth_alpha,
        material.clear_coat,
        material.coat_roughness * material.coat_roughness
    };
}

static inline auto evaluate_brdf_lobe(const Brdf_lobes surface, const float4 source) -> float3 {
    const float3 light = safe_normalize(source.xyz) * surface.frame;
    const auto facing = [&]() -> float3 {
        const float3 view = surface.view;
        const float3 half_vector = safe_normalize(view + light);
        const float no_v = metal::saturate(view.z);
        const float vo_h = metal::saturate(metal::dot(view, half_vector));
        const float2 broad = metal::min(metal::sqrt(surface.width_squared + source.w * source.w), 1.0F);
        const float3 fresnel = fresnel_schlick(vo_h, surface.f0);
        const float3 reflected = surface.film.w > 0.0F ? metal::mix(fresnel, thin_film_reflectance(vo_h, surface.film.xyz), surface.film.w) : fresnel;
        const float3 body = surface.diffuse * (1.0F - reflected) + reflected * ggx_normal_distribution(half_vector, broad) * ggx_smith_visibility(view, light, broad);
        const auto draped = [&]() -> float3 {
            return surface.cloth * metal::fast::powr(metal::max(1e-5F, 1.0F - half_vector.z * half_vector.z), surface.cloth_exponent) / metal::max(4.0F * (light.z + no_v - light.z * no_v), 1e-4F);
        };
        const float3 clothed = metal::any(surface.cloth > 0.0F) ? body + draped() : body;
        const auto coated = [&]() -> float3 {
            const float coat_fresnel = surface.coat * fresnel_schlick(vo_h, 0.04F);
            const float2 coat_width = float2(metal::max(0.0025F, surface.coat_alpha + source.w * source.w));
            return coat_fresnel * ggx_normal_distribution(half_vector, coat_width) * ggx_smith_visibility(view, light, coat_width) + clothed * (1.0F - coat_fresnel);
        };
        return (surface.coat > 0.0F ? coated() : clothed) * metal::min(light.z, 1.0F);
    };
    return light.z > 0.0F ? facing() : float3(0.0F);
}

}

#endif
