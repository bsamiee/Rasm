#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "crumpling.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_paper_folds = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_paper_fold {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point the fold runs through");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the fold");
    float rise PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height of its ridge, a valley below 0") USUAL(-0.0005F, 0.0005F);
    float width PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance from the ridge to where the sheet lies flat") USUAL(0.0005F, 0.005F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of the crease including its taper, 0 if it crosses the whole sheet");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Spread of the crease from its nominal line") USUAL(0.0F, 0.0003F);
} material_paper_fold;

typedef struct ROLE(substance, 0.3F) material_folded {
    material_paper_fold folds[material_paper_folds];
    uint32_t count PARAMETER(parameter_unit_one, 0.0F, material_paper_folds, "Folds in use");
    float pressing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the finer relief a fold presses flat");
    float cracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the broken fibers of a ridge scatter over the sound sheet") USUAL(0.0F, 0.3F);
    float rupture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet opened by rupture where creases meet");
    uint32_t seed MEANING("Draw of the crease strain");
    STAGE
} material_folded;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_folded::operator()(const Surface_state held) const -> Surface_state {
    struct Folding {
        Dual<2> rise;
        Dual<2> pressed;
        float broken;
        metal::float2x2 strain = metal::float2x2(0.0F);
    };

    const Folding found = fold(Steps<material_paper_folds>(count), Folding{}, [&](const uint index, const Folding before) {
        const material_paper_fold crease = folds[index];
        const float2 normal = bearing(crease.angle);
        const float2 tangent(-normal.y, normal.x);
        const Dual<2> along = plane_axis(held.stock, tangent) - metal::dot(float2(crease.center), tangent);
        const Dual<2> across = plane_axis(held.stock, normal) - metal::dot(float2(crease.center), normal);
        const auto drift = [&] {
            const float reach = metal::max(crease.length, 16.0F * crease.width);
            const Dual<2> draw = gradient_noise(branch(seed, index))(float2(along.value / reach, 0.5F), metal::length(along.slope) / reach);
            return along.mapped(draw.value, draw.slope.x / reach, draw.curvature[0].x / (reach * reach)) * (crease.wander / noise_deviation);
        };
        const Dual<2> end = crease.length > 0.0F ? Crease_profile{0.5F * crease.length}(along) : Dual<2>(1.0F);
        const Dual<2> section = end * Crease_profile{crease.width}(across + (crease.wander > 0.0F ? drift() : Dual<2>()));
        const float broken = section.value * metal::saturate(safe_div(metal::abs(crease.rise), crease.width));
        return Folding{before.rise + section * crease.rise, max(before.pressed, section), metal::max(before.broken, broken), before.strain + Dual<2>::outer(normal, normal * broken)};
    });
    const float crossing = metal::saturate(metal::determinant(found.strain));
    const float strained = metal::saturate(found.broken + crossing);
    const float caliper = 0.5F * held.surface.thickness;
    const Dual<2> pressed = caliper > 0.0F ? max(min(held.height, caliper), -caliper) : held.height;
    return held.with<&Surface_state::surface, &Surface_state::wear>(shade_crease(held.surface, cracking * strained, rupture * crossing), metal::max(held.wear, strained))
        .raised(found.rise - pressed * found.pressed * pressing);
}

#endif
