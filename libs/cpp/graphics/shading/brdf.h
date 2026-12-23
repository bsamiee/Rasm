#pragma once

#include "primitives.h"
#ifdef __METAL_VERSION__
#include "geometry.h"
#include "optics.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace shading {

constexpr constant float dielectric_f0 = 0.04F;

}
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto thin_film_reflectance(const float cosine, const float3 optical) -> float3 {
    return film_reflectance(cosine, float2(optical.x, metal::max(optical.y, 1.0F)), metal::max(optical.z, 1.0F), 0.0F, [](const float coated, const float) { return coated; });
}

static inline auto ggx_normal_distribution(const float3 half_vector, const float2 roughness) -> float {
    const float3 stretched = half_vector / float3(roughness, 1.0F);
    const float quadratic = metal::dot(stretched, stretched);
    return half_vector.z > 0.0F ? M_1_PI_F / (roughness.x * roughness.y * quadratic * quadratic) : 0.0F;
}

static inline auto projected_smith(const float view_cosine, const float view_length, const float3 light, const float2 alpha) -> float {
    const float light_length = metal::length(light * float3(alpha, 1.0F));
    return safe_div(0.5F * light.z, metal::fma(light.z, view_length, view_cosine * light_length));
}

static inline auto make_brdf_lobes(
    const float3 normal, const float3 tangent, const float3 view, const metal_brdf_parameters material, const float reflectance = dielectric_f0, const float minimum_alpha = 0.0025F) -> Brdf_lobes {
    const metal::float3x3 frame = basis(normal, tangent);
    const auto width = [&](const float roughness) { return metal::max(minimum_alpha, roughness * roughness); };
    const float alpha = width(material.roughness);
    const float aspect = metal::sqrt(1.0F - 0.9F * metal::saturate(metal::abs(material.anisotropy)));
    const float2 stretched = material.anisotropy >= 0.0F ? float2(alpha / aspect, alpha * aspect) : float2(alpha * aspect, alpha / aspect);
    const float cloth_alpha = metal::max(0.2F, material.roughness);
    const float3 base(material.base_color);
    const float metalness = metal::saturate(material.metalness);
    const float sheen = metal::saturate(material.sheen);
    const float coat_alpha = width(material.coat_roughness);
    return {
        frame,
        unit(view) * frame,
        metal::saturate(base),
        base * ((1.0F - metalness) * M_1_PI_F),
        metal::sqrt(metal::saturate(base)) * (sheen * (2.0F + 1.0F / cloth_alpha) * (0.5F * M_1_PI_F)),
        float4(material.film_thickness, material.film_ior, material.substrate_ior, metal::saturate(material.film_strength)),
        stretched * stretched,
        metal::saturate(reflectance),
        metalness,
        sheen,
        0.5F / cloth_alpha,
        metal::saturate(material.clear_coat),
        coat_alpha * coat_alpha
    };
}

template <typename T>
static inline auto film_adjusted_fresnel(const float4 film, const float cosine, const T f0, const T index, const bool conductor) -> float3 {
    const T bare = metal::select(T(0.0F), fresnel_schlick(cosine, f0), f0 > 0.0F);
    const auto coated = [&] {
        const T extinction = conductor ? metal::sqrt(4.0F * f0 / metal::max(1.0F - f0, FLT_EPSILON)) : T(0.0F);
        return metal::mix(float3(bare), film_interface_reflectance(cosine, film.xy, index, extinction, bare), film.w);
    };
    return film.w > 0.0F && film.x > 0.0F && film.y > 1.0F ? coated() : float3(bare);
}

static inline auto dielectric_reflection(const Brdf_lobes surface, const float cosine) -> float3 {
    return surface.metalness < 1.0F ? film_adjusted_fresnel(surface.film, cosine, surface.dielectric_f0, metal::max(surface.film.z, 1.0F), false) : float3(0.0F);
}

static inline auto base_reflection(const Brdf_lobes surface, const float cosine, const float3 dielectric) -> float3 {
    return surface.metalness > 0.0F ? metal::mix(dielectric, film_adjusted_fresnel(surface.film, cosine, surface.conductor_f0, float3(1.0F), true), surface.metalness) : dielectric;
}

static inline auto diffuse_throughput(const float view, const float light, const float f0) -> float {
    const float forward = f0 > 0.0F ? 1.0F - fresnel_schlick(view, f0) : 1.0F;
    const float reverse = f0 > 0.0F ? 1.0F - fresnel_schlick(light, f0) : 1.0F;
    const float mean = f0 > 0.0F ? (1.0F - f0) * (20.0F / 21.0F) : 1.0F;
    return safe_div(forward * reverse, mean);
}

static inline auto layer_throughput(const Brdf_lobes surface, const float light) -> float2 {
    const float grazing = metal::saturate(1.0F - metal::min(surface.view.z, light));
    const float below_cloth = 1.0F - surface.sheen * grazing * grazing;
    const float coat_transmission = (1.0F - fresnel_schlick(surface.view.z, dielectric_f0)) * (1.0F - fresnel_schlick(light, dielectric_f0));
    return below_cloth * float2(metal::mix(1.0F, coat_transmission, surface.coat), surface.coat);
}

static inline auto diffuse_and_sheen(const Brdf_lobes surface, const float3 light, const float3 half_vector, const float3 dielectric, const float substrate) -> float3 {
    const float throughput = diffuse_throughput(surface.view.z, light.z, surface.dielectric_f0);
    const float3 body = surface.diffuse * metal::min(float3(throughput), 1.0F - dielectric);
    const float sin_squared = metal::saturate(metal::length_squared(half_vector.xy));
    const float projected = safe_div(0.25F * light.z, metal::fma(-light.z, surface.view.z, light.z + surface.view.z));
    const float3 cloth = surface.sheen > 0.0F ? surface.cloth * (metal::powr(sin_squared, surface.cloth_exponent) * projected) : float3(0.0F);
    return metal::fma(body, float3(substrate * light.z), cloth);
}

static inline auto evaluate_brdf_lobe(const Brdf_lobes surface, const float4 source) -> float3 {
    const float3 view = surface.view;
    const float3 light = unit(source.xyz) * surface.frame;
    const auto facing = [&] {
        const float3 half_vector = safe_normalize(view + light);
        const float vo_h = metal::saturate(metal::dot(view, half_vector));
        const float3 dielectric = dielectric_reflection(surface, vo_h);
        const float2 layers = layer_throughput(surface, light.z);
        const auto specular = [&](const float3 reflectance, const float2 width_squared) {
            const float2 alpha = metal::min(metal::sqrt(width_squared + source.w * source.w), 1.0F);
            const float view_length = metal::length(view * float3(alpha, 1.0F));
            return reflectance * (ggx_normal_distribution(half_vector, alpha) * projected_smith(view.z, view_length, light, alpha));
        };
        const float3 base = specular(layers.x * base_reflection(surface, vo_h, dielectric), surface.width_squared);
        const float3 coat = surface.coat > 0.0F ? specular(float3(layers.y * fresnel_schlick(vo_h, dielectric_f0)), float2(surface.coat_width_squared)) : float3(0.0F);
        return base + coat + diffuse_and_sheen(surface, light, half_vector, dielectric, layers.x);
    };
    return light.z > 0.0F && view.z > 0.0F ? facing() : float3(0.0F);
}

static inline auto ggx_isotropic_lobe(const float3 normal, const float3 view, const float3 base, const float roughness, const float4 source) -> float3 {
    return evaluate_brdf_lobe(make_brdf_lobes(normal, float3(0.0F), view, {.base_color = packed_float3(base), .roughness = roughness}, dielectric_f0, 0.02F), source);
}

template <uint Rings = 2U, typename Integrand, uint... Index>
static inline auto hemisphere_quadrature(const Integrand sample, metal::integer_sequence<uint, Index...>) -> float3 {
    constexpr uint sectors = sizeof...(Index) / Rings;
    const auto tap = [&](const uint index) {
        const float ring = float(index / sectors);
        return sample(bearing(math_tau * (float(index % sectors) + metal::fract(0.5F * ring)) / float(sectors)), (ring + 0.5F) / float(Rings));
    };
    return (... + tap(Index)) / float(sizeof...(Index));
}

template <uint Rings = 2U, uint Sectors = 4U, typename Radiance>
static inline auto environment_brdf_lobe(const Brdf_lobes surface, const Radiance incoming) -> float3 {
    const float3 view = surface.view;
    const auto reflected = [&] {
        constexpr auto samples = metal::make_integer_sequence<uint, Rings * Sectors>{};
        const auto incident = [&](const float3 light) { return incoming(surface.frame * light); };
        const auto microsurface = [&](const float2 width_squared, const auto reflectance) {
            const float2 alpha = metal::min(metal::sqrt(width_squared), 1.0F);
            const float3 stretched = view * float3(alpha, 1.0F);
            const float length = metal::length(stretched);
            const float3 visible = stretched / length;
            return hemisphere_quadrature<Rings>(
                [&](const float2 azimuth, const float fraction) {
                    const float3 cap = cap_direction(azimuth, fraction * (1.0F + visible.z));
                    const float3 half_vector = safe_normalize((cap + visible) * float3(alpha, 1.0F));
                    const float vo_h = metal::saturate(metal::dot(view, half_vector));
                    const float3 light = metal::reflect(-view, half_vector);
                    const auto lit = [&] {
                        const float visibility = 2.0F * (view.z + length) * projected_smith(view.z, length, light, alpha);
                        return incident(light) * reflectance(layer_throughput(surface, light.z), vo_h) * visibility;
                    };
                    return light.z > 0.0F ? lit() : float3(0.0F);
                },
                samples);
        };
        const auto diffuse = [&] {
            return hemisphere_quadrature<Rings>(
                [&](const float2 azimuth, const float fraction) {
                    const float3 light(azimuth * metal::sqrt(fraction), metal::sqrt(1.0F - fraction));
                    const float3 half_vector = safe_normalize(view + light);
                    const float cosine = metal::saturate(metal::dot(view, half_vector));
                    const float3 response = diffuse_and_sheen(surface, light, half_vector, dielectric_reflection(surface, cosine), layer_throughput(surface, light.z).x);
                    return incident(light) * (M_PI_F / light.z) * response;
                },
                samples);
        };
        const float3 body = microsurface(
            surface.width_squared, [&](const float2 layers, const float half_cosine) { return layers.x * base_reflection(surface, half_cosine, dielectric_reflection(surface, half_cosine)); });
        const auto coated = [&] {
            return microsurface(float2(surface.coat_width_squared), [&](const float2 layers, const float half_cosine) { return float3(layers.y * fresnel_schlick(half_cosine, dielectric_f0)); });
        };
        const float3 diffuse_and_cloth = surface.metalness < 1.0F || surface.sheen > 0.0F ? diffuse() : float3(0.0F);
        return body + diffuse_and_cloth + (surface.coat > 0.0F ? coated() : float3(0.0F));
    };
    return view.z > 0.0F ? reflected() : float3(0.0F);
}

}

#endif
