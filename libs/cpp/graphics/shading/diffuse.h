#pragma once

#ifdef __METAL_VERSION__
#include "numerics/rational.h"
#include "primitives.h"

namespace shading {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float fujii_flattening = 0.5F - 2.0F * M_1_PI_F / 3.0F;
constexpr constant float fujii_mean = 2.0F / 3.0F - 28.0F * M_1_PI_F / 15.0F;
constexpr constant Monomial fujii_retro[]{{0.0571085289F, {1, 0, 0}}, {0.491881867F, {2, 0, 0}}, {-0.332181442F, {3, 0, 0}}, {0.0714429953F, {4, 0, 0}}};
constexpr constant float two_stream_scattering = 0.75F;
constexpr constant float faintest_albedo = 0x1p-12F;
constexpr constant float brightest_color = 1.0F - 0x1p-10F;

// --- [VAN_DE_HULST]

constexpr constant float2 hulst_color(0.139F, 1.17F);
constexpr constant float2 hulst_line(4.09712F, 4.20863F);
constexpr constant float3 hulst_root(9.59217F, 41.6808F, 17.7126F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Rough_diffuse {
    float3 albedo;
    float roughness;

    auto directional(const float cosine) const -> float { return metal::fma(roughness, polynomial(fujii_retro, float3(1.0F - cosine)), 1.0F) / metal::fma(roughness, fujii_flattening, 1.0F); }

    auto operator()(const float3 view, const float3 light) const -> float3 {
        const float scale = 1.0F / metal::fma(roughness, fujii_flattening, 1.0F);
        const float mean = scale * metal::fma(roughness, fujii_mean, 1.0F);
        const float aligned = metal::dot(view.xy, light.xy);
        const float facing = aligned > 0.0F ? aligned / metal::max(view.z, light.z) : aligned;
        const float lost = 1.0F - mean;
        const float3 repeated = albedo * albedo * mean / (1.0F - albedo * lost);
        const float spread = safe_div((1.0F - directional(view.z)) * (1.0F - directional(light.z)), lost);
        return metal::fma(albedo, float3(scale * metal::fma(roughness, facing, 1.0F)), repeated * spread);
    }
};

struct Sheet {
    float3 reflected;
    float3 transmitted;

    friend auto operator+(const Sheet a, const Sheet b) -> Sheet { return {a.reflected + b.reflected, a.transmitted + b.transmitted}; }

    friend auto operator*(const Sheet a, const float3 share) -> Sheet { return {a.reflected * share, a.transmitted * share}; }

    static auto clear(const float3 face, const float3 passed) -> Sheet {
        const float3 entering = 1.0F - face;
        const float3 crossed = entering * entering * passed / metal::max(1.0F - face * face * passed * passed, FLT_EPSILON);
        return {face + crossed * face * passed, crossed};
    }
};

struct Scattering_body {
    float3 extinction;
    float3 albedo;
    float asymmetry;

    auto sheet(const float thickness) const -> Sheet {
        const float forward = metal::min(asymmetry, 1.0F - faintest_albedo);
        const float3 scattered = metal::max(albedo, faintest_albedo);
        const float3 similarity = metal::sqrt((1.0F - scattered) / (1.0F - forward * scattered));
        const float3 deep = metal::min((1.0F - similarity) * (1.0F - hulst_color.x * similarity) / (1.0F + hulst_color.y * similarity), brightest_color);
        const float3 squared = deep * deep;
        const float3 optical_depth = two_stream_scattering * (1.0F - forward) * scattered * extinction * thickness;
        const float3 decay = metal::exp((squared - 1.0F) / (2.0F * deep) * optical_depth);
        const float3 remaining = 1.0F / (1.0F - squared * decay * decay);
        return {deep * (1.0F - decay * decay) * remaining, (1.0F - squared) * decay * remaining};
    }

    auto leaf() const -> Sheet { return Sheet{float3(0.5F * (1.0F - asymmetry)), float3(0.5F * (1.0F + asymmetry))}; }

    auto cloud(const float thickness, const float slant) const -> Sheet { return sheet(thickness) * (1.0F - metal::exp(-albedo * extinction * thickness * slant)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto scattering_albedo(const float3 color, const float asymmetry) -> float3 {
    const float3 similarity = hulst_line.x + hulst_line.y * color - metal::sqrt(hulst_root.x + color * (hulst_root.y + hulst_root.z * color));
    const float3 squared = similarity * similarity;
    return metal::saturate((1.0F - squared) / (1.0F - asymmetry * squared));
}

}

#endif
