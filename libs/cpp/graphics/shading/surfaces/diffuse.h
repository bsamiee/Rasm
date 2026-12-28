#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"

namespace shading {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float fujii_flattening = 0.5F - 2.0F * M_1_PI_F / 3.0F;
constexpr constant float fujii_mean = 2.0F / 3.0F - 28.0F * M_1_PI_F / 15.0F;
constexpr constant Monomial fujii_retro[]{{0.0571085289F, {1, 0, 0}}, {0.491881867F, {2, 0, 0}}, {-0.332181442F, {3, 0, 0}}, {0.0714429953F, {4, 0, 0}}};
constexpr constant float two_stream_scattering = 0.75F;

// --- [VAN_DE_HULST]

constexpr constant float2 van_de_hulst_coefficients(0.139F, 1.17F);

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
        const float3 returned = face * passed;
        const float3 remaining = entering + face * (1.0F - passed);
        const float3 transmitted = entering * passed * safe_div(entering, remaining) / (1.0F + returned);
        return {metal::fma(transmitted, returned, face), transmitted};
    }
};

template <typename T>
struct Two_flux_layer {
    T absorbed MEANING("Loss of the light on one way through the whole layer");
    T turned MEANING("Light it turns back on that way");
};

struct Scattering_body {
    float3 extinction;
    float3 albedo;
    float asymmetry;

    static auto of(const Sheet light, const float thickness, const float asymmetry) -> Scattering_body;

    static auto through(const float3 color, const float3 transmitted, const float thickness, const float asymmetry) -> Scattering_body;

    auto turned() const -> float3 { return (1.0F - asymmetry) * albedo; }

    auto reduction() const -> float3 {
        const float3 absorbed = 1.0F - albedo;
        const float3 transport = turned() + absorbed;
        const float3 similarity = metal::sqrt(safe_div(absorbed, transport));
        return transport * (1.0F + similarity) * (1.0F + van_de_hulst_coefficients.y * similarity) / (1.0F - van_de_hulst_coefficients.x * similarity);
    }

    auto color() const -> float3 { return safe_div(turned(), reduction(), float3(1.0F)); }

    auto sheet(const float thickness) const -> Sheet {
        const float3 scattered = turned();
        const float3 deep = color();
        const float3 gap = (1.0F - deep) * (1.0F + deep);
        const float3 rate = metal::select(2.0F * (1.0F - albedo), two_stream_scattering * gap * reduction(), scattered > 0.0F);
        const float span = metal::min(thickness, FLT_MAX);
        const float3 transmitted = rate * extinction * span;
        const float3 decay = metal::exp(-0.5F * transmitted);
        const float3 removed = -expm1(-transmitted, decay * decay);
        const float3 loss = gap + deep * deep * removed;
        const float3 limit = 1.0F / (1.0F + two_stream_scattering * scattered * extinction * span);
        const bool3 conservative = gap <= 0.0F;
        return {metal::select(safe_div(deep * removed, loss), 1.0F - limit, conservative), metal::select(safe_div(gap * decay, loss), limit, conservative)};
    }

    auto leaf() const -> Sheet { return Sheet{float3(0.5F * (1.0F - asymmetry)), float3(0.5F * (1.0F + asymmetry))}; }

    auto cloud(const float thickness) const -> Sheet {
        const float3 scattering_transmission = metal::exp(-albedo * extinction * metal::min(thickness, FLT_MAX));
        return (leaf() * scattering_transmission + sheet(thickness) * (1.0F - scattering_transmission)) * albedo;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto scattering_albedo(const float3 color, const float asymmetry) -> float3 {
    const float3 level = (1.0F + van_de_hulst_coefficients.y) * color;
    const float3 slope = 1.0F - van_de_hulst_coefficients.x + van_de_hulst_coefficients.y * color;
    const float3 rise = 2.0F * level / (slope + metal::sqrt(slope * slope + 4.0F * van_de_hulst_coefficients.x * level));
    const float3 scattering = rise * (2.0F - rise);
    return metal::saturate(safe_div(scattering, 1.0F - asymmetry + asymmetry * scattering));
}

template <typename T>
static inline auto two_flux_layer(const T reflected, const T transmitted) -> Two_flux_layer<T> {
    constexpr float faintest = 0x1p-60F;
    constexpr float straight = 0x1p-10F;
    const T passed = metal::max(transmitted, faintest);
    const T lost = metal::max(0.5F * (1.0F - reflected - passed) * (1.0F - reflected + passed), 0.0F);
    const T across = metal::max(metal::sqrt(lost * (lost + 2.0F * reflected)) / passed, straight);
    const T rate = metal::asinh(across) / (across * passed);
    return {lost * rate, reflected * rate};
}

inline auto Scattering_body::of(const Sheet light, const float thickness, const float asymmetry) -> Scattering_body {
    const auto [absorbed, turned] = two_flux_layer(light.reflected, light.transmitted);
    const float3 deep = safe_div(turned, absorbed + turned + metal::sqrt(absorbed * (absorbed + 2.0F * turned)), float3(1.0F));
    const float3 albedo = scattering_albedo(deep, asymmetry);
    return {safe_div(turned, two_stream_scattering * (1.0F - asymmetry) * albedo, absorbed) / thickness, albedo, asymmetry};
}

inline auto Scattering_body::through(const float3 color, const float3 transmitted, const float thickness, const float asymmetry) -> Scattering_body {
    const float3 gap = (1.0F - color) * (1.0F + color);
    const float3 decay = metal::min(2.0F * transmitted / (gap + metal::sqrt(gap * gap + 4.0F * color * color * transmitted * transmitted)), 1.0F);
    const float3 returned = color * (1.0F - decay) * (1.0F + decay) / (1.0F - color * color * decay * decay);
    return of({returned, transmitted}, thickness, asymmetry);
}

}

#endif
