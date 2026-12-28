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
    float breadth MEANING("Meters it stands open here") = 0.0F;
};
#endif

typedef struct SUBJECT(joints) material_split {
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Breadth a fold tears open by, a few openings standing twice as wide and most narrower, 0 for none") USUAL(0.0005F, 0.005F);
    float length PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between one opening and the next along a fold") USUAL(0.01F, 0.06F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the folds torn open");
    float crossings PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crossings that wore through, each hole running on along one of its two folds for about that length to either side")
        USUAL(0.0F, 0.9F);
#ifdef __METAL_VERSION__
    auto opened(const thread Creased_sheet& sheet, const Surface_location at, const uint field) const -> Split_opening;
#endif
} material_split;

#ifdef __METAL_VERSION__
struct Folded_sheet {
    Dual<2> rise MEANING("Meters its folds stand over the sheet laid flat") = 0.0F;
    Dual<2> outside MEANING("Meters to the nearest opening torn along a fold, below 0 inside it") = INFINITY;
    float2 drawn MEANING("Step from here, in the frame of the slopes, to the matter that lay here before") = 0.0F;
    float open MEANING("Share of the pixel torn open") = 0.0F;
    float worn MEANING("Share of the face broken") = 0.0F;
    float away MEANING("Meters to the nearest crease or crushed ridge") = INFINITY;

    auto tented() const -> float {
        constexpr float spanned = 4.0F;
        const float reached = safe_div(away, spanned * metal::max(rise.value, 0.0F), INFINITY);
        return metal::max(rise.value, 0.0F) * metal::exp(-reached * reached);
    }
};
#endif

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_folding {
    Sheet_crease_rows folds MEANING("Folds in the order they were made, each with the angle it was folded to");
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point those folds are measured from");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction they are measured along");
    float memory PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of its angle a fold keeps once let go, about 0.8 for copy paper, 0.7 for polyester film, 0.5 for cotton shirting, 0.35 for polyethylene and 1 for aluminum foil");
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
    float pressing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the finer relief pressed flat beside a fold");
    uint32_t seed SEED("Draw of the sheet");
    STAGE
#ifdef __METAL_VERSION__
    auto laid(const Surface_state held) const -> Folded_sheet;

    auto over(const Surface_state held, const Folded_sheet folded) const -> Surface_state;
#endif
} material_folding;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_tearing {
    material_guide outline PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the line the sheet was torn along, below 0 on what stays. No such line where it follows no field");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet torn out where a label, tape or a hand pulled, 0 for none");
    float size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance from one such place to the next across the fibers") USUAL(0.01F, 0.3F);
    float grain PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fibers run in");
    float fingering PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of a torn finger along the fibers over its width, 1 for a sheet without grain") USUAL(1.5F, 12.0F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the tear from its line where it crosses the fibers. Along them it runs straighter by the length of a finger")
        USUAL(0.0002F, 0.004F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Longest distance between its turns across the fibers") USUAL(0.005F, 0.05F);
    float bevel PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean width over which the sheet thins to its edge and bares its body") USUAL(0.0005F, 0.006F);
    float pull PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side the lost part was pulled to. Toward the viewer at 1 the whole bevel shows, away at -1 it lies behind");
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the caliper torn away, 1 through the sheet and less where the face alone came off");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the lip curls up") USUAL(0.0F, 0.001F);
    float curl PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance over which it does") USUAL(0.002F, 0.02F);
    material_strands fibers MEANING("Fibers left standing past the edge, none at a density of 0");
    float fringe PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance they reach past it") USUAL(0.0002F, 0.003F);
    material_broken_face face MEANING("Body the tear bares");
    uint32_t seed SEED("Draw of the tear");
    STAGE
} material_tearing;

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

MEANING("Nearer of an opening along the nearest fold and the hole at its crossing, where one of the two folds gives way") inline auto material_split::opened(
    const thread Creased_sheet& sheet, const Surface_location at, const uint field) const -> Split_opening {
    const auto lens = [&](const Dual<2> off, const Dual<2> gaping) -> Split_opening {
        const Dual<2> breadth = max(gaping, 0.0F) * width;
        const Dual<2> outside = ::length(off, max(-gaping, 0.0F) * (0.5F * length)) - breadth * 0.5F;
        return {outside, shape_coverage(outside) - shape_coverage(outside + breadth), breadth.value};
    };
    const auto chance = [](const float wanted) { return normal_quantile(metal::min(wanted, 1.0F - FLT_EPSILON)); };
    const auto crossed = [&] {
        const float2 draw = unit_draws(sheet.nearest ^ sheet.second_nearest, field).xy;
        const bool own = (draw.y < 0.5F) == (sheet.nearest < sheet.second_nearest);
        const float turned = metal::abs(wedge(safe_normalize(sheet.away.slope), safe_normalize(sheet.second.slope)));
        const Dual<2> along = abs(select(sheet.away, sheet.second, own)) * (1.0F / (length * metal::max(turned, FLT_EPSILON)));
        return lens(select(sheet.second, sheet.away, own), normal_quantile(draw.x) + chance(crossings) - along);
    };
    const bool torn = width > 0.0F && metal::isfinite(sheet.away.value);
    const Split_opening gash = torn && share > 0.0F ? lens(sheet.away, undulation(at, length, field) + chance(share)) : Split_opening{};
    const Split_opening hole = torn && crossings > 0.0F && metal::isfinite(sheet.second.value) ? crossed() : Split_opening{};
    return hole.outside.value < gash.outside.value ? hole : gash;
}

// --- [FOLDING]

inline auto material_folding::laid(const Surface_state held) const -> Folded_sheet {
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

    const Split_opening gash = split.opened(folds.count > 0U ? folded : found, at, branch(seed, ~0U));
    const float rim = metal::exp(-metal::max(gash.outside.value, 0.0F) / face.tuft) * metal::saturate(0.5F * gash.breadth / face.tuft);
    const float bent = crease_wear * metal::saturate(safe_div(fallen.value, creases.depth));
    const float lined = companion_wear * metal::saturate(safe_div(beside.value, companions.depth));
    const float worn = 1.0F - (1.0F - found.strain) * (1.0F - bent) * (1.0F - lined) * (1.0F - crossing_wear * found.crossing) * (1.0F - rim);
    return {.rise = found.height + (beside + fallen) * left - pressed, .outside = gash.outside, .drawn = found.drawn, .open = gash.share.value, .worn = worn, .away = metal::abs(found.away.value)};
}

inline auto material_folding::over(const Surface_state held, const Folded_sheet folded) const -> Surface_state {
    const Surface_state broken = face(held, folded.worn, branch(seed, ~1U));
    return broken
        .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::displacement>(
            with<&metal_surface_properties::opacity>(broken.surface, broken.surface.opacity * (1.0F - folded.open)), max(held.edge, -folded.outside), held.displacement - folded.drawn)
        .raised(folded.rise);
}

inline auto material_folding::operator()(const Surface_state held) const -> Surface_state { return over(held, laid(held)); }

// --- [TEARING]

inline auto material_tearing::operator()(const Surface_state held) const -> Surface_state {
    constexpr float self_affine = 0.6F;
    constexpr float steepness = 0.25F;
    constexpr float unevenness = 0.6F;
    constexpr float bevel_reach = 2.8F;
    constexpr float thinnest = 0x1p-6F;
    constexpr float loose = 0.2F;
    const Surface_location at = held.stock;
    const Surface_location laid = lay_axes(grain, fingering) * at;
    const auto run = [&](const float wavelength, const uint stream) { return rough(laid, wavelength, self_affine, branch(seed, stream)); };
    const auto around = [&] { return -(run(size, 1U) + normal_quantile(metal::min(share, 1.0F - FLT_EPSILON))) * (steepness * size); };
    const Dual<2> line = outline.field != 0U ? -outline(at) : Dual<2>(INFINITY);
    const Dual<2> nearest = share > 0.0F && size > 0.0F ? min(line, around()) : line;

    const auto torn = [&]() -> Surface_state {
        const float shown = bevel * (0.5F + 0.5F * pull);
        const Dual<2> distance = stray > 0.0F ? nearest + run(reach, 2U) * stray : nearest;
        const Dual<2> breadth = shown > 0.0F ? uneven(laid, bevel_reach * bevel, unevenness, branch(seed, 3U)).without_unresolved_variance() * shown : Dual<2>();
        const Dual<2> kept = shape_coverage(-distance);
        const Dual<2> left = 1.0F - (1.0F - (shown > 0.0F ? saturate(distance / breadth) : kept)) * depth;
        const auto standing = [&] {
            const auto own = with<&material_strands::seed>(fibers, branch(fibers.seed, seed));
            return own.sampled(straight_guide(at, grain, held.period)).coverage() * metal::saturate(1.0F + distance.value / fringe) * (1.0F - kept.value);
        };
        const float past = fringe > 0.0F && fibers.density > 0.0F && kept.value < 1.0F ? standing() : 0.0F;
        const Surface_state broken = face(held, shape_coverage(distance - breadth), branch(seed, 4U));
        const metal_surface_properties sheet = broken.surface;
        const bool divides = sheet.thin_wall >= 1.0F && sheet.conductor.a <= 0.0F && sheet.transmission.a <= 0.0F && left.value < 1.0F;
        const auto thinned = [&] { return shading::repigmented(sheet, [&](const Pigment own) { return own * metal::max(metal::mix(left.value, loose, past), thinnest); }); };
        const auto surface = with<&metal_surface_properties::opacity, &metal_surface_properties::thickness>(
            divides ? thinned() : sheet, sheet.opacity * (depth < 1.0F ? 1.0F : kept.value + past), sheet.thickness * left.value);
        const Dual<2> lip = lift > 0.0F ? exp(-max(distance, 0.0F) / curl) * kept * lift : Dual<2>();
        return broken.with<&Surface_state::surface, &Surface_state::edge>(surface, depth < 1.0F ? held.edge : max(held.edge, -distance)).raised((left - 1.0F) * held.surface.thickness + lip);
    };
    return metal::isfinite(nearest.value) ? torn() : held;
}

#endif
