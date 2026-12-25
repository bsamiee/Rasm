#pragma once

#include "../stage.h"
#include "../../shading/primitives.h"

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
#endif
    STAGE
} material_nap;

#ifdef __METAL_VERSION__

#include "../../shading/procedural.h"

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

inline auto material_nap::operator()(const Surface_state held) const -> Surface_state {
    const auto raised = [&] {
        const Surface_location at = held.stock;
        const float width = at.footprint();
        const Dual<2> tufted = gradient_noise(branch(seed, 2U))(at.point.xy / clump, width / clump);
        const Nap_lie lie = lying(at.point.xy, width).leaned(disorder * tufted.slope);
        auto surface = held.surface;
        surface.base = float4(held.surface.base.rgb * metal::mix(1.0F, lie.tone, cover), held.surface.base.a);
        surface.subsurface = float4(held.surface.subsurface.rgb * metal::mix(1.0F, lie.tone, cover), held.surface.subsurface.a);
        surface.roughness = metal::mix(held.surface.roughness, 1.0F, cover);
        surface.diffuse_roughness = metal::mix(held.surface.diffuse_roughness, 1.0F, cover);
        surface.fuzz = float4(metal::sqrt(held.surface.base.rgb), cover);
        surface.fuzz_roughness = metal::mix(0.8F, 0.25F, lie.upright);
        const float level = cover * length * lie.upright;
        const Dual<2> tufts(tufted.value, at.differential(float3(tufted.slope / clump, 0.0F)), metal::float2x2(0.0F), tufted.variance, tufted.slope_variance / (clump * clump));
        return held.raised(level * (1.0F + tufts * 0.5F)).with<&Surface_state::surface>(surface);
    };
    return cover > 0.0F ? raised() : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_nap material_nap_suede = {.direction = -1.2F, .lean = 0.7F, .disorder = 0.5F, .strokes = 0.7F, .stroke_length = 0.08F, .stroke_width = 0.03F, .length = 0.0004F, .clump = 0.0008F, .hollow = 0.5F, .cover = 0.6F, .seed = 1U};
PRESET material_nap material_nap_flannel = {.direction = -1.57F, .lean = 0.9F, .disorder = 0.4F, .strokes = 0.2F, .stroke_length = 0.12F, .stroke_width = 0.04F, .length = 0.0006F, .clump = 0.0006F, .hollow = 0.3F, .cover = 0.35F, .seed = 2U};
