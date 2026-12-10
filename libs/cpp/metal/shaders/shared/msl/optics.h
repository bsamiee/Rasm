#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "metal/shaders/shared/msl/math.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float optical_cie_d65_lambdas[5] = {0.440F, 0.495F, 0.550F, 0.605F, 0.660F};
constexpr constant float3 optical_cie_d65_weights[5] = {
    float3(0.05F, 0.08F, 0.65F),
    float3(0.08F, 0.35F, 0.30F),
    float3(0.25F, 0.45F, 0.05F),
    float3(0.38F, 0.12F, 0.00F),
    float3(0.24F, 0.00F, 0.00F),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto fresnel_schlick(const float cos_theta, const float f0) -> float {
    const float one_minus = metal::saturate(1.0F - cos_theta);
    const float sq = one_minus * one_minus;
    return f0 + (1.0F - f0) * (sq * sq * one_minus);
}

inline auto cauchy_ior(const float base_ior, const float dispersion, const float lambda_um) -> float {
    constexpr float lambda_ref = 0.550F;
    const float delta = safe_div(1.0F, lambda_um * lambda_um) - safe_div(1.0F, lambda_ref * lambda_ref);
    return metal::max(1.0F, base_ior + dispersion * 0.015F * delta);
}

inline auto foil_interference(const float phase, const float shift = 0.0F) -> float3 { return 0.5F + 0.5F * metal::cos(math_tau * (phase + shift + float3(0.0F, 1.0F / 3.0F, 2.0F / 3.0F))); }

inline auto foil_interference(const half phase, const half shift = 0.0H) -> half3 { return 0.5H + 0.5H * metal::cospi(2.0H * (phase + shift + half3(0.0H, 1.0H / 3.0H, 2.0H / 3.0H))); }

inline auto specular_sweep_band(const float2 uv, const float2 direction, const float progress, const float width) -> float {
    const float proj = metal::dot(uv - 0.5F, safe_normalize(direction));
    const float center = metal::mix(-1.0F, 1.0F, progress);
    const float dist = metal::abs(proj - center);
    return 1.0F - metal::smoothstep(0.0F, metal::max(width, FLT_MIN), dist);
}

#endif
