#pragma once

#include "alloys.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_forging {
    packed_float2 pitch PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Distance between marks pressed into the billet and ground flat, along it and across it. 0 across it makes the rungs of a ladder, 0 along it leaves no marks")
        USUAL(0.0F, 0.03F);
    float mark PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Width of a mark") USUAL(0.003F, 0.02F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth the middle of a mark pushes the layers down") USUAL(0.0005F, 0.004F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row of marks against the row before, in pitches");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Farthest a mark strays from its place, in pitches") USUAL(0.0F, 0.2F);
    float tile PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of a tile cut from the end of the bar and welded beside the next, 0 for a billet seen along its length") USUAL(0.0F, 0.04F);
    float slice PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of a tile as it left the bar, each showing the bar a slice farther in") USUAL(0.001F, 0.02F);
    uint32_t turns PARAMETER(parameter_unit_one, 0, 3, "Quarter turns between one tile and the next around the corner four of them share");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where every other tile is turned over, its layers meeting those of the tiles beside it");
    float bar PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of a bar twisted and welded beside the next, 0 for none") USUAL(0.0F, 0.03F);
    float twist PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Turns a bar takes over a meter") USUAL(10.0F, 100.0F);
    float ground PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the half thickness of a bar ground off, straight lines near its skin at 0 and curls through its axis at 1");
    uint32_t alternating PARAMETER(parameter_unit_one, 0, 1, "1 where every other bar is twisted the other way");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the billet was drawn out in");
    uint32_t seed SEED("Draw of the marks, bars and tiles");
#ifdef __METAL_VERSION__
    auto pressed(const Dual<2> along, const Dual<2> across) const -> Dual<2>;
    auto undone(const struct Surface_location at, const bool beyond) const -> struct Billet_place;
#endif
} material_forging;

typedef struct ROLE(finish, 0.08F) material_pattern_weld {
    material_layering billet MEANING("Two steels forged in alternating beds, folded and ground across. Laminae thinner than a bed alternate again inside it, reversing order between beds");
    material_forging forging MEANING("What was done to the billet before it was ground: marks pressed last, over tiles cut from a bar, over the twist of the bar");
    packed_float3 darkened COLOR("Share of its light the steel an acid darkens keeps, linear Rec.709");
    float etch PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Depth the acid takes from that steel") USUAL(0.000002F, 0.00005F);
    float undercut PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Width over which the step between the steels rounds off") USUAL(0.000005F, 0.0001F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the acid leaves") USUAL(0.25F, 0.6F);
    STAGE
} material_pattern_weld;

typedef struct ROLE(substance, 0.08F) material_pattern_welded_steel {
    material_metal steel MEANING("Steel the acid leaves bright, ground and polished");
    material_pattern_weld pattern;
    STAGE
} material_pattern_welded_steel;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Billet_place {
    Surface_location at;
    Dual<2> weld MEANING("Meters to the weld with the next bar or tile") = FLT_MAX;
};

struct Etched_steel {
    Dual<2> share;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FORGING]

inline auto material_forging::pressed(const Dual<2> along, const Dual<2> across) const -> Dual<2> {
    const bool rows = pitch[1] > 0.0F;
    const float row = rows ? metal::rint(across.value / pitch[1]) : 0.0F;
    return depth * fold(Steps<9U>(), Dual<2>(), [&](const uint index, const Dual<2> sum) {
        const float line = row + float(index / 3U) - 1.0F;
        const float shift = stagger * line;
        const float column = metal::rint(along.value / pitch[0] - shift) + float(index % 3U) - 1.0F;
        const float2 stray = scatter * (2.0F * unit_draws(int2(int(column), int(line)), seed).xy - 1.0F);
        const Dual<2> x = along - (column + shift + stray.x) * pitch[0];
        const Dual<2> y = rows ? across - (line + stray.y) * pitch[1] : Dual<2>();
        const Dual<2> bell = squared(max(1.0F - (squared(x) + squared(y)) * (4.0F / (mark * mark)), 0.0F));
        return rows || line == 0.0F ? sum + bell : sum;
    });
}

inline auto material_forging::undone(const Surface_location at, const bool beyond) const -> Billet_place {
    constexpr uint bar_stream = 1U;
    constexpr uint slices = 64U;

    struct Bar_place {
        Dual_vector<3, 2> at;
        Dual<2> weld = FLT_MAX;
    };

    const auto cell_of = [&](const Dual<2> place, const float width, const bool nearest) {
        const float index = metal::rint(place.value / width);
        return beyond && nearest ? index + metal::copysign(1.0F, place.value - index * width) : index;
    };
    const auto margin = [](const Dual<2> place, const float width) { return 0.5F * width - abs(place - metal::rint(place.value / width) * width); };

    const auto tiled = [&](const Dual_vector<3, 2> drawn) -> Bar_place {
        const Dual<2> sides = margin(drawn[0], tile);
        const Dual<2> ends = margin(drawn[1], tile);
        const bool sideways = sides.value < ends.value;
        const float2 cell(cell_of(drawn[0], tile, sideways), cell_of(drawn[1], tile, !sideways));
        const uint2 odd = uint2(int2(cell) & 1);
        const uint corner = odd.y != 0U ? 3U - odd.x : odd.x;
        const float2 heading = bearing(M_PI_2_F * float((corner * turns) & 3U));
        const float2 facing = mirrored != 0U ? 1.0F - 2.0F * float2(odd) : float2(1.0F);
        const Dual<2> x = (drawn[0] - cell.x * tile) * facing.x;
        const Dual<2> y = (drawn[1] - cell.y * tile) * facing.y;
        const float cut = slice * float(uint(unit_draws(int2(cell), seed).z * float(slices)));
        return {{{{drawn[2] + cut, x * heading.x + y * heading.y, y * heading.x - x * heading.y}}}, select(ends, sides, sideways)};
    };

    const auto twisted = [&](const Bar_place drawn) -> Bar_place {
        const bool whole = tile > 0.0F;
        const float index = whole ? 0.0F : cell_of(drawn.at[1], bar, true);
        const float4 draw = whole ? float4(0.0F) : unit_draws(int2(int(index), 0), branch(seed, bar_stream));
        const float sense = alternating != 0U && (int(index) & 1) != 0 ? -1.0F : 1.0F;
        const auto turn = bearing(drawn.at[0] * (sense * math_tau * twist) + math_tau * draw.x);
        const Dual<2> across = drawn.at[1] - index * bar;
        const Dual<2> rise = drawn.at[2] + (whole ? 0.0F : 0.5F * bar * (1.0F - ground));
        const auto unwound = Dual_vector<3, 2>{{{drawn.at[0] + bar * float(slices) * draw.y, turn[0] * across + turn[1] * rise, turn[0] * rise - turn[1] * across}}};
        return {unwound, whole ? drawn.weld : margin(drawn.at[1], bar)};
    };

    const auto worked = [&]() -> Billet_place {
        const float2 heading = bearing(direction);
        const auto place = at.coordinates();
        const Dual<2> along = place[0] * heading.x + place[1] * heading.y;
        const Dual<2> across = place[1] * heading.x - place[0] * heading.y;
        const Dual_vector<3, 2> level{{{along, across, pitch[0] > 0.0F ? place[2] - pressed(along, across) : place[2]}}};
        const Bar_place sawn = tile > 0.0F ? tiled(level) : Bar_place{level};
        const Bar_place drawn = bar > 0.0F ? twisted(sawn) : sawn;
        const auto lanes = [&](const auto part) { return float3(part(drawn.at[0]), part(drawn.at[1]), part(drawn.at[2])); };
        return {
            {lanes([](const Dual<2> axis) { return axis.value; }),
                lanes([](const Dual<2> axis) { return axis.slope.x; }),
                lanes([](const Dual<2> axis) { return axis.slope.y; }),
                metal::float3x3(lanes([](const Dual<2> axis) { return axis.curvature[0].x; }), lanes([](const Dual<2> axis) { return axis.curvature[0].y; }), lanes([](const Dual<2> axis) {
                    return axis.curvature[1].y;
                }))},
            drawn.weld
        };
    };
    return metal::max3(pitch[0], tile, bar) > 0.0F ? worked() : Billet_place{at};
}

// --- [ETCHING]

inline auto material_pattern_weld::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location face = held.stock.moved(held.stock.normal(), -with<&Dual<2>::value>(held.recess, held.taken));
    const bool laminated = billet.laminae.thickness > 0.0F && billet.laminae.thickness < billet.beds.thickness;
    const auto etched = [&](const Surface_location cut) -> Etched_steel {
        const Strata_point at = restored(billet, cut);
        const Layer ply = billet.bed(at, Layer_grading{});
        const Stratigraphy_sample stack = laminated ? billet.laminated(at, ply, Layer_grading{}) : Stratigraphy_sample{.bed = ply};
        const auto contrast = [&](const Layer band, const material_rhythm rhythm) {
            const float width = rhythm.gradation * rhythm.thickness / (1.0F + metal::abs(rhythm.fading));
            const float shift = width * rhythm.fading * (band.nearest == band.index ? 1.0F : -1.0F);
            const Dual<2> across = coverage(along(band.contact, cut) - shift, metal::length(float2(undercut, 2.0F * width)));
            return (1.0F - 2.0F * across) * along((band.index & 1) != 0 ? -band.resolved : band.resolved, cut);
        };
        const Dual<2> order = contrast(stack.bed, billet.beds);
        return {0.5F * (1.0F - (laminated ? order * contrast(stack.lamina, billet.laminae) : order)), laminated ? branch(stack.bed.key, stack.lamina.key) : stack.bed.key};
    };
    const Billet_place own = forging.undone(face, false);
    const Etched_steel seen = fold(Steps<2U>(own.weld.value < face.footprint() ? 2U : 1U), Etched_steel{}, [&](const uint index, const Etched_steel here) -> Etched_steel {
        const Etched_steel next = etched(index == 0U ? own.at : forging.undone(face, true).at);
        return index == 0U ? next : Etched_steel{mix(next.share, here.share, coverage(-own.weld)), here.key};
    });
    const float4 conductor = held.surface.conductor;
    const auto dark = with<&metal_surface_properties::conductor, &metal_surface_properties::roughness>(
        held.surface, float4(conductor.rgb * float3(darkened), conductor.a), metal::max(roughness, held.surface.roughness));
    const Band_spectrum kept = mix(Band_spectrum(1.0F), Band_spectrum::reflecting(darkened), seen.share.value);
    return held.replaced(dark, seen.share, held.constituent + 1U).raised(seen.share * -etch).with<&Surface_state::conductor, &Surface_state::element>(held.conductor * kept, seen.key);
}

inline auto material_pattern_welded_steel::operator()(const Surface_state held) const -> Surface_state { return held >> steel >> pattern; }

#endif
