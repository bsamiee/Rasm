#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_nap {
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fibers lean toward");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle of the fibers from upright") USUAL(0.1F, 1.0F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of one tuft's lean, as a slope") USUAL(0.05F, 0.6F);
    float strokes PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Lean that hands and feet left over the surface, as a slope") USUAL(0.0F, 0.8F);
    float stroke_length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of one stroke") USUAL(0.02F, 0.4F);
    float stroke_width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of one stroke") USUAL(0.01F, 0.1F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Length of the raised fibers") USUAL(0.0002F, 0.015F);
    float clump PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Width of a tuft of fibers that lean together") USUAL(0.0001F, 0.003F);
    float hollow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost between upright fibers, seen from above") USUAL(0.2F, 0.8F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface under raised fibers");
    uint32_t seed MEANING("Draw of the strokes and tufts");
#ifdef __METAL_VERSION__
    auto lying(const float2 point, const float width) const -> struct Nap_lie;

    auto tufted(const float2 point, const float width) const -> struct Nap_tuft;
#endif
    STAGE
} material_nap;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"

struct Nap_lie {
    float2 lean;
    float upright;
    float tone;

    auto leaned(const float2 slope) const -> Nap_lie {
        const float2 next = lean + slope;
        const float stand = metal::rsqrt(1.0F + metal::length_squared(next));
        return {next, stand, 1.0F - (1.0F - tone) * safe_div(stand * stand, upright * upright)};
    }

    auto axis() const -> float3 { return float3(lean, 1.0F) * upright; }
};

struct Nap_tuft {
    Nap_lie lie;
    Dual<2> rise;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_nap::lying(const float2 point, const float width) const -> Nap_lie {
    constexpr float steepest = 3.0F;
    constexpr float fan = 0.9F;
    const auto stroked = [&](const uint layer) {
        const float angle = direction + fan * (float(layer) - 0.5F);
        const float2 local = point * rotation(angle) / float2(stroke_length, stroke_width);
        return bearing(angle) * (2.0F * metal::smoothstep(-0.3F, 0.3F, gradient_noise(branch(seed, layer))(local, width / metal::min(stroke_length, stroke_width)).value) - 1.0F);
    };
    const float2 swept = strokes * stroke_length * stroke_width > 0.0F ? 0.5F * strokes * (stroked(0U) + stroked(1U)) : float2(0.0F);
    const float2 slope = bearing(direction) * metal::tan(lean) + swept;
    const float2 held = slope * metal::min(1.0F, steepest / metal::max(metal::length(slope), FLT_MIN));
    const float stand = metal::rsqrt(1.0F + metal::length_squared(held));
    return {held, stand, 1.0F - hollow * stand * stand};
}

inline auto material_nap::tufted(const float2 point, const float width) const -> Nap_tuft {
    const Nap_lie swept = lying(point, width);
    const auto gathered = [&]() -> Nap_tuft {
        const Dual<2> tuft = gradient_noise(branch(seed, 2U))(point / clump, width / clump);
        return {swept.leaned(disorder * tuft.slope), {tuft.value, tuft.slope / clump, metal::float2x2(0.0F), tuft.variance, tuft.slope_variance / (clump * clump)}};
    };
    return clump > 0.0F ? gathered() : Nap_tuft{swept, 0.0F};
}

inline auto material_nap::operator()(const Surface_state held) const -> Surface_state {
    const auto raised = [&] {
        const Surface_location at = held.stock;
        const Nap_tuft tuft = tufted(at.point.xy, at.footprint());
        const float shaded = metal::mix(1.0F, tuft.lie.tone, cover);
        const auto toned = [&](const float4 color) { return float4(color.rgb * shaded, color.a); };
        const auto matted = [&](const float smooth) { return metal::mix(smooth, 1.0F, cover); };
        const auto beneath = held.surface;
        const auto surface = with<&metal_surface_properties::base,
            &metal_surface_properties::subsurface,
            &metal_surface_properties::roughness,
            &metal_surface_properties::diffuse_roughness,
            &metal_surface_properties::fuzz,
            &metal_surface_properties::fuzz_roughness>(beneath,
            toned(beneath.base),
            toned(beneath.subsurface),
            matted(beneath.roughness),
            matted(beneath.diffuse_roughness),
            float4(metal::sqrt(beneath.base.rgb), cover),
            metal::mix(0.8F, 0.25F, tuft.lie.upright));
        const Dual<2> rise(tuft.rise.value, at.differential(float3(tuft.rise.slope, 0.0F)), metal::float2x2(0.0F), tuft.rise.variance, tuft.rise.slope_variance);
        return held.raised(cover * length * tuft.lie.upright * (1.0F + rise * 0.5F)).with<&Surface_state::surface>(surface);
    };
    return cover > 0.0F ? raised() : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_nap material_nap_suede = {.direction = -1.2F, .lean = 0.7F, .disorder = 0.5F, .strokes = 0.7F, .stroke_length = 0.08F, .stroke_width = 0.03F, .length = 0.0004F, .clump = 0.0008F, .hollow = 0.5F, .cover = 0.6F, .seed = 1U};
PRESET material_nap material_nap_flannel = {.direction = -1.57F, .lean = 0.9F, .disorder = 0.4F, .strokes = 0.2F, .stroke_length = 0.12F, .stroke_width = 0.04F, .length = 0.0006F, .clump = 0.0006F, .hollow = 0.3F, .cover = 0.35F, .seed = 2U};
