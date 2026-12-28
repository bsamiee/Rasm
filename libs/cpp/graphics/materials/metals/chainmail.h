#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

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
    float lap PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Length of the flattened overlap in wire diameters. Zero leaves a round link");
    float rivet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of its rivet head in wire diameters");
    uint32_t seed MEANING("Draw of the rings");
    STAGE
} material_mail;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_mail::operator()(const Surface_state held) const -> Surface_state {
    struct Ring_hit {
        Dual<2> height;
        Dual<2> outside = INFINITY;
        Dual<2> along;
        Dual<2> across;
        float ridge = -INFINITY;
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
        const float seen = noise_visibility(held.stock.footprint() / gauge);
        const float bottom = -radius * metal::sin(lean) - half_gauge;
        const Ring_hit found = fold(Steps<reached * reached>(seen > 0.0F ? reached * reached : 0U), Ring_hit{.height = bottom}, [&](const uint index, const Ring_hit before) {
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
            const Dual<2> beside = distance - radius;
            const Dual<2> wire = abs(beside) - half_gauge;
            const float2 direction = bearing(math_tau * draws.w);
            const Dual<2> radial = x * direction.x + y * direction.y;
            const Dual<2> tangent = y * direction.x - x * direction.y;
            const Dual<2> from_lap = abs(tangent) - half_gauge * lap;
            const bool fastened = lap > 0.0F && radial.value > 0.0F && from_lap.value < metal::max(half_gauge, rivet * gauge);
            const float shoulder = half_gauge * 1.25F;
            const Dual<2> plate = fastened ? length(max(from_lap + shoulder, 0.0F), beside) - shoulder : Dual<2>(INFINITY);
            const Dual<2> pin = fastened && rivet > 0.0F ? length(tangent, beside) - rivet * gauge : Dual<2>(INFINITY);
            const Dual<2> outside = min(wire, min(plate, pin));
            const Dual<2> axis = y * (radius * metal::sin(turned)) / max(distance, half_gauge);
            const Dual<2> edge = min(before.outside, outside);
            const Dual<2> portion = coverage(outside);
            const auto standing = [&]() -> Ring_hit {
                const Dual<2> cap = sqrt(max(half_gauge * half_gauge - squared(beside), 0.0F));
                const Dual<2> flattened = fastened ? coverage(min(plate, pin)) : Dual<2>();
                const Dual<2> head = pin.value < 0.0F ? sqrt(max(-pin * (pin + 2.0F * rivet * gauge), 0.0F)) : Dual<2>();
                const Dual<2> height = mix(bottom, axis + mix(cap, 0.6F * half_gauge, flattened) + head, portion);
                const auto upper = [&] {
                    const Dual<2> around = turn(-radial, -tangent) * (math_tau * radius) + coil * draws.w;
                    return Ring_hit{height, edge, around, beside, before.ridge, words.w};
                };
                return height.value > before.height.value ? upper() : with<&Ring_hit::outside>(before, edge);
            };
            return portion.value > 0.0F ? standing() : with<&Ring_hit::outside, &Ring_hit::ridge>(before, edge, metal::max(before.ridge, axis.value - outside.value));
        });
        const float metal_area = (math_tau * radius + 0.25F * lap * gauge) * metal::cos(lean) * gauge;
        const float covered = -expm1(-metal_area / (step.x * step.y));
        const float wall = covered * (metal::atanh(flank) / flank - 1.0F);
        const bool met = found.outside.value < 0.0F;
        const float opacity = held.surface.opacity * (seen > 0.0F ? metal::mix(covered, coverage(found.outside).value, seen) : covered);
        const Surface_location wire{
            float3(found.along.value, found.across.value, 0.0F), float3(found.along.slope.x, found.across.slope.x, 0.0F), float3(found.along.slope.y, found.across.slope.y, 0.0F)
        };
        const float gap = met ? metal::max(found.ridge - found.height.value, 0.0F) : 0.0F;
        const float visibility = held.local_visibility * (1.0F - 0.5F * seen * gap * gap / (gap * gap + gauge * gauge));
        return held.raised(found.height * seen + held.stock.hidden(wall, seen))
            .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::stock, &Surface_state::element, &Surface_state::local_visibility>(
                with<&metal_surface_properties::opacity>(held.surface, opacity),
                seen > 0.0F ? max(held.edge, found.outside) : held.edge,
                met ? wire : held.stock,
                met ? found.key : held.element,
                visibility);
    };
    return metal::min(radius, gauge) > 0.0F ? linked() : held;
}

#endif
