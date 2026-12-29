#pragma once

#include "clay_forming.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "motif.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/breakage/chipping.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float heat_hurst = 0.7F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CLAY]

typedef struct SUBJECT(form) material_clay {
    uint32_t name WORD("Name a lot or a figure finds it by");
    float shrinkage PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the pores it lost that the piece shrank by, less where they closed to bubbles, below 0 where it grew") USUAL(0.1F, 1.0F);
    material_mix body MEANING("Fines, sand and grit it was mixed of, with the color, pores and hardness it fires to where its tint and its pores are 1");
    packed_float3 band TINT("Color of the pale band around a heart or a flash that starved of air and burned clean again, over that of the clay beside it, black for none");
    float cracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces that crack in a fire that melts their skin whole") USUAL(0.0F, 0.3F);
    field_response tint TINT("Color a firing in clean air gives it over that color, by the kelvin it reached") FOLLOWS(parameter_unit_kelvin, 800.0F, 2000.0F);
    field_response starved TINT("Color a firing starved of air gives it over that color, by the kelvin it reached") FOLLOWS(parameter_unit_kelvin, 800.0F, 2000.0F);
    field_response pores PARAMETER(
        parameter_unit_one, 0.0F, 8.0F, "Open pores left over those of the body, by the kelvin it reached. Its size, hardness, shine, bend and cracks follow from how far they closed")
        FOLLOWS(parameter_unit_kelvin, 800.0F, 2000.0F);
    float hardening PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Natural logarithm of hardness gained for each share of its volume that closed") USUAL(1.0F, 4.0F);
    float bow PARAMETER(parameter_unit_per_meter, -5.0F, 5.0F, "Bend along and across its face once its skin has melted whole") USUAL(0.0F, 1.0F);
#ifdef __METAL_VERSION__
    [[gnu::noinline]] auto open(const float kelvin) const -> float { return pores.knots.count > 0U ? pores(kelvin).x : 1.0F; }

    [[gnu::noinline]] auto shade(const float3 ground) const -> float3 { return body.matrix.body.stated() ? float3(body.matrix.body.solved().color) : ground; }

    auto length(const float left) const -> float {
        const auto solid = [&](const float share) { return 1.0F - metal::min(share * body.matrix.porosity, 0.9F); };
        return 1.0F - shrinkage * (1.0F - metal::powr(solid(raw()) / solid(left), 1.0F / 3.0F));
    }

    auto melted(const Dual<2> left) const -> Dual<2> {
        const float initial = raw();
        return initial > 0.0F ? squared(saturate(1.0F - left * (1.0F / initial))) : Dual<2>();
    }

    auto hardened(const Dual<2> left) const -> Dual<2> { return exp((1.0F - left) * (hardening * body.matrix.porosity)); }

    auto fired(const float3 own, const Dual<2> porosity, const Dual<2> hardness, const struct Kiln_heat& heat) const -> struct Fired_body;

private:
    auto raw() const -> float { return pores.knots.count > 0U ? pores.knots.first[0].value[0] : 1.0F; }
#endif
} material_clay;

ROWS(material_clay);

typedef struct SUBJECT(color) material_clay_figure {
    material_motif motif MEANING("Drawing it follows, the whole face where that follows no field");
    material_guide wiped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it missing, where a slip was wiped away or a brush ran dry");
    uint32_t clay WORD("Clay it was filled or coated with, none for a stamp, a mold or a carving that shaped the body alone, and that of the body where a slip was scraped off it");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth that clay reaches into the raw body, worn through where more than that is gone") USUAL(0.0005F, 0.006F);
    float rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height it stands over the face, as a slip or the relief of a mold, below 0 for a stamp") USUAL(-0.01F, 0.01F);
    float draft PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance in from its edge over which it gains that height, 0 for upright sides. Equal to its rise, a drawing gives the heights themselves")
        USUAL(0.0F, 0.01F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Exponent of that rise: up to 1 straight, as the draft of a mold, 2 round, as a trailed slip or a gouge") USUAL(1.0F, 3.0F);
    float gape PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Width of the gap it left at its border as it shrank") USUAL(0.0F, 0.0005F);
    float fallen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces that lost it whole, its bed left open") USUAL(0.0F, 0.1F);
} material_clay_figure;

ROWS(material_clay_figure);

typedef struct SUBJECT(form) material_perforations {
    material_fixings holes MEANING("Where they were pierced, none for solid stock");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width and height of each opening") USUAL(0.01F, 0.05F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.25F, "Radius at the corners of each opening, half its width for a round one") USUAL(0.0F, 0.02F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Depth of an opening through the piece") USUAL(0.0F, 0.12F);
    float bevel PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width over which the face turns into the bore") USUAL(0.0F, 0.003F);
} material_perforations;

// --- [KILN]

typedef struct SUBJECT(variation) material_fired_lot {
    uint32_t name WORD("Lot or kind of piece in the layout it answers for. The first entry named after either fires a piece, and the first of all where none is");
    uint32_t clay WORD("Clay it was made of, the first where none is named");
    uint32_t forming WORD("Way it was shaped, the first where none is named");
    uint32_t second WORD("Clay mixed into it");
    float mixture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that second clay") USUAL(0.0F, 0.5F);
    float streak PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between streaks of the two, 0 where they were mixed even") USUAL(0.0F, 0.05F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation between pieces of the share of second clay, bounded to keep its mean, or of log color for a single clay")
        USUAL(0.0F, 0.3F) COLOR_SPREAD;
    float temperature PARAMETER(parameter_unit_kelvin_difference, -500.0F, 500.0F, "Heat it reached over that of the middle of the setting") USUAL(-150.0F, 150.0F);
    float spread PARAMETER(parameter_unit_kelvin_difference, 0.0F, 300.0F, "Standard deviation of that between its pieces") USUAL(0.0F, 40.0F);
    float reduction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its firing starved of air");
    float size PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Standard deviation of the length and height of its pieces over their own") USUAL(0.0F, 0.02F);
    float bow PARAMETER(parameter_unit_per_meter, 0.0F, 2.0F, "Standard deviation of their bend, beside what the heat gave") USUAL(0.0F, 0.2F);
    float age PARAMETER(parameter_unit_year, 0.0F, 1000000.0F, "Years since its pieces were laid, as those of a repair, 0 for as old as the wall") USUAL(0.0F, 100.0F);
} material_fired_lot;

ROWS(material_fired_lot);

typedef struct SUBJECT(color) material_flame {
    material_piece_selection pieces MEANING("Pieces and sides it came by");
    material_patches licked MEANING("Places it reached on such a side, their share the mean over all of them");
    float between PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that variation that lies between pieces, 0 where it reached every one alike and 1 where it reached each wholly or not at all")
        USUAL(0.2F, 0.8F);
    float heat PARAMETER(parameter_unit_kelvin_difference, -500.0F, 500.0F, "Heat it added there") USUAL(0.0F, 150.0F);
    float reduction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the firing it starved that place of air");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth it reached into the face, below which a sanded piece shows the clay as the rest of the kiln left it") USUAL(0.0005F, 0.003F);
    float ash PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Thickness of the glass its ash or salt left where the skin melted") USUAL(0.0F, 0.0003F);
    material_roughness peel MEANING("Rise and fall of that glass, as the orange peel of salt");
    packed_float3 glass COLOR("Color light keeps after crossing that glass and back, linear Rec.709");
    material_patches shed MEANING("Places its glass has come away from since, their share that of the glass it left");
    float scale PARAMETER(parameter_unit_meter,
        0.0F,
        0.02F,
        "Depth of the skin that left with that glass. Within the depth the flame reached it bares the pale band around it, and past that the clay as the rest of the kiln left it")
        USUAL(0.0003F, 0.003F);
} material_flame;

ROWS(material_flame);

typedef struct SUBJECT(pattern) material_kiss_marks {
    material_piece_selection pieces MEANING("Pieces others lay across in the setting, and the sides they touched");
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width each one covered, 0 where none lay on another") USUAL(0.04F, 0.12F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from one to the next, 0 where they touched") USUAL(0.06F, 0.25F);
    float heat PARAMETER(parameter_unit_kelvin_difference, -500.0F, 500.0F, "Heat the covered band missed") USUAL(0.0F, 80.0F);
    float skew PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Standard deviation of their turn from straight across") USUAL(0.0F, 0.1F);
} material_kiss_marks;

typedef struct SUBJECT(color) material_kiln {
    material_fired_lot_rows lots MEANING("What each lot of the layout was made of, how it was shaped and its place in the fire");
    float temperature PARAMETER(parameter_unit_kelvin, 800.0F, 2000.0F, "Peak in the middle of the setting, held for three hours. Four times as long tells like 10 K more")
        USUAL(1100.0F, 1500.0F) PER_PIECE;
    float gradient PARAMETER(parameter_unit_kelvin_difference, -500.0F, 500.0F, "Heat from the foot of the setting to its top") USUAL(0.0F, 120.0F) PER_PIECE;
    float drift PARAMETER(parameter_unit_kelvin_difference, 0.0F, 300.0F, "Standard deviation of heat across one face") USUAL(0.0F, 40.0F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the hottest places on a face") USUAL(0.03F, 0.2F);
    float arris PARAMETER(parameter_unit_kelvin_difference, -300.0F, 300.0F, "Heat an arris gained over its face") USUAL(-40.0F, 60.0F);
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance in from the arris over which that fades") USUAL(0.002F, 0.02F);
    material_flame_rows flames MEANING("Ways the fire came at the pieces, each over the ones before it");
    material_kiss_marks kissed;
    float heart PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the firing the middle of a piece was starved of air");
    float rind PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth air reached from the nearest side, twice as deep in four times the hours") USUAL(0.002F, 0.03F);
    float sintered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a skin melted to glass") USUAL(0.15F, 0.5F);
    uint32_t seed SEED("Draw of the kiln");
#ifdef __METAL_VERSION__
    auto exposure(const Unit_identity unit) const -> struct Kiln_exposure;
    auto distorted(const Unit_identity unit, const material_clay_rows& clays) const -> Unit_distortion;
    MEANING("Pieces laid before their fire, each as long, as high and as bent as its heat left it, the joints around them taking up the rest. A side that was cut stays where the cut left it") auto
    shrunk(const Surface_state& laid, const material_clay_rows& clays) const -> Surface_state;
    auto fired(const Surface_state& held, const struct Kiln_exposure& piece, const material_clay& first, const material_clay_rows& clays, const struct Clay_drawing& drawing) const -> Surface_state;

private:
    auto reached(const Surface_state& held, const struct Kiln_exposure& piece) const -> struct Kiln_heat;
#endif
} material_kiln;

// --- [PIECES]

typedef struct ROLE(substance, 1.0F) material_fired_clay {
    material_units units
        MEANING("Pieces laid in a pattern and the lots they come from. Where their size is 0 it fires the pieces laid before it, whose joints take up what each one shrank, or one undivided "
                "body");
    material_clay_rows clays MEANING("Clays the pieces are made of. A lot names its own, the first answers for one that names none, and without any the surface beneath is fired as it is");
    material_forming_rows formings MEANING("Ways they are shaped, found by a lot in the same way");
    material_clay_figure_rows figures MEANING("Stamps, reliefs, slips and other clays let into them before the fire, each over the ones before it");
    material_kiln kiln;
    material_perforations perforations;
    STAGE
} material_fired_clay;

#ifdef __METAL_VERSION__

struct Kiln_exposure {
    material_fired_lot lot;
    float temperature MEANING("Kelvin the piece reached");
    float4 departure MEANING("Its color, size, bend and heat against its lot, in standard deviations");
};

struct Kiln_heat {
    Dual<2> temperature;
    Dual<2> reduction;
    Dual<2> skin MEANING("Share that still has the face it was fired with");
    float band MEANING("How far the place lies in the band around a heart or a flash, which burned clean again however far it starved");
    Dual<2> ashed MEANING("Share the flame that left most ash reached") = 0.0F;
    uint flame = 0U;
    Dual<2> shed MEANING("Meters of skin gone with the glass it held") = 0.0F;
};

struct Clay_drawing {
    uint clay = 0U;
    Dual<2> share = 0.0F;
    Dual<2> rise = 0.0F;
};

struct Fired_body {
    Band_spectrum color;
    Dual<2> pores;
    Dual<2> hardness;
    Dual<2> glass MEANING("Share of its skin melted to glass");

    [[gnu::always_inline]] auto joined(const Fired_body other, const Dual<2> share, const bool even = false) const -> Fired_body {
        const float part = share.value;
        const auto stirred = [&] { return mix(Pigment::from(color), Pigment::from(other.color), part).opaque(); };
        return {even ? stirred() : mix(color, other.color, part), mix(pores, other.pores, share), mix(hardness, other.hardness, share), mix(glass, other.glass, share)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SETTING]

template <typename Entry, typename Rows>
[[gnu::always_inline]] static inline auto entry_named(const Rows& rows, const uint name) -> Entry {
    const uint found = row_named<&Entry::name>(rows, name);
    return row_at(rows, found < rows.count ? found + 1U : 1U);
}

[[gnu::noinline]] inline auto material_kiln::exposure(const Unit_identity unit) const -> Kiln_exposure {
    const uint named = row_where(lots, [&](const uint index) { return lots.first[index].name == unit.lot || lots.first[index].name == unit.kind; });
    const material_fired_lot lot = row_at(lots, named < lots.count ? named + 1U : 1U);
    const float4 departure = normal_draws(int2(as_type<int>(unit.element), 1), seed);
    const float range = metal::min(metal::sqrt(3.0F) * lot.stray, metal::min(lot.mixture, 1.0F - lot.mixture));
    const float mixture = range > 0.0F ? lot.mixture + range * (1.0F - 2.0F * normal_survival(departure.x)) : lot.mixture;
    return {with<&material_fired_lot::mixture>(lot, mixture), temperature + lot.temperature + gradient * (unit.standing - 0.5F) + lot.spread * departure.w, departure};
}

[[gnu::noinline]] inline auto material_kiln::distorted(const Unit_identity unit, const material_clay_rows& clays) const -> Unit_distortion {
    const Kiln_exposure piece = exposure(unit);
    const auto response = [&](const uint name) __attribute__((noinline)) {
        const material_clay clay = entry_named<material_clay>(clays, name);
        const float own = clay.open(piece.temperature);
        const float middle = clay.open(temperature);
        return float3(clay.length(middle) - clay.length(own), clay.bow * clay.melted(own).value, clay.hardened(1.0F + own - middle).value);
    };
    const float3 first = response(piece.lot.clay);
    const float3 body = piece.lot.mixture > 0.0F ? metal::mix(first, response(piece.lot.second), piece.lot.mixture) : first;
    return {float2(body.x + piece.lot.size * piece.departure.y), float2(body.y * metal::sign(piece.departure.z) + piece.lot.bow * piece.departure.z), body.z};
}

[[gnu::always_inline]] inline auto material_kiln::shrunk(const Surface_state& laid, const material_clay_rows& clays) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const Surface_location wall = laid.site * wall_axes;
        const Surface_unit unit = laid.unit;
        const float3 extent(unit.half_extent);
        const auto drawn_back = [&](const Dual<2> side, const float3 along, const float3 half_extent, const float2 strain) __attribute__((always_inline)) {
            const Dual_vector<2, 2> normal = border_normal(wall, side);
            return side + abs(dot(normal, along.xy)) * (half_extent.x * strain.x) + abs(dot(normal, float2(-along.y, along.x))) * (half_extent.y * strain.y);
        };
        const Unit_distortion change = distorted(unit.own, clays);
        const auto reduced = [&] {
            const auto moved = [&](const Surface_corner::Offset side) { return Surface_corner::Offset(drawn_back(side.field(), float3(unit.along), extent, change.strain)); };
            return with<&Surface_corner::across, &Surface_corner::along>(laid.corner, moved(laid.corner.across), moved(laid.corner.along));
        };
        const Surface_corner corner = unit.sawn == 0U ? reduced() : laid.corner;
        const Dual<2> edge = laid.edge + corner.visibility * (corner.distance() - laid.corner.distance());
        const auto widened = [&]() __attribute__((always_inline)) {
            const Dual<2> beyond = laid.gap - max(laid.edge, 0.0F);
            return max(edge, 0.0F) + max(drawn_back(beyond, float3(unit.neighbor_along), float3(unit.neighbor_half_extent), distorted(unit.neighbor, clays).strain), 0.0F);
        };
        const Dual<2> gap = laid.gap.value > 0.0F && unit.neighbor.element != 0U ? widened() : laid.gap;
        const Dual<2> bow = material_crown{}.raised(unit.within, extent.xy, edge, 0.5F * change.curvature * extent.xy * extent.xy);
        const Surface_state finished = faced(laid)
                                           .with<&Surface_state::edge, &Surface_state::corner, &Surface_state::gap, &Surface_state::bed, &Surface_state::unit>(
                                               edge, corner, gap, laid.bed + bow, with<&Surface_unit::half_extent>(unit, metal::packed_float3(extent * float3(1.0F - change.strain, 1.0F))))
                                           .raised(bow);
        return laid.gap_depth > 0.0F ? finished : recessed(finished);
    });
}

// --- [FIRE]

[[gnu::always_inline]] inline auto material_kiln::reached(const Surface_state& held, const Kiln_exposure& piece) const -> Kiln_heat {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Kiln_heat {
        constexpr float most = 0.99F;
        const auto bordered = [](const Dual<2> share) { return metal::max(4.0F * share.value * (1.0F - share.value) - math_tau * share.variance, 0.0F); };

        const Opened_body body = Opened_body::of(held);
        const Dual<2> face = 1.0F - body.deeper(0.0F, metal::max(rind, finest_relief));
        const uint setting = branch(seed, 2U);
        const auto crossed = [&] {
            const float4 draw = unit_draws(int2(as_type<int>(held.element), 0), setting);
            const float apart = metal::max(kissed.pitch, kissed.band);
            return periodic_coverage(plane_axis(held.unit.within, bearing(kissed.skew * normal_quantile(draw.x))) + apart * draw.y, apart, kissed.band) * face;
        };
        const Dual<2> covered = kissed.band > 0.0F && kissed.pieces.holds(held.unit, setting) ? crossed() : Dual<2>();
        const Dual<2> uneven = drift > 0.0F ? rough(held.stock, patch, heat_hurst, branch(seed, 1U)) * drift : Dual<2>();
        const Dual<2> rimmed = arris != 0.0F && held.unit.sawn == 0U ? bordering(held, -min(held.edge, 0.0F), margin) * (arris * face) : Dual<2>();
        const Dual<2> core = heart > 0.0F && rind > 0.0F ? body.deeper(0.5F * rind, 1.5F * rind) : Dual<2>();
        const Kiln_heat still{
            piece.temperature + uneven + rimmed - covered * kissed.heat, 1.0F - (1.0F - core * heart) * (1.0F - piece.lot.reduction), 1.0F - body.deeper(0.0F, finest_relief), bordered(core) * heart
        };
        return fold(Steps<field_rows_limit>(flames.count), still, [&](const uint index, const Kiln_heat before) __attribute__((always_inline)) {
            const material_flame flame = flames.first[index];
            const uint stream = branch(seed, flame.licked.seed + 4U);
            const auto licked = [&]() __attribute__((always_inline)) {
                const float apart = metal::min(flame.between, most);
                const float mean = normal_quantile(metal::clamp(flame.licked.share, 1.0F - most, most));
                const float own = normal_draws(int2(as_type<int>(held.element), 0), stream).x;
                const Dual<2> there = flame.licked(held.stock, Dual<2>((metal::sqrt(apart) * own + mean) * metal::rsqrt(1.0F - apart) - mean));
                const float reach = metal::max(flame.depth, finest_relief);
                const Dual<2> met = there * (1.0F - covered);
                const Dual<2> sound = met * (1.0F - body.deeper(0.0F, reach));
                const Dual<2> gone = flame.ash > 0.0F && flame.scale > 0.0F ? flame.shed(held.stock) : Dual<2>();
                const Dual<2> share = gone.value > 0.0F ? mix(sound, met * (1.0F - body.deeper(-flame.scale, reach - flame.scale)), gone) : sound;
                const Dual<2> left = sound * (1.0F - gone);
                const bool glazed = flame.ash > 0.0F && left.value > before.ashed.value;
                return Kiln_heat{
                    before.temperature + share * flame.heat,
                    1.0F - (1.0F - before.reduction) * (1.0F - share * flame.reduction),
                    before.skin * (1.0F - met * gone),
                    metal::min(before.band + bordered(share) * flame.reduction, 1.0F),
                    glazed ? left : before.ashed,
                    glazed ? index : before.flame,
                    before.shed + met * gone * flame.scale
                };
            };
            return flame.pieces.holds(held.unit, stream) ? licked() : before;
        });
    });
}

[[gnu::always_inline]] inline auto material_clay::fired(const float3 own, const Dual<2> porosity, const Dual<2> hardness, const Kiln_heat& heat) const -> Fired_body {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Fired_body {
        const Dual<2> kelvin = heat.temperature;
        const float lost = kelvin.variance + metal::length_squared(kelvin.slope) / 12.0F;
        const auto shaded = [&](const field_response& answer, const float3 over)
                                __attribute__((noinline)) { return Band_spectrum::reflecting(tinted(own, answer.knots.count > 0U ? over * answer(kelvin.value, lost).rgb : over)); };
        const Band_spectrum clean = shaded(tint, metal::any(float3(band) > 0.0F) ? metal::mix(float3(1.0F), float3(band), heat.band) : float3(1.0F));
        const Dual<2> left = pores.knots.count > 0U ? pores(kelvin) : Dual<2>(1.0F);
        const Fired_body aired{clean, saturate(porosity * left), hardness * hardened(left), melted(left)};
        const bool airless = starved.knots.count > 0U && heat.reduction.value > 0.0F;
        return airless ? aired.joined(with<&Fired_body::color>(aired, shaded(starved, float3(1.0F))), saturate(heat.reduction * (1.0F - heat.band)), true) : aired;
    });
}

[[gnu::always_inline]] inline auto material_kiln::fired(
    const Surface_state& held, const Kiln_exposure& piece, const material_clay& first, const material_clay_rows& clays, const Clay_drawing& drawing) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float glass_index = 1.52F;
        const material_fired_lot lot = piece.lot;
        const Kiln_heat heat = reached(held, piece);
        const float3 base = first.shade(held.surface.base.rgb);
        const Fired_body own = first.fired(base, held.pores, held.hardness, heat);
        const auto kneaded = [&]() __attribute__((always_inline)) {
            const bool even = lot.streak <= 0.0F;
            const Dual<2> share = even ? Dual<2>(lot.mixture) : patches(rough(held.stock, lot.streak, heat_hurst, branch(seed, 3U)), lot.mixture, 1.0F);
            const material_clay second = entry_named<material_clay>(clays, lot.second);
            return own.joined(second.fired(second.shade(held.surface.base.rgb), second.body.matrix.porosity, second.body.matrix.body.resistance(held.hardness), heat), share, even);
        };
        const Fired_body body = lot.mixture > 0.0F ? kneaded() : own;
        const Band_spectrum grain = Pigment::from(held.bands()).absorption;
        const Band_spectrum burnt =
            Pigment::from(body.color).absorption.mapped(Pigment::from(base).absorption, [](const float4 fired, const float4 stated) { return fired / metal::max(stated, FLT_EPSILON); });
        const Fired_body grained = with<&Fired_body::color>(body, Pigment{grain * burnt, 1.0F}.opaque());
        const auto figured = [&]() __attribute__((always_inline)) {
            const material_clay clay = entry_named<material_clay>(clays, drawing.clay);
            return grained.joined(clay.fired(clay.shade(held.surface.base.rgb), clay.body.matrix.porosity, clay.body.matrix.body.resistance(held.hardness), heat), drawing.share);
        };
        const Fired_body clay = drawing.share.value > 0.0F ? figured() : grained;
        const Dual<2> glass = clay.glass * heat.skin;
        const float3 color = lot.mixture > 0.0F ? clay.color.color() : tinted(clay.color.color(), float3(metal::exp(lot.stray * piece.departure.x)));
        const auto face = with<&shading_surface_properties::roughness, &shading_surface_properties::metamerism>(
            recolored(held.surface, color), mixed_roughness(held.surface.roughness, sintered, glass.value), clay.color.metamerism());
        struct Finish {
            shading_surface_properties surface;
            Dual<2> coat;
        };
        const auto ashed = [&]() __attribute__((always_inline)) {
            const material_flame flame = flames.first[heat.flame];
            const Dual<2> melted = heat.ashed * glass;
            const Dual<2> thickness = max(flame.ash + flame.peel(held.stock, branch(seed, flame.licked.seed)) - max(held.surroundings.worn, 0.0F), 0.0F);
            return Finish{phase_mixed(face, overlaid(face, float3(flame.glass), glass_index, sintered, thickness.value), melted.value), held.coat + melted * thickness};
        };
        const Finish shown = heat.ashed.value > 0.0F ? ashed() : Finish{face, held.coat};
        return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::hardness, &Surface_state::heat, &Surface_state::age>(
            shown.surface, held.height - heat.shed, shown.coat - heat.shed, clay.pores, clay.hardness, heat.temperature.value, lot.age > 0.0F ? metal::min(held.age, lot.age) : held.age);
    });
}

// --- [PIECES]

[[gnu::always_inline]] inline auto material_fired_clay::operator()(const Surface_state held) const -> Surface_state {
    const bool raw = !units.divided() && metal::isfinite(held.bed.value) && held.unit.own.element != 0U && present(float3(held.unit.half_extent).xy) && held.heat <= 0.0F;
    const auto formed = [&]() __attribute__((always_inline)) { return units.laid(held, [&](const Unit_identity unit, const float3, const float2) { return kiln.distorted(unit, clays); }); };
    const Surface_state piece = raw ? kiln.shrunk(held, clays) : formed();
    const auto pierced_through = [&] { return perforations.holes.nearest(piece).covered(0.5F * float2(perforations.size), perforations.corner, perforations.bevel) * unit_coverage(piece.edge); };
    const Dual<2> hole = perforations.depth > 0.0F ? pierced_through() : Dual<2>();
    const Surface_state bored = hole.value > 0.0F ? broken_off(piece, Chipped{hole * perforations.depth, hole}) : piece;
    const Kiln_exposure fire = kiln.exposure(bored.unit.own);
    const material_clay clay = entry_named<material_clay>(clays, fire.lot.clay);
    const float kelvin = fire.temperature;
    const float openness = clay.open(kelvin);
    const Surface_state shaped = entry_named<material_forming>(formings, fire.lot.forming).shaped(bored, clay.body, clay.cracking * clay.melted(openness).value);
    const auto drawn = [&]() __attribute__((noinline)) -> Clay_drawing {
        const Tile_frame frame = Tile_frame::of(shaped.unit);
        const Opened_body body = Opened_body::of(shaped);
        const float own = clay.length(openness);
        return fold(Steps<field_rows_limit>(figures.count), Clay_drawing{}, [&](const uint index, const Clay_drawing before) {
            const material_clay_figure figure = figures.first[index];
            const auto pressed = [&] {
                const Motif_trace mark = figure.motif.traced(shaped, frame);
                const Dual<2> kept = 1.0F - saturate(figure.wiped(mark.place));
                const Dual<2> cover = shape_coverage(mark.edge) * kept;
                const auto drafted = [&] { return crowned(metal::max(figure.fullness, 1.0F), true)(mark.edge * (1.0F / figure.draft) + 1.0F) * kept; };
                const Dual<2> height = figure.rise * (figure.draft > 0.0F ? drafted() : cover);
                const float thickness = figure.depth + metal::max(figure.rise, 0.0F);
                const auto filled = [&] {
                    const Dual<2> left = 1.0F - body.deeper(0.9F * thickness, thickness);
                    const Dual<2> share = cover * left;
                    const Dual<2> under = before.share * (1.0F - share);
                    const bool other = figure.clay != clay.name;
                    const Dual<2> gap = figure.gape > 0.0F ? crowned(1.0F)(mark.edge * (2.0F / figure.gape)) * left * (0.5F * farthest_deviation * figure.gape) : Dual<2>();
                    const material_clay filling = entry_named<material_clay>(clays, figure.clay);
                    const Dual<2> sunk = share * (thickness * (own - filling.length(filling.open(kelvin))));
                    return Clay_drawing{other && share.value > under.value ? figure.clay : before.clay, other ? max(share, under) : under, before.rise + height - sunk - gap};
                };
                const auto emptied = [&] { return Clay_drawing{before.clay, before.share * (1.0F - cover), before.rise - cover * figure.depth}; };
                const bool fallen = unit_draws(int4(as_type<int>(shaped.element), 0, 0, 5), figure.motif.seed).x < figure.fallen;
                return figure.clay == 0U || thickness == 0.0F ? Clay_drawing{before.clay, before.share, before.rise + height} : fallen ? emptied() : filled();
            };
            return figure.motif.pieces.holds(shaped.unit, figure.motif.seed) ? pressed() : before;
        });
    };
    const Clay_drawing drawing = figures.count > 0U ? drawn() : Clay_drawing{};
    return pierced(kiln.fired(shaped.raised(drawing.rise), fire, clay, clays, drawing), 1.0F - hole.value);
}

#endif
