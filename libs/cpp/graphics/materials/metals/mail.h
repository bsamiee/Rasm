#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.1F) material_mail {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of a ring at the middle of its wire, 0 for none") USUAL(0.002F, 0.01F);
    float gauge PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Thickness of the wire") USUAL(0.0008F, 0.002F);
    float column PARAMETER(parameter_unit_one, 0.5F, 8.0F, "Distance between rings of a row over the radius") USUAL(1.6F, 2.4F);
    float row PARAMETER(parameter_unit_one, 0.25F, 8.0F, "Distance between rows over the radius, each row shifted by half a ring") USUAL(0.8F, 1.6F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Lean of a ring out of the mail, each row against the one before") USUAL(0.3F, 0.9F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the rows");
    float tolerance PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of a ring from its place over the radius") USUAL(0.0F, 0.06F);
    float slack PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of its lean") USUAL(0.0F, 0.12F);
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the wire rings are cut from, which gives each its own marks and tone") USUAL(0.0F, 10.0F);
    uint32_t seed MEANING("Draw of the rings");
    STAGE
} material_mail;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"
#include "../../shading/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_mail::operator()(const Surface_state held) const -> Surface_state {
    struct Linked {
        Dual<2> height = -INFINITY;
        Dual<2> outside = INFINITY;
        Dual<2> along;
        Dual<2> across;
        uint key;
    };

    const auto linked = [&] {
        constexpr float flank = 0.95F;
        constexpr uint reached = 5U;
        const float half_gauge = 0.5F * gauge;
        const float2 step = radius * float2(column, row);
        const float2 heading = bearing(angle);
        const Dual<2> along = plane_axis(held.stock, heading);
        const Dual<2> across = plane_axis(held.stock, float2(-heading.y, heading.x));
        const float home = metal::floor(across.value / step.y);
        const Linked found = fold(Steps<reached * reached>(), Linked{}, [&](const uint index, const Linked before) {
            const float line = home + float(index / reached) - float(reached / 2U);
            const float shift = metal::fract(0.5F * line);
            const float place = metal::floor(along.value / step.x - shift) + float(index % reached) - float(reached / 2U);
            const uint4 words = hashed(int4(int(place), int(line), 0, 0), seed);
            const float4 draws = unit_draws(words);
            const float4 stray = normal_quantile(draws);
            const float turned = metal::clamp(metal::copysign(lean, shift - 0.25F) + slack * stray.z, -1.4F, 1.4F);
            const Dual<2> x = along - ((place + shift + 0.5F) * step.x + tolerance * radius * stray.x);
            const Dual<2> y = (across - ((line + 0.5F) * step.y + tolerance * radius * stray.y)) * (1.0F / metal::cos(turned));
            const Dual<2> distance = length(x, y);
            const Dual<2> outside = abs(distance - radius) - half_gauge;
            const auto standing = [&]() -> Linked {
                const Dual<2> beside = outside + half_gauge;
                const Dual<2> height = y * (radius * metal::sin(turned)) / max(distance, half_gauge) + sqrt(max(half_gauge * half_gauge - beside * beside, 0.0F));
                const Dual<2> around(
                    radius * metal::precise::atan2(y.value, x.value) + coil * draws.w, safe_div(radius * (x.value * y.slope - y.value * x.slope), float2(distance.value * distance.value)));
                return height.value > before.height.value ? Linked{height, min(before.outside, outside), around, distance - radius, words.w}
                                                          : with<&Linked::outside>(before, min(before.outside, outside));
            };
            return outside.value < 0.0F ? standing() : with<&Linked::outside>(before, min(before.outside, outside));
        });
        const float covered = 1.0F - metal::exp(-math_tau * radius * metal::cos(lean) * gauge / (step.x * step.y));
        const float seen = noise_visibility(held.stock.footprint() / gauge);
        const float wall = covered * (metal::atanh(flank) / flank - 1.0F) * (1.0F - seen * seen);
        const bool met = found.outside.value < 0.0F;
        const float opacity = held.surface.opacity * metal::mix(covered, coverage(found.outside).value, seen);
        const Surface_location wire{
            float3(found.along.value, found.across.value, 0.0F), float3(found.along.slope.x, found.across.slope.x, 0.0F), float3(found.along.slope.y, found.across.slope.y, 0.0F)
        };
        const Dual<2> hiding(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, 0.5F * wall * (metal::length_squared(held.stock.dx) + metal::length_squared(held.stock.dy)));
        return held.raised((met ? found.height : Dual<2>(-radius * metal::sin(lean) - 0.5F * gauge)) * seen + hiding)
            .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::stock, &Surface_state::element>(
                with<&metal_surface_properties::opacity>(held.surface, opacity), max(held.edge, found.outside), met ? wire : held.stock, met ? found.key : held.element);
    };
    return metal::min(radius, gauge) > 0.0F ? linked() : held;
}

#endif
