#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_regions {
    float belly PARAMETER(parameter_unit_one, -6.0F, 6.0F, "Doublings toward the belly, the flanks and the pits of the limbs, where skin lies loose") USUAL(-2.0F, 2.0F);
    float neck PARAMETER(parameter_unit_one, -6.0F, 6.0F, "Doublings toward the neck") USUAL(-2.0F, 3.0F);
#ifdef __METAL_VERSION__
    auto operator()(const struct Skin_place& skin) const -> Dual<2>;
#endif
} material_regions;

typedef struct material_anatomy {
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the spine, from head to tail");
    float spine PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Distance of the spine from the origin");
    float breadth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance either side of the spine over which the back keeps its skin") USUAL(0.02F, 0.5F);
    float transition PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance beyond it over which back gives way to belly") USUAL(0.03F, 0.5F);
    float flank PARAMETER(parameter_unit_one, -0.95F, 8.0F, "Width a cell gains from spine to belly, over its width at the spine") USUAL(-0.7F, 2.0F);
    float nape PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Distance along the spine from the origin to where the neck starts to give way to the back");
    float neck PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which it does, 0 for a piece without a neck") USUAL(0.05F, 0.6F);
    packed_float2 limbs PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Distances along the spine from the origin to the fore and hind limbs, at the edge of the belly");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Distance over which a limb gathers the skin around it, 0 for none") USUAL(0.02F, 0.3F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 0.9F, "How far a limb draws the lie of the skin toward it, over the distance to it") USUAL(0.0F, 0.6F);
    float bow PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Curvature of a row where it crosses the spine, straightening toward the flanks") USUAL(0.0F, 6.0F);
    float stretch PARAMETER(parameter_unit_one, -0.5F, 1.0F, "Elongation along the spine");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Lie of the skin that strays by small places too at 0, by whole regions alone at 1") USUAL(0.5F, 0.9F);
    float drift PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the lie of the skin strays from the spine over one region");
    float region PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a region of the animal") USUAL(0.05F, 0.6F);
#ifdef __METAL_VERSION__
    auto widened(const float counted) const -> float;

    auto mapped(const Surface_location at, const uint seed) const -> struct Skin_place;
#endif
} material_anatomy;

#ifdef __METAL_VERSION__

struct Skin_place {
    material_anatomy body;
    Surface_location at;
    Dual<2> along;
    Dual<2> across;
    Dual<2> tilt;
    Dual<2> counted;
    Dual<2> width;
    Dual<2> region;
    Dual<2> belly;
    Dual<2> neck;
    Dual<2> pixel;

    auto kept() const -> Dual<2> { return min(squared(width), 1.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

static inline auto skin_location(const Dual<2> x, const Dual<2> y, const Surface_location at) -> Surface_location { return Surface_location::of({{{x, y, at.along(float3(0.0F, 0.0F, 1.0F))}}}); }

// --- [BODY]

inline auto material_regions::operator()(const Skin_place& skin) const -> Dual<2> { return belly != 0.0F || neck != 0.0F ? exp(M_LN2_F * (belly * skin.belly + neck * skin.neck)) : Dual<2>(1.0F); }

inline auto material_anatomy::widened(const float counted) const -> float {
    const float beyond = metal::abs(counted) - breadth;
    return 1.0F + flank * metal::saturate(safe_div((1.0F + 0.5F * flank) * beyond, transition, float(beyond > 0.0F)));
}

inline auto material_anatomy::mapped(const Surface_location at, const uint seed) const -> Skin_place {
    constexpr uint octaves = 3U;

    struct Lie {
        Dual<2> along;
        Dual<2> across;
        Dual<2> gathered;
    };

    const Wander strayed = drift > 0.0F ? wander<octaves>(at.point, region, softness, 1.0F, at.footprint(), seed) : Wander{};
    const float2 rearward = bearing(heading);
    const Dual<2> x = along(strayed.relief(0), at).without_unresolved_variance() * drift;
    const Dual<2> y = along(strayed.relief(1), at).without_unresolved_variance() * drift;
    const auto lane = [&](const float2 axis) { return plane_axis(at, axis) + x * axis.x + y * axis.y; };
    const Dual<2> behind = lane(rearward);
    const Dual<2> beside = lane(float2(-rearward.y, rearward.x)) - spine;
    const float side = metal::copysign(1.0F, beside.value);
    const auto drawn_to_limbs = [&] {
        const float2 joints(limbs);
        const Dual<2> below = side * beside - (breadth + transition);
        return fold(Steps<2U>(), Lie{behind, beside, 0.0F}, [&](const uint limb, const Lie held) {
            const Dual<2> past = behind - joints[int(limb)];
            const Dual<2> near = exp((squared(past) + squared(below)) * (-0.5F / (reach * reach)));
            return Lie{held.along + past * near * gathering, held.across + below * near * (side * gathering), max(held.gathered, near)};
        });
    };
    const Lie lie = reach > 0.0F ? drawn_to_limbs() : Lie{behind, beside, 0.0F};
    const Dual<2> aside = lie.across * metal::sqrt(1.0F + stretch);
    const Dual<2> turned = aside * bow;
    const Dual<2> secant = sqrt(1.0F + squared(turned));
    const Dual<2> lengthwise = lie.along * (1.0F / (1.0F + stretch)) + aside * (turned / (1.0F + secant));
    const Dual<2> away = side * aside;
    const Dual<2> beyond = max(0.0F, away - breadth);
    const Dual<2> band = min(beyond, transition);
    const Dual<2> lowered = safe_div(band, transition, float(beyond.value > 0.0F));
    const Dual<2> width = sqrt(1.0F + flank * (2.0F + flank) * lowered);
    const Dual<2> counted = min(away, breadth) + 2.0F * band / (1.0F + width) + (beyond - band) / (1.0F + flank);
    const Surface_location laid = skin_location(lengthwise, aside, at);
    return {
        *this,
        laid,
        lengthwise,
        aside,
        turned / secant,
        side * counted,
        width,
        strayed.uneven(3, at).standard.without_unresolved_variance(),
        breadth + transition > 0.0F ? max(smoothstep(0.0F, 1.0F, lowered), lie.gathered) : lie.gathered,
        neck > 0.0F ? 1.0F - smoothstep(nape, nape + neck, lengthwise) : Dual<2>(),
        laid.footprint(metal::float3x3(0.0F))
    };
}

#endif
