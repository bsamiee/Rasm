#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Optical_material : uint {
    bk7,
    crown,
    flint,
    diamond,
    water,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Optical_refraction {
    packed_float3 normal;
    float depth;
    float base_ior;
    float dispersion;
    Optical_material material;
};

struct Sellmeier_coefficients {
    float4 strengths;
    float4 squared_resonances_um;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant Sellmeier_coefficients optical_sellmeier[] = {
    {float4(1.03961212F, 0.231792344F, 1.01046945F, 0.0F), float4(0.00600069867F, 0.0200179144F, 103.560653F, 0.0F)},
    {float4(1.08511833F, 0.199562005F, 0.930511663F, 0.0F), float4(0.00661099503F, 0.024110866F, 111.982777F, 0.0F)},
    {float4(1.73759695F, 0.313747346F, 1.89878101F, 0.0F), float4(0.013188707F, 0.0623068142F, 155.23629F, 0.0F)},
    {float4(0.3306F, 4.3356F, 0.0F, 0.0F), float4(0.175F * 0.175F, 0.106F * 0.106F, 0.0F, 0.0F)},
    {float4(0.5684027565F, 0.1726177391F, 0.02086189578F, 0.1130748688F), float4(0.005101829712F, 0.01821153936F, 0.02620722293F, 10.69792721F)},
};

constexpr constant float optical_cie_d65_lambdas[5] = {0.440F, 0.495F, 0.550F, 0.605F, 0.660F};
constexpr constant float3 optical_cie_d65_weights[5] = {
    float3(0.05F, 0.08F, 0.65F),
    float3(0.08F, 0.35F, 0.30F),
    float3(0.25F, 0.45F, 0.05F),
    float3(0.38F, 0.12F, 0.00F),
    float3(0.24F, 0.00F, 0.00F),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto relative_illumination(const float axial_squared, const float transverse_squared) -> float {
    const float cosine_squared = axial_squared / (axial_squared + transverse_squared);
    return cosine_squared * cosine_squared;
}

static inline auto fresnel_schlick(const float cos_theta, const float f0) -> float {
    const float one_minus = metal::saturate(1.0F - cos_theta);
    const float sq = one_minus * one_minus;
    return metal::mix(f0, 1.0F, sq * sq * one_minus);
}

static inline auto dielectric_fresnel(const float cos_theta, const float refractive_index) -> float {
    const float index = metal::max(refractive_index, 1.0F);
    const float mismatch = (index - 1.0F) / (index + 1.0F);
    return metal::select(0.0F, fresnel_schlick(cos_theta, mismatch * mismatch), index > 1.0F);
}

template <typename Field>
static inline auto convex_lens_normal(const float2 point, const float2 bezel_thickness, const float pitch, const Field distance) -> float3 {
    const auto height = [&](const float2 at) {
        const float edge = metal::smoothstep(-bezel_thickness.x, 0.0F, distance(at));
        return metal::sqrt((1.0F - edge) * (1.0F + edge));
    };
    return safe_normalize(float3(-bezel_thickness.y * central_difference(height, point, pitch), 2.0F * pitch));
}

static inline auto sellmeier_ior(const Sellmeier_coefficients coefficients, const float lambda_um) -> float {
    const float squared = lambda_um * lambda_um;
    return metal::sqrt(1.0F + metal::dot(coefficients.strengths, squared / (squared - coefficients.squared_resonances_um)));
}

static inline auto sellmeier_ior(const Optical_material material, const float lambda_um) -> float {
    const uint index = static_cast<uint>(material);
    return sellmeier_ior(optical_sellmeier[index < sizeof(optical_sellmeier) / sizeof(optical_sellmeier[0]) ? index : uint(Optical_material::bk7)], lambda_um);
}

static inline auto optical_refraction_position(const float2 position, const Optical_refraction optics, const float ior) -> float2 {
    const float eta = 1.0F / metal::max(ior, 1.0F);
    return position + metal::refract(float3(0.0F, 0.0F, -1.0F), float3(optics.normal), eta).xy * optics.depth;
}

template <typename Sampler>
static inline auto spectral_refraction(const Sampler sample, const float2 position, const Optical_refraction optics) -> float4 {
    const auto dispersed = [&](const auto... index) {
        const float reference = sellmeier_ior(optics.material, optical_cie_d65_lambdas[2]);
        const auto tap = [&](const uint band) {
            const float3 weight = optical_cie_d65_weights[band];
            const float ior = metal::fma(optics.dispersion, sellmeier_ior(optics.material, optical_cie_d65_lambdas[band]) - reference, optics.base_ior);
            const float4 color = float4(sample(optical_refraction_position(position, optics, ior)));
            return metal::float2x4(color * float4(weight, 0.2F), float4(color.a * weight, 0.0F));
        };
        const metal::float2x4 integrated = (... + tap(index));
        const float4 weighted = integrated[0];
        const float3 coverage = integrated[1].rgb;
        return float4(weighted.rgb * safe_div(float3(weighted.a), coverage), weighted.a);
    };
    return optics.dispersion != 0.0F ? dispersed(0U, 1U, 2U, 3U, 4U) : float4(sample(optical_refraction_position(position, optics, optics.base_ior)));
}

template <typename Sampler>
static inline auto optical_frost(const Sampler sample, const float2 position, const float radius) -> float4 {
    const auto quarter = [&](const float2 heading) {
        const metal::float2x2 axes = rotation(heading);
        const auto tap = [&](const float x, const float y) { return float4(sample(position + axes * float2(x, y))); };
        return 8.0F * tap(2.0F, 0.0F) + 10.0F * tap(1.0F, 1.0F) + 2.0F * tap(2.0F, 2.0F) + tap(3.0F, 1.0F) + tap(1.0F, 3.0F);
    };
    const float2 reach = float2(0.5F + 0.5F * radius, 0.0F);
    const float4 center = float4(sample(position));
    return radius > 0.0F ? (8.0F * center + quarter(reach.xy) + quarter(reach.yx) + quarter(-reach.xy) + quarter(-reach.yx)) * (1.0F / 96.0F) : center;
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
    const float2 sweep = float2(metal::fast::cos(angle_width_radius.x), metal::fast::sin(angle_width_radius.x));
    const float2 uv = offset / metal::max(2.0F * min_side, 1.0F) + 0.5F;
    return specular_sweep_band(uv, sweep, 0.5F, angle_width_radius.y);
}

#endif
