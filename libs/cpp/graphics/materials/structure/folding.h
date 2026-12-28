#pragma once

#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/folding.h"
#include "strands.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_broken_face {
    packed_float3 core COLOR("Color of the body a broken face bares, linear Rec.709");
    float baring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of ink, dye, coating and color a break takes, down to that body");
    float whitening PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Light that broken fibers, crazed film or a lifted coating scatter over the sound sheet") USUAL(0.0F, 1.0F);
    packed_float3 grime COLOR("Color white paper takes from the dirt and browning broken fibers gather, after one unit, linear Rec.709");
    float gathered PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Units of it in a full break. A fresh one holds none and turns pale, a handled one turns dark") USUAL(0.0F, 1.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the broken face") USUAL(0.5F, 1.0F);
    float tuft PARAMETER(parameter_unit_meter, 1.0e-6F, 0.1F, "Distance between the tufts a break frays into") USUAL(0.0003F, 0.0008F);
    float nap PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height broken fibers stand") USUAL(0.0F, 0.0001F);
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state held, const Dual<2> share, const uint field) const -> Surface_state;
    auto frayed(const Surface_location at, const Dual<2> share, const uint field) const -> Dual<2>;
#endif
} material_broken_face;

#ifdef __METAL_VERSION__
struct Split_opening {
    Dual<2> outside MEANING("Distance to the nearest opening, below 0 inside it") = INFINITY;
    Dual<2> share MEANING("Share of the pixel open") = 0.0F;
};
#endif

typedef struct SUBJECT(joints) material_split {
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Widest a fold has torn open, 0 for none") USUAL(0.0005F, 0.004F);
    float length PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between one opening and the next along a fold") USUAL(0.01F, 0.06F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the folds torn open, beside the openings a crossing starts as it wears through");
#ifdef __METAL_VERSION__
    auto opened(const thread Creased_sheet& sheet, const float reach, const float rupture, const uint field) const -> Split_opening;
#endif
} material_split;

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_folding {
    Sheet_crease_rows folds MEANING("Folds in the order they were made, each with the angle it was folded to");
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point those folds are measured from");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction they are measured along");
    float memory PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of its angle a fold keeps once let go, about 0.8 for copy paper, 0.7 for polyester film, 0.35 for polyethylene and 1 for aluminum foil");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bends pulled, ironed or pressed out since, the broken face staying");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest a fold strays from its line") USUAL(0.0F, 0.0005F);
    float wander_length PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance along a fold between one stray and the next") USUAL(0.01F, 0.1F);
    material_strands companions MEANING("Lines that run with a fold or a crushed ridge, their ends staggered, none at a density of 0");
    float companion_reach PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Distance from the fold within which they fall") USUAL(0.002F, 0.008F);
    float companion_gap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the fold left clear of them, 0 where they lie on it too") USUAL(0.0F, 0.002F);
    float companion_wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face broken along them") USUAL(0.0F, 0.6F);
    material_strands creases MEANING("Creases that fell where they would, none at a density of 0");
    float crease_wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face broken along those") USUAL(0.0F, 0.4F);
    Sheet_crushing crushing;
    Sheet_stiffness stiffness MEANING("Bending of the sheet. A surface that states its caliper keeps it");
    material_broken_face face;
    material_split split;
    float crossing_wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face lost where folds cross, before that of either fold") USUAL(0.2F, 0.95F);
    float rupture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet worn through where folds cross, from which the folds tear open") USUAL(0.0F, 0.5F);
    float pressing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the finer relief pressed flat beside a fold");
    uint32_t seed SEED("Draw of the sheet");
    STAGE
} material_folding;

#ifdef __METAL_VERSION__

#include "constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#include "roughness.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BREAKAGE]

inline auto material_broken_face::frayed(const Surface_location at, const Dual<2> share, const uint field) const -> Dual<2> {
    constexpr float ragged = 0.5F;
    constexpr float border = 0.4F;
    return share.value > 0.0F ? patches(rough(at, tuft, ragged, field), share, border) : Dual<2>();
}

MEANING("Breaks the face over a share of the surface, its tufts standing out of what they bared") inline auto material_broken_face::operator()(
    const Surface_state held, const Dual<2> share, const uint field) const -> Surface_state {
    const metal_surface_properties sheet = held.surface;
    const Dual<2> broken = frayed(held.stock, share, field);
    const auto opened = [&] {
        const float left = 1.0F - baring;
        const auto bared =
            with<&metal_surface_properties::base, &metal_surface_properties::metamerism, &metal_surface_properties::roughness, &metal_surface_properties::coat, &metal_surface_properties::film_weight>(
                sheet,
                float4(metal::mix(sheet.base.rgb, float3(core), baring), sheet.base.a),
                sheet.metamerism * left,
                roughness,
                float4(sheet.coat.rgb, sheet.coat.a * left),
                sheet.film_weight * left);
        const Band_spectrum dirt = Pigment::from(float3(grime)).absorption * gathered;
        const auto fibrous = [&] { return shading::repigmented(bared, [&](const Pigment own) { return Pigment{own.absorption + dirt * own.scattering, own.scattering * (1.0F + whitening)}; }); };
        return whitening + gathered <= 0.0F ? bared : sheet.transmission.a > 0.0F ? turbid(bared, dirt.color(), whitening) : fibrous();
    };
    const auto torn = [&] { return held.with<&Surface_state::surface, &Surface_state::wear>(phase_mixed(sheet, opened(), broken.value), metal::max(held.wear, broken.value)).raised(broken * nap); };
    return broken.value > 0.0F ? torn() : held;
}

MEANING("Openings along the nearest fold, likeliest within their own length of a crossing that wore through") inline auto material_split::opened(
    const thread Creased_sheet& sheet, const float reach, const float rupture, const uint field) const -> Split_opening {
    const auto parted = [&]() -> Split_opening {
        const float started = sheet.crossing > 0.0F ? rupture * metal::powr(sheet.crossing, metal::pow(reach / length, 2.0F)) : 0.0F;
        const float chance = metal::min(metal::mix(share, 1.0F, started), 1.0F - FLT_EPSILON);
        const Dual<2> place = sheet.run / length;
        const Dual<2> draw = gradient_noise(branch(field, sheet.nearest))(float2(place.value, 0.5F), metal::length(place.slope));
        const Dual<2> gaping = place.mapped(draw.value, draw.slope.x, draw.curvature[0].x) + normal_quantile(chance);
        const Dual<2> breadth = max(gaping, 0.0F) * width;
        const Dual<2> outside = ::length(sheet.away, max(-gaping, 0.0F) * (0.5F * length)) - breadth * 0.5F;
        return {outside, shape_coverage(outside) - shape_coverage(outside + breadth)};
    };
    return width > 0.0F && share + rupture * sheet.crossing > 0.0F && metal::isfinite(sheet.away.value) ? parted() : Split_opening{};
}

// --- [FOLDING]

inline auto material_folding::operator()(const Surface_state held) const -> Surface_state {
    constexpr float flattest = 0x1p-10F;
    constexpr float farthest = 4.0F;
    const Surface_location at = held.stock;
    const float left = metal::max(1.0F - opening, flattest);
    const bool stated = held.surface.thin_wall > 0.0F && held.surface.thickness > 0.0F;
    const auto sheet = with<&Sheet_stiffness::thickness>(stiffness, stated ? held.surface.thickness : stiffness.thickness);

    const Creased_sheet flat = Creased_sheet::laid(metal::transpose(rotation(direction)) * (in_plane(at) - float2(center)));
    const Creased_sheet folded = fold(Steps<field_rows_limit>(folds.count), flat, [&](const uint index, const thread Creased_sheet& before) __attribute__((always_inline)) {
        const Sheet_crease line = folds.first[index];
        return creased(before, with<&Sheet_crease::angle>(line, line.angle * memory * left), sheet, wander > 0.0F ? undulation(at, wander_length, branch(seed, index)) * wander : Dual<2>());
    });
    const Creased_sheet found = crushed(folded, with<&Sheet_crushing::slope>(crushing, crushing.slope * left), sheet, held.period);

    const auto within = [&](const float reach) { return metal::abs(found.away.value) < farthest * reach; };
    const auto nearing = [&](const float reach) { return exp(squared(found.away * (1.0F / reach)) * -0.5F); };
    const auto accompanied = [&] {
        const auto own = with<&material_strands::seed>(companions, branch(companions.seed, found.nearest));
        return own.relief(Strand_guide{found.run, found.away, false}) * nearing(companion_reach) * (companion_gap > 0.0F ? 1.0F - nearing(companion_gap) : Dual<2>(1.0F)) * found.sharpness;
    };
    const Dual<2> beside = companions.density > 0.0F && within(companion_reach) ? accompanied() : Dual<2>();
    const Dual<2> fallen = creases.density > 0.0F ? creases.relief(straight_guide(at, direction, held.period)) : Dual<2>();
    const float caliper = 0.5F * sheet.thickness;
    const Dual<2> pressed = pressing > 0.0F && within(sheet.crossing) ? max(min(held.height, caliper), -caliper) * nearing(sheet.crossing) * pressing : Dual<2>();

    const Split_opening gash = split.opened(found, sheet.crossing, rupture, branch(seed, ~0U));
    const float outside = gash.outside.value;
    const float rim = metal::isfinite(outside) ? metal::exp(-metal::max(outside, 0.0F) / face.tuft) * metal::saturate((metal::abs(found.away.value) - outside) / face.tuft) : 0.0F;
    const float bent = crease_wear * metal::saturate(safe_div(fallen.value, creases.depth));
    const float lined = companion_wear * metal::saturate(safe_div(beside.value, companions.depth));
    const float worn = 1.0F - (1.0F - found.strain) * (1.0F - bent) * (1.0F - lined) * (1.0F - crossing_wear * found.crossing) * (1.0F - rim);
    const Dual<2> through = face.frayed(at, rupture * found.crossing, branch(seed, ~1U));
    const Surface_state broken = face(held, worn, branch(seed, ~2U));
    return broken
        .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::displacement>(
            with<&metal_surface_properties::opacity>(broken.surface, broken.surface.opacity * (1.0F - gash.share.value) * (1.0F - through.value)),
            max(held.edge, -gash.outside),
            held.displacement - found.drawn)
        .raised(found.height + (beside + fallen) * left - pressed);
}

#endif
