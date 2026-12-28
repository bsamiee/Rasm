#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/treads.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/sections.h"
#include "graphics/shading/fields/guides.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_tire_sipes {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the fine cuts across a block, 0 for none") USUAL(0.004F, 0.015F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a cut") USUAL(0.0003F, 0.001F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of a cut in a new tire") USUAL(0.002F, 0.007F);
    float wave PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Farthest a cut swings from its line, 0 for a straight one") USUAL(0.0F, 0.002F);
    float period PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Length of one swing") USUAL(0.002F, 0.01F);
} material_tire_sipes;

typedef struct material_wear_bars {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Tread left when a bar comes flush, 0 for none") USUAL(0.0016F, 0.0032F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of a bar along its groove") USUAL(0.005F, 0.015F);
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance around the tire between bars") USUAL(0.15F, 0.35F);
} material_wear_bars;

typedef struct material_mold_vents {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between holes that let air out of the mold, 0 for none") USUAL(0.02F, 0.06F);
    float radius PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Radius of the hair of rubber that ran into one") USUAL(0.0003F, 0.001F);
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of what is left of it, which the road takes first") USUAL(0.0005F, 0.004F);
} material_mold_vents;

typedef struct ROLE(finish, 0.2F) material_tire_face {
    material_tire_tread tread;
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the tire rolls in");
    material_tire_sipes sipes;
    material_wear_bars bars;
    material_mold_vents vents;
    STAGE
} material_tire_face;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FACE]

inline auto material_tire_face::operator()(const Surface_state held) const -> Surface_state {
    const auto molded = [&] {
        constexpr float fresh = 1.0e-4F;
        constexpr float sheltered = 0.8F;
        const Strand_guide path = straight_guide(held.site, turn);
        const float left = tread.left();
        const Tread_gap gap = tread.cut(path.along, path.across);
        const Dual<2> open = 1.0F - gap.share;
        const auto barred = [&] {
            const Dual<2> place = path.along - metal::rint(path.along.value / bars.spacing) * bars.spacing;
            return coverage(abs(place) - 0.5F * bars.length, tread.draft) * metal::min(bars.height, left);
        };
        const auto sliced = [&] {
            const Dual<2> bent = path.along - (sipes.wave > 0.0F ? Zigzag::at(path.across, sipes.period).offset(sipes.wave) : Dual<2>());
            return band_coverage(bent - (metal::floor(bent.value / sipes.spacing) + 0.5F) * sipes.spacing, 0.5F * sipes.width) * open;
        };
        const auto vented = [&] {
            const Dual<2> down = path.along - metal::rint(path.along.value / vents.spacing) * vents.spacing;
            const Dual<2> over = path.across - (metal::floor(path.across.value / vents.spacing) + 0.5F) * vents.spacing;
            return mound<2>(length(down, over), 0.7F * vents.radius, held.site.footprint()) * open * (vents.height - tread.worn);
        };
        const Dual<2> bottom = bars.height * bars.length > 0.0F ? barred() - left : Dual<2>(-left);
        const Dual<2> cut = sipes.spacing * sipes.width > 0.0F ? sliced() : Dual<2>();
        const Dual<2> hairs = vents.spacing > 0.0F && vents.height > tread.worn ? vented() : Dual<2>();
        return held.raised(gap.share * bottom - cut * metal::clamp(sipes.depth - tread.worn, 0.0F, left) + hairs)
            .with<&Surface_state::edge, &Surface_state::wear, &Surface_state::local_visibility>(
                max(held.edge, -gap.beside), metal::max(held.wear, metal::saturate(tread.worn / fresh) * open.value), held.local_visibility * (1.0F - sheltered * cut.value));
    };
    return tread.depth > 0.0F ? molded() : held;
}

#endif
