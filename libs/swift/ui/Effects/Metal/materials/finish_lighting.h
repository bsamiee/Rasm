#pragma once

#include "graphics/shading/optics.h"
#include "materials/surface_words.h"

// --- [MODELS] ----------------------------------------------------------------------------

struct Surface_material {
    float4 color;
    float height;
    float2 grain;
    float roughness;
    float metalness;
    float sheen;
    float anisotropy_weight;
};

struct Surface_lighting {
    float3 normal;
    float3 tangent;
    float3 base;
    float3 view;
    float roughness;
    float metalness;
    float anisotropy;
    float coat;
    float coat_roughness;
    float sheen;
    float film_thickness;
    float film_index;
    float substrate_index;
    float film_weight;
};

// --- [CONSTANTS] -------------------------------------------------------------------------

constexpr constant float film_bandwidths[] = {0.041F, 0.040F, 0.041F, 0.043F, 0.045F};
constexpr constant float film_coherence[] = {
    1.000000F,
    0.988813F,
    0.955997F,
    0.903707F,
    0.835270F,
    0.754840F,
    0.666977F,
    0.576229F,
    0.486752F,
    0.402021F,
    0.324652F,
    0.256340F,
    0.197899F,
    0.149382F,
    0.110251F,
    0.079560F,
    0.056135F,
    0.038726F,
    0.026121F,
    0.017227F,
    0.011109F,
    0.007008F,
    0.004318F,
    0.002604F,
    0.001534F,
    0.000884F,
    0.000498F,
    0.000274F,
    0.000148F,
    0.000078F,
    0.000040F,
    0.000020F,
    0.000000F,
};

// --- [OPERATIONS] ------------------------------------------------------------------------

// --- [INTERFERENCE]

static inline auto film_reflectance(const float angle, const float3 optical) -> float3 {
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
        const float sigma = 2.0F * M_PI_F * path * film_bandwidths[band] / (lambda * lambda);
        const float entry = metal::clamp(sigma / 0.15F, 0.0F, 32.0F);
        const uint lo = uint(entry);
        const float contrast = metal::mix(film_coherence[lo], film_coherence[metal::min(lo + 1U, 32U)], metal::fract(entry));
        const float phase = 2.0F * contrast * metal::fast::cospi(2.0F * path / lambda);
        const float2 power = metal::saturate((sum_squared + product * phase) / (1.0F + product * product + product * phase));
        return optical_cie_d65_weights[band] * (0.5F * (power.x + power.y));
    };
    return wavelength(0U) + wavelength(1U) + wavelength(2U) + wavelength(3U) + wavelength(4U);
}

// --- [MICROFACETS]

static inline auto normal_distribution(const float3 half_vector, const float2 roughness) -> float {
    const float3 stretched = half_vector / float3(roughness, 1.0F);
    const float q = metal::dot(stretched, stretched);
    return half_vector.z > 0.0F ? M_1_PI_F / (roughness.x * roughness.y * q * q) : 0.0F;
}

static inline auto visible_distribution(const float3 view, const float3 light, const float2 alpha) -> float {
    const float a = light.z * metal::fast::length(view * float3(alpha, 1.0F));
    const float b = view.z * metal::fast::length(light * float3(alpha, 1.0F));
    return 0.5F / metal::max(a + b, 1e-5F);
}

static inline auto lit_lobe(const Surface_lighting frame, const float4 source) -> float3 {
    const float3 light = safe_normalize(source.xyz);
    const float3 normal = frame.normal;
    const float3 tangent = frame.tangent;
    const float3 bitangent = metal::cross(normal, tangent);
    const auto local = [&](const float3 vector) { return float3(metal::dot(vector, tangent), metal::dot(vector, bitangent), metal::dot(vector, normal)); };
    const float3 view = local(frame.view);
    const float3 lit = local(light);
    const float3 half_vector = safe_normalize(view + lit);
    const float no_l = metal::saturate(lit.z);
    const float no_v = metal::saturate(view.z);
    const float vo_h = metal::saturate(metal::dot(view, half_vector));
    const float alpha = metal::max(0.0025F, frame.roughness * frame.roughness);
    const float aspect = metal::sqrt(1.0F - 0.9F * metal::abs(frame.anisotropy));
    const float2 stretched = frame.anisotropy >= 0.0F ? float2(alpha / aspect, alpha * aspect) : float2(alpha * aspect, alpha / aspect);
    const float2 broad = metal::min(metal::sqrt(stretched * stretched + source.w * source.w), 1.0F);
    const float3 f0 = metal::mix(float3(0.04F), frame.base, frame.metalness);
    const float reflectance = fresnel_schlick(vo_h, 0.0F);
    const float3 fresnel = metal::mix(f0, 1.0F, reflectance);
    const float3 film = frame.film_weight > 0.0F ? film_reflectance(vo_h, float3(frame.film_thickness, frame.film_index, frame.substrate_index)) : fresnel;
    const float3 reflected = metal::mix(fresnel, film, frame.film_weight);
    const float3 diffuse = frame.base * (1.0F - frame.metalness) * (1.0F - reflected) * M_1_PI_F;
    const float3 specular = reflected * normal_distribution(half_vector, broad) * visible_distribution(view, lit, broad);
    const float cloth_alpha = metal::max(0.2F, frame.roughness);
    const float sheen = frame.sheen * (2.0F + 1.0F / cloth_alpha) * (0.5F * M_1_PI_F) * metal::fast::powr(metal::max(1e-5F, 1.0F - half_vector.z * half_vector.z), 0.5F / cloth_alpha)
                        / metal::max(4.0F * (no_l + no_v - no_l * no_v), 1e-4F);
    const float coat_fresnel = frame.coat * fresnel_schlick(vo_h, 0.04F);
    const float2 coat_width = float2(metal::max(0.0025F, frame.coat_roughness * frame.coat_roughness + source.w * source.w));
    const float coat = coat_fresnel * normal_distribution(half_vector, coat_width) * visible_distribution(view, lit, coat_width);
    return (coat + (diffuse + specular + sheen * metal::sqrt(metal::max(frame.base, 0.0F))) * (1.0F - coat_fresnel)) * no_l;
}

// --- [STUDIO]

static inline auto studio_environment(const float3 bearing, const float2 roughness_level) -> float3 {
    const float width = roughness_level.x * roughness_level.x;
    const float sky = 0.25F + 0.75F * metal::smoothstep(-0.75F, 0.75F, bearing.y);
    const float edge = metal::fast::exp(-metal::abs(bearing.y + 0.18F) / (0.12F + width));
    const float strip = metal::fast::exp(-metal::abs(bearing.x + 0.37F) / (0.11F + width)) * metal::smoothstep(-0.45F, 0.3F, bearing.y);
    return roughness_level.y * (sky * float3(0.39F, 0.47F, 0.59F) + edge * float3(0.56F, 0.42F, 0.30F) + strip * 0.85F);
}

static inline auto shade_finish(const Surface_lighting surface, const Surface_words words, const uint first_light) -> float3 {
    const float4 environment = words[first_light];
    const float3 reflected = metal::reflect(-surface.view, surface.normal);
    const float facing = metal::saturate(metal::dot(surface.view, surface.normal));
    const float fresnel = fresnel_schlick(facing, 0.04F);
    const float3 specular = metal::mix(float3(fresnel), surface.base, surface.metalness);
    const float3 ambient = surface.base * ((1.0F - surface.metalness) * environment.x) + studio_environment(reflected, float2(surface.roughness, environment.x)) * specular;
    const auto lights = [&](const auto& self, const float3 sum, const uint index) -> float3 {
        const uint pair = first_light + 1U + 2U * index;
        return index < uint(environment.y) ? self(self, sum + lit_lobe(surface, words[pair]) * words[pair + 1U].rgb, index + 1U) : sum;
    };
    return surface.normal.z > -1.0F ? lights(lights, ambient, 0U) : ambient;
}

static inline auto finish_color(const Surface_material sample, const float3 normal, const float variance, const Surface_words words) -> float3 {
    const float4 surface = words[8];
    const float4 film = words[9];
    const float3 across = float3(sample.grain, 0.0F);
    const float3 projected = across - normal * metal::dot(across, normal);
    const float3 fallback = metal::cross(normal, float3(0.0F, 1.0F, 0.0F));
    const float3 tangent = safe_normalize(metal::length_squared(projected) > 1e-6F ? projected : fallback);
    const float roughness = metal::saturate(metal::sqrt(sample.roughness * sample.roughness + variance));
    const Surface_lighting lighting{
        normal,
        tangent,
        sample.color.rgb,
        float3(0.0F, 0.0F, 1.0F),
        roughness,
        sample.metalness,
        surface.x * sample.anisotropy_weight,
        surface.y,
        surface.z,
        sample.sheen,
        film.x,
        film.y,
        film.z,
        film.w,
    };
    return shade_finish(lighting, words, 10U);
}
