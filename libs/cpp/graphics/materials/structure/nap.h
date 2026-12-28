#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) SUBJECT(relief) material_nap {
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
    uint32_t seed SEED("Draw of the strokes and tufts");
#ifdef __METAL_VERSION__
    auto lying(const float2 point, const float width, const float2 period) const -> struct Nap_lie;

    auto tufted(const float2 point, const float width, const struct Nap_lie swept, const float2 period) const -> struct Nap_tuft;
#endif
    STAGE
} material_nap;

#ifdef __METAL_VERSION__

struct Nap_lie {
    float2 lean;
    metal::float2x2 change;

    auto upright() const -> Dual<2> {
        const float stand = metal::rsqrt(1.0F + metal::length_squared(lean));
        return {stand, -stand * stand * stand * (lean * change)};
    }
};

struct Nap_tuft {
    Nap_lie lie;
    Dual<2> rise;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_nap::lying(const float2 point, const float width, const float2 period) const -> Nap_lie {
    constexpr float steepest = 3.0F;
    constexpr float fan = 0.9F;
    const auto stroked = [&](const uint layer) -> Nap_lie {
        const auto axes = rotation(direction + fan * (float(layer) - 0.5F));
        const metal::float2x2 sides = metal::transpose(axes) * metal::float2x2(float2(period.x, 0.0F), float2(0.0F, period.y));
        const Dual<2> mark = perlin_noise(branch(seed, layer)).repeating(sides, float2(stroke_length, stroke_width))(point * axes, width);
        const float2 part = smooth_step(-0.3F, 0.3F).shape.integral(mark.value).zw;
        const float2 along = axes[0] * strokes;
        return {along * (part.x - 0.5F), Dual<2>::outer(along * part.y, axes * mark.slope)};
    };
    const auto swept = [&]() -> Nap_lie {
        const Nap_lie first = stroked(0U);
        const Nap_lie second = stroked(1U);
        return {first.lean + second.lean, first.change + second.change};
    };
    const Nap_lie marks = strokes * stroke_length * stroke_width > 0.0F ? swept() : Nap_lie{};
    const float2 slope = bearing(direction) * metal::tan(lean) + marks.lean;
    const float magnitude = metal::length(slope);
    const auto pressed = [&]() -> Nap_lie {
        const float2 axis = slope / magnitude;
        return {axis * steepest, (metal::float2x2(1.0F) - Dual<2>::outer(axis, axis)) * marks.change * (steepest / magnitude)};
    };
    return magnitude > steepest ? pressed() : Nap_lie{slope, marks.change};
}

inline auto material_nap::tufted(const float2 point, const float width, const Nap_lie swept, const float2 period) const -> Nap_tuft {
    const auto gathered = [&]() -> Nap_tuft {
        const Dual<2> tuft = perlin_noise(branch(seed, 2U)).repeating(period, float2(clump))(point, width);
        const float strayed = disorder * clump;
        return {{swept.lean + strayed * tuft.slope, swept.change + strayed * tuft.curvature}, tuft};
    };
    return clump > 0.0F ? gathered() : Nap_tuft{swept, 0.0F};
}

inline auto material_nap::operator()(const Surface_state held) const -> Surface_state {
    const auto raised = [&] {
        const Surface_location at = held.stock;
        const float width = at.footprint();
        const float2 period = held.period.length;
        const Nap_tuft tuft = tufted(at.point.xy, width, lying(at.point.xy, width, period), period);
        const Dual<2> stand = tuft.lie.upright();
        const float shaded = 1.0F - cover * hollow * stand.value * stand.value;
        const auto matted = [&](const float smooth) { return metal::mix(smooth, 1.0F, cover); };
        const auto beneath = held.surface;
        const auto surface = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness, &metal_surface_properties::fuzz, &metal_surface_properties::fuzz_roughness>(
            beneath, matted(beneath.roughness), matted(beneath.diffuse_roughness), float4(metal::sqrt(beneath.base.rgb), cover), metal::mix(0.8F, 0.25F, stand.value));
        const Dual<2> rise = (cover * length * stand * (1.0F + tuft.rise * 0.5F)).pulled_back(metal::float2x2(at.dx.xy, at.dy.xy));
        return held.raised(rise).with<&Surface_state::surface, &Surface_state::local_visibility>(surface, held.local_visibility * shaded);
    };
    return cover > 0.0F ? raised() : held;
}

#endif
