#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/breakage/detachment.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/folding.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_broken_face {
    packed_float3 core COLOR("Color of the body a broken face bares, linear Rec.709");
    float baring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of ink, dye, coating and color a break takes, down to that body");
    float whitening PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Light that loosened fibers, crazed film or a lifted coating scatter over the sound sheet, at a full break") USUAL(0.0F, 3.0F);
    packed_float3 grime COLOR("Color white paper takes from the dirt and browning they gather, after one unit, linear Rec.709");
    float gathered PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Units of it at a full break. A fresh one holds none and turns pale, a handled one turns dark") USUAL(0.0F, 1.0F);
    float spread PARAMETER(parameter_unit_meter, 1.0e-6F, 0.1F, "Distance beside a fold over which both fall to 37%, half a millimeter for paleness and dirt, more where an old sheet browned")
        USUAL(0.0003F, 0.003F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the broken face") USUAL(0.5F, 1.0F);
    float tuft PARAMETER(parameter_unit_meter, 1.0e-6F, 0.1F, "Distance between the tufts a break frays into") USUAL(0.0003F, 0.0008F);
    float nap PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height broken fibers stand") USUAL(0.0F, 0.0001F);
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state& held, const Dual<2> share, const float loosened, const uint field) const -> Surface_state;
#endif
} material_broken_face;

#ifdef __METAL_VERSION__
struct Split_opening {
    Dual<2> outside MEANING("Meters to the nearest opening, below 0 inside it") = INFINITY;
    float share MEANING("Share of the pixel open") = 0.0F;
    float bared MEANING("Share of the face its rim lost here") = 0.0F;
};
#endif

typedef struct SUBJECT(joints) material_split {
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Breadth a fold tears open by, a few openings standing twice as wide and most narrower, 0 for none") USUAL(0.0005F, 0.005F);
    float length PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Way a tear runs on along a fold, farther to one side of a crossing than to the other") USUAL(0.01F, 0.06F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the folds torn open away from any crossing or edge") USUAL(0.0F, 0.05F);
    float crossings PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of crossings that tore along one of their two folds, and of folds that tore in from the edge of the sheet") USUAL(0.0F, 0.9F);
    float baring PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the body one rim bares, the other staying clean, now on this side and now on that") USUAL(0.0F, 0.001F);
#ifdef __METAL_VERSION__
    auto opened(const thread Creased_sheet& sheet, const Surface_location& at, const Dual<2> edge, const uint field) const -> Split_opening;
#endif
} material_split;

#ifdef __METAL_VERSION__
struct Folded_sheet {
    Dual<2> rise MEANING("Meters its folds stand over the sheet laid flat") = 0.0F;
    Split_opening torn{};
    float2 drawn MEANING("Step from here, in the frame of the slopes, to the matter that lay here before") = 0.0F;
    float worn MEANING("Share of the face broken") = 0.0F;
    float loosened MEANING("How far the sheet around that break was loosened, 1 at a full one") = 0.0F;
    Surface_fold crease{};

    auto tented() const -> float {
        constexpr float spanned = 4.0F;
        const float reached = safe_div(metal::abs(crease.away.value), spanned * metal::max(rise.value, 0.0F), INFINITY);
        return metal::max(rise.value, 0.0F) * metal::exp(-reached * reached);
    }
};
#endif

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_folding {
    shading_sheet_crease_rows folds MEANING("Folds in the order they were made, each with the angle it was folded to");
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point those folds are measured from");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction they are measured along");
    float memory PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of its angle a fold keeps once let go, about 0.8 for copy paper, 0.7 for polyester film, 0.5 for cotton shirting, 0.35 for polyethylene and 1 for aluminum foil");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bends pulled, ironed or rubbed out since, the broken face staying");
    float kink PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height a crease then still stands as a narrow rim, as foil rubbed flat keeps it") USUAL(0.0F, 0.0001F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest a fold strays from its line") USUAL(0.0F, 0.0005F);
    float wander_length PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance along a fold between one stray and the next") USUAL(0.01F, 0.1F);
    material_strands companions MEANING("Lines that run with a fold or a crushed ridge, their ends staggered, none at a density of 0");
    float companion_reach PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Distance from the fold within which they fall") USUAL(0.002F, 0.008F);
    float companion_gap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the fold left clear of them, 0 where they lie on it too") USUAL(0.0F, 0.002F);
    float companion_wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face broken along them") USUAL(0.0F, 0.6F);
    material_strands creases MEANING("Creases that fell where they would, none at a density of 0");
    float crease_wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face broken along those") USUAL(0.0F, 0.4F);
    shading_sheet_crushing crushing;
    shading_sheet_stiffness stiffness MEANING("Bending of the sheet. A surface that states its caliper keeps it");
    material_broken_face face;
    material_split split;
    float crossing_wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face lost where folds cross, before that of either fold") USUAL(0.2F, 0.95F);
    float pressing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the finer relief pressed flat beside a fold");
    uint32_t seed SEED("Draw of the sheet");
    STAGE
#ifdef __METAL_VERSION__
    auto laid(const Surface_state& held) const -> Folded_sheet;

    auto over(const Surface_state& held, const Folded_sheet& folded) const -> Surface_state;
#endif
} material_folding;

typedef struct SUBJECT(relief) material_flap {
    packed_float2 hinge PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the side that stayed attached");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width along that side and length to the opposite edge before bending, 0 for no flap") LANES("width", "length");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from the hinge to the free edge");
    float angle PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn about the hinge, positive into the sheet");
} material_flap;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_tearing {
    material_flap flap MEANING("Piece torn on three sides and turned about the fourth");
    material_guide outline PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the line the sheet was torn along, below 0 on what stays. No such line where it follows no field");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet torn out where a label, tape or a hand pulled, 0 for none");
    material_loss_sizes sizes MEANING("Extents of torn places across the fibers");
    float grain PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fibers run in");
    float fingering PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of a torn finger along the fibers over its width, 1 for a sheet without grain") USUAL(1.5F, 12.0F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the tear from its line across the fibers. Along them it runs straighter by the length of a finger")
        USUAL(0.0002F, 0.004F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of the torn line, 0.78 for office paper, 0.7 for newsprint and 0.9 for silk paper") USUAL(0.6F, 0.95F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Longest distance between its turns across the fibers") USUAL(0.005F, 0.05F);
    float step PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between lines the sheet parts along, as flutes or laid lines, the tear crossing from one to the next, 0 for none")
        USUAL(0.0F, 0.01F);
    float stepping PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction those lines run in");
    float bevel PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean width over which the sheet thins to its edge and bares its body") USUAL(0.0005F, 0.006F);
    float pull PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side the lost part was pulled to. Toward the viewer at 1 the whole bevel shows, away at -1 it lies behind");
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the caliper torn away, 1 through the sheet and less where the face alone came off");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the lip curls up") USUAL(0.0F, 0.001F);
    float curl PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance over which it does") USUAL(0.002F, 0.02F);
    material_sheet_curl roll MEANING("Free fibers carrying the torn strip back over its face");
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Years since the sheet tore");
    material_strands fibers MEANING("Fibers left standing past the edge, none at a density of 0");
    float fringe PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance they reach past it") USUAL(0.0002F, 0.003F);
    material_broken_face face MEANING("Body the tear bares");
    uint32_t seed SEED("Draw of the tear");
    STAGE
} material_tearing;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BREAKAGE]

MEANING("Breaks the face over a share of the surface, its tufts standing out of what they bared, and loosens the sheet around it") [[gnu::always_inline]] inline auto material_broken_face::operator()(
    const Surface_state& held, const Dual<2> share, const float loosened, const uint field) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float ragged = 0.5F;
        constexpr float border = 0.4F;
        constexpr float slightest = 0x1p-8F;
        const auto torn = [&]() __attribute__((always_inline)) {
            const auto& sheet = held.surface;
            const float left = 1.0F - baring;
            const Dual<2> broken = share.value > 0.0F ? patches(rough(held.stock, tuft, ragged, field), share, border) : Dual<2>();
            const auto bared = with<&shading_surface_properties::base,
                &shading_surface_properties::metamerism,
                &shading_surface_properties::roughness,
                &shading_surface_properties::coat,
                &shading_surface_properties::film_weight>(sheet,
                float4(metal::mix(sheet.base.rgb, float3(core), baring), sheet.base.a),
                sheet.metamerism * left,
                roughness,
                float4(sheet.coat.rgb, sheet.coat.a * left),
                sheet.film_weight * left);
            const auto clouded = turbid(phase_mixed(sheet, bared, broken.value), whitening * loosened, Pigment::from(float3(grime)).absorption * (gathered * loosened));
            return held.with<&Surface_state::surface, &Surface_state::wear>(clouded, metal::max(held.wear, broken.value)).raised(broken * nap);
        };
        return metal::max(share.value, loosened) > slightest ? torn() : held;
    });
}

MEANING("Nearest of an opening along the nearest fold, one in from the edge and one at its crossing, where one of the two folds gives way") inline auto material_split::opened(
    const thread Creased_sheet& sheet, const Surface_location& at, const Dual<2> edge, const uint field) const -> Split_opening {
    constexpr float clean = 0.12F;
    constexpr float farthest = 64.0F;
    const Nearest_crease near = sheet.nearest;
    const float side = width > 0.0F ? undulation(at, 2.0F * length, branch(field, 1U)).value : 0.0F;
    const auto chance = [](const float wanted) { return normal_quantile(metal::clamp(wanted, FLT_EPSILON, 1.0F - FLT_EPSILON)); };
    const auto nearer = [&](const Split_opening& before, const Dual<2> off, const Dual<2> gaping) -> Split_opening {
        const Dual<2> breadth = max(gaping, 0.0F) * width;
        const Dual<2> outside = ::length(off, max(-gaping, 0.0F) * (0.5F * length)) - breadth * 0.5F;
        const float rim = baring * (off.value * side > 0.0F ? 1.0F : clean);
        const float bared = breadth.value > 0.0F ? metal::saturate(1.0F - safe_div(outside.value, rim, 1.0F)) : 0.0F;
        return outside.value < before.outside.value ? Split_opening{outside, (shape_coverage(outside) - shape_coverage(outside + breadth)).value, bared} : before;
    };
    const auto started = [&](const Dual<2> along, const float draw) { return chance(draw) + chance(crossings) - min(along * (1.0F / length), farthest); };
    const auto crossed = [&](const Split_opening before) {
        const float4 draw = unit_draws(near.name ^ sheet.second_name, field);
        const bool own = (draw.y < 0.5F) == (near.name < sheet.second_name);
        const float turned = metal::abs(wedge(safe_normalize(near.away.slope), safe_normalize(sheet.second.slope)));
        const Dual<2> along = select(near.away, sheet.second, own);
        const float farther = metal::mix(0.4F, 1.6F, along.value > 0.0F ? draw.z : 1.0F - draw.z);
        return nearer(before, select(sheet.second, near.away, own), started(abs(along) * (1.0F / (farther * metal::max(turned, FLT_EPSILON))), draw.x));
    };
    const auto torn = [&] {
        const Split_opening gash = share > 0.0F ? nearer(Split_opening{}, near.away, undulation(at, length, field) + chance(share)) : Split_opening{};
        const Split_opening end = crossings > 0.0F ? nearer(gash, near.away, started(max(-edge, 0.0F), unit_draws(near.name, field).x)) : gash;
        return crossings > 0.0F && metal::isfinite(sheet.second.value) ? crossed(end) : end;
    };
    return width > 0.0F && metal::isfinite(near.away.value) ? torn() : Split_opening{};
}

// --- [FOLDING]

[[gnu::always_inline]] inline auto material_folding::laid(const Surface_state& held) const -> Folded_sheet {
    constexpr float flattest = 0x1p-10F;
    constexpr float farthest = 4.0F;
    const Surface_location at = held.stock;
    const float left = metal::max(1.0F - opening, flattest);
    const bool stated = held.surface.thin_wall > 0.0F && held.surface.thickness > 0.0F;
    const auto sheet = with<&shading_sheet_stiffness::thickness>(stiffness, stated ? held.surface.thickness : stiffness.thickness);

    const Creased_sheet flat = Creased_sheet::laid(metal::transpose(rotation(direction)) * (in_plane(at) - float2(center)));
    const Creased_sheet folded = fold(Steps<field_rows_limit>(folds.count), flat, [&](const uint index, const thread Creased_sheet& before) __attribute__((always_inline)) {
        const shading_sheet_crease line = folds.first[index];
        return creased(before, with<&shading_sheet_crease::angle>(line, line.angle * memory * left), sheet, wander > 0.0F ? undulation(at, wander_length, branch(seed, index)) * wander : Dual<2>());
    });
    const Creased_sheet found = crushed(folded, with<&shading_sheet_crushing::slope>(crushing, crushing.slope * left), sheet, held.period.on(at));
    const auto& near = found.nearest;

    const float distance = metal::abs(near.away.value);
    const float pixel = at.footprint();
    const auto nearing = [&](const float reach) __attribute__((always_inline)) { return exp(squared(near.away * (1.0F / reach)) * -0.5F); };
    const auto accompanied = [&]() __attribute__((always_inline)) {
        const auto own = with<&material_strands::seed>(companions, branch(companions.seed, near.name));
        const Dual<2> lines = own.relief(Strand_guide{near.run, near.away, false});
        return lines * nearing(companion_reach) * (companion_gap > 0.0F ? 1.0F - nearing(companion_gap) : Dual<2>(1.0F)) * near.sharpness;
    };
    const auto kinked = [&] {
        constexpr float broad = 2.0F;
        constexpr float glinting = 0.088F;
        const float narrowest = metal::length(float2(broad * kink, pixel));
        const float seen = broad * kink / narrowest;
        const float kept = opening * near.sharpness;
        const Dual<2> crest = nearing(narrowest);
        return crest * (kink * seen * kept) + unresolved_slopes(near.away, glinting * seen * kept * kept * crest.value, seen);
    };
    const Dual<2> lined = companions.density > 0.0F && distance < farthest * companion_reach ? accompanied() : Dual<2>();
    const Dual<2> fallen = creases.density > 0.0F ? creases.relief(straight_guide(at, direction, held.period)) : Dual<2>();
    const float caliper = 0.5F * sheet.thickness;
    const Dual<2> pressed = pressing > 0.0F && distance < farthest * sheet.crossing ? max(min(held.height, caliper), -caliper) * nearing(sheet.crossing) * pressing : Dual<2>();
    const Dual<2> rim = kink > 0.0F && distance < farthest * metal::max(kink, pixel) ? kinked() : Dual<2>();

    const Split_opening torn = split.opened(folds.count > 0U ? folded : found, at, held.edge, branch(seed, ~0U));
    const auto sound = [](const Dual<2> lines, const float deepest, const float wear) __attribute__((always_inline)) { return 1.0F - wear * metal::saturate(safe_div(lines.value, deepest)); };
    const float whole =
        (1.0F - found.strain) * sound(fallen, creases.depth, crease_wear) * sound(lined, companions.depth, companion_wear) * (1.0F - crossing_wear * found.crossing) * (1.0F - torn.bared);
    const float spread = metal::length(float2(face.spread, pixel));
    const float loosened = near.sharpness * near.wear * face.spread / spread * metal::exp(-distance / spread);
    return {found.height + (lined + fallen) * left - pressed + rim, torn, found.drawn, 1.0F - whole, metal::max(1.0F - whole, loosened), {near.away, near.tilt, sheet.relaxation}};
}

[[gnu::always_inline]] inline auto material_folding::over(const Surface_state& held, const Folded_sheet& folded) const -> Surface_state {
    const Surface_state broken = face(held, folded.worn, folded.loosened, branch(seed, ~1U));
    return broken
        .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::displacement, &Surface_state::bed, &Surface_state::fold>(
            with<&shading_surface_properties::opacity>(broken.surface, broken.surface.opacity * (1.0F - folded.torn.share)),
            max(held.edge, -folded.torn.outside),
            held.displacement - folded.drawn,
            held.bed + folded.rise,
            held.fold.nearer(folded.crease))
        .raised(folded.rise);
}

[[gnu::always_inline]] inline auto material_folding::operator()(const Surface_state held) const -> Surface_state { return over(held, laid(held)); }

// --- [TEARING]

[[gnu::always_inline]] inline auto material_tearing::operator()(const Surface_state held) const -> Surface_state {
    constexpr float steepness = 0.25F;
    constexpr float unevenness = 0.6F;
    constexpr float bevel_reach = 2.8F;
    constexpr float thinnest = 0x1p-6F;
    constexpr float loose = 0.2F;
    const Surface_location at = held.stock;
    const Surface_location laid = lay_axes(grain, fingering) * at;
    const auto run = [&](const float wavelength, const uint stream) { return rough(laid, wavelength, hurst, branch(seed, stream)); };
    const auto around = [&] { return -(sizes.level(held, laid, branch(seed, 1U), hurst) + normal_quantile(metal::min(share, 1.0F - FLT_EPSILON))) * (steepness * sizes.most); };
    const Dual<2> line = outline.field != 0U ? -outline.edge(at) : Dual<2>(INFINITY);

    struct Puncture {
        Dual<2> outside = INFINITY;
        Dual<2> rise = 0.0F;
    };

    const auto bent = [&]() -> Puncture {
        const auto local = metal::transpose(rotation(flap.direction)) * (in_plane(at) - float2(flap.hinge));
        const float projected = flap.size.y * metal::max(metal::cos(flap.angle), 0.0F);
        const Dual<2> side = abs(local[1]) - 0.5F * flap.size.x;
        const Dual<2> beyond = max(side, local[0] - flap.size.y);
        const Dual<2> inside = min(-side, projected - local[0]);
        const Dual<2> bent_over = projected > 0.0F ? saturate(local[0] / projected) * shape_coverage(-inside) : Dual<2>();
        return {max(max(beyond, -local[0]), inside), bent_over * (-flap.size.y * metal::sin(flap.angle))};
    };
    const Puncture hole = metal::all(float2(flap.size) > 0.0F) ? bent() : Puncture{};
    const float thickness = held.surface.thickness * depth;
    const Sheet_roll strip = roll.turned(held, at, thickness, years, safe_div(stray, roll.sizes.most), branch(seed, 5U));
    const Dual<2> nearest = min(min(strip.outside, hole.outside), share > 0.0F && sizes.most > 0.0F ? min(line, around()) : line);

    const auto torn = [&]() __attribute__((always_inline)) -> Surface_state {
        const float shown = bevel * (0.5F + 0.5F * pull);
        const auto stepped = [&]() __attribute__((always_inline)) {
            const Dual<2> across = plane_axis(at, float2(-metal::sin(stepping), metal::cos(stepping)));
            const float lean = safe_div(metal::dot(nearest.slope, across.slope), metal::length_squared(across.slope));
            return nearest + sin(across * (math_tau / step)) * (lean * step / math_tau);
        };
        const Dual<2> followed = step > 0.0F ? stepped() : nearest;
        const Dual<2> distance = stray > 0.0F ? followed + run(reach, 2U) * stray : followed;
        const Dual<2> breadth = shown > 0.0F ? uneven(laid, bevel_reach * bevel, unevenness, branch(seed, 3U)).without_unresolved_variance() * shown : Dual<2>();
        const Dual<2> kept = shape_coverage(-distance);
        const Dual<2> left = 1.0F - (1.0F - (shown > 0.0F ? saturate(distance / breadth) : kept)) * depth;
        const auto standing = [&]() __attribute__((always_inline)) {
            const auto own = with<&material_strands::seed>(fibers, branch(fibers.seed, seed));
            return own.sampled(straight_guide(at, grain, held.period)).coverage() * metal::saturate(1.0F + distance.value / fringe) * (1.0F - kept.value);
        };
        const float past = fringe > 0.0F && fibers.density > 0.0F && kept.value < 1.0F ? standing() : 0.0F;
        const Dual<2> bared = shape_coverage(distance - breadth);
        const Surface_state broken = face(held, bared, bared.value, branch(seed, 4U));
        const auto& sheet = broken.surface;
        const bool divides = sheet.thin_wall >= 1.0F && sheet.conductor.a <= 0.0F && sheet.transmission.a <= 0.0F && left.value < 1.0F;
        const auto thinned = [&]() __attribute__((always_inline)) {
            return graphics::shading::repigmented(sheet, [&](const Pigment own) { return own * metal::max(metal::mix(left.value, loose, past), thinnest); });
        };
        const auto surface = with<&shading_surface_properties::opacity, &shading_surface_properties::thickness>(
            divides ? thinned() : sheet, sheet.opacity * (depth < 1.0F ? 1.0F : kept.value + past), sheet.thickness * left.value);
        const Dual<2> lip = lift > 0.0F ? exp(-max(distance, 0.0F) / curl) * kept * lift : Dual<2>();
        const Surface_state ragged = broken
                                         .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::bed, &Surface_state::wear>(
                                             surface, depth < 1.0F ? held.edge : max(held.edge, -distance), held.bed + hole.rise, metal::max(broken.wear, bared.value * depth))
                                         .raised((left - 1.0F) * held.surface.thickness + lip + hole.rise);
        const auto returned = [&]() __attribute__((always_inline)) {
            const auto reverse = face(held, 1.0F, 1.0F, branch(seed, 4U)).surface;
            return strip.over(ragged, reverse, thickness, kept);
        };
        return roll.active() ? returned() : ragged;
    };
    return metal::isfinite(nearest.value) ? torn() : held;
}

#endif
