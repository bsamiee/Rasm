#pragma once

#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "forming.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/gaussian_field.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float heat_hurst = 0.7F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_clay {
    uint32_t name WORD("Name a lot or an inlay finds it by");
    material_mix body MEANING("Fines, sand and grit it was mixed of, in the color it fires to where its tint is 1");
    packed_float3 color COLOR("That color, linear Rec.709, in place of the one the body states, black to keep that one");
    field_response tint TINT("Color a firing in clean air gives it over that color, by the kelvin it reached");
    field_response starved TINT("Color a firing starved of air gives it over that color, by the kelvin it reached");
    field_response pores PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Open pores left over those of the body, by the kelvin it reached");
    field_response glass PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its skin melted to glass, by the kelvin it reached");
    field_response hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs hardness over 10, by the kelvin it reached");
    field_response shrinkage PARAMETER(parameter_unit_one, -0.2F, 0.5F, "Share of its length lost since the mold, by the kelvin it reached");
    field_response bow PARAMETER(parameter_unit_per_meter, -5.0F, 5.0F, "Bend it took along and across its face, by the kelvin it reached");
    field_response cracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces that cracked in the fire, by the kelvin they reached");
#ifdef __METAL_VERSION__
    auto fired(const float3 own, const struct Kiln_heat heat, const Dual<2> hardened) const -> struct Fired_body;
#endif
} material_clay;

ROWS(material_clay);

typedef struct material_fired_lot {
    uint32_t name WORD("Lot or kind of piece in the layout it answers for. Pieces no entry is named after draw one by its share");
    float share SHARE("Share of the pieces delivered, against those of the other lots");
    uint32_t clay WORD("Clay it was made of, the first where none is named");
    uint32_t forming WORD("Way it was shaped, the first where none is named");
    uint32_t flame WORD("Flame that came by it, the first where none is named");
    uint32_t second WORD("Clay mixed into it");
    float mixture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that second clay") USUAL(0.0F, 0.5F);
    float streak PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between streaks of the two, 0 where they were mixed even") USUAL(0.0F, 0.05F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation between its pieces of the natural logarithm of color") USUAL(0.0F, 0.3F);
    float temperature PARAMETER(parameter_unit_kelvin, -500.0F, 500.0F, "Kelvin it fired over the middle of the setting") USUAL(-150.0F, 150.0F);
    float spread PARAMETER(parameter_unit_kelvin, 0.0F, 300.0F, "Standard deviation of that between its pieces") USUAL(0.0F, 40.0F);
    float reduction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its firing starved of air");
    float size PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Standard deviation of the length and height of its pieces over their own") USUAL(0.0F, 0.02F);
    float bow PARAMETER(parameter_unit_per_meter, 0.0F, 2.0F, "Standard deviation of their bend, beside what the heat gave") USUAL(0.0F, 0.2F);
} material_fired_lot;

ROWS(material_fired_lot);

typedef struct material_flame {
    uint32_t name WORD("Name a lot finds it by");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces it licked") USUAL(0.0F, 0.4F);
    uint32_t faces PARAMETER(parameter_unit_one, 0, 7, "Sides it reached, 1 the laid face, 2 the ends and 4 the beds added together, 0 for all");
    material_patches licked MEANING("Places it reached on such a side, their share the mean over all of them");
    float between PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that variation that lies between pieces, 0 where it reached every one alike and 1 where it reached each wholly or not at all")
        USUAL(0.2F, 0.8F);
    float heat PARAMETER(parameter_unit_kelvin, -500.0F, 500.0F, "Kelvin it added there") USUAL(0.0F, 150.0F);
    float reduction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the firing it starved that place of air");
    float ash PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Thickness of the glass its ash or salt left where the skin melted") USUAL(0.0F, 0.0003F);
    packed_float3 glass COLOR("Color light keeps after crossing that glass and back, linear Rec.709");
} material_flame;

ROWS(material_flame);

typedef struct material_kiss_marks {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces others lay across in the setting") USUAL(0.0F, 0.2F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width each one covered") USUAL(0.04F, 0.12F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from one to the next, 0 where they touched") USUAL(0.06F, 0.25F);
    float heat PARAMETER(parameter_unit_kelvin, -500.0F, 500.0F, "Kelvin the covered band missed") USUAL(0.0F, 80.0F);
    float skew PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Standard deviation of their turn from straight across") USUAL(0.0F, 0.1F);
} material_kiss_marks;

typedef struct material_kiln {
    material_fired_lot_rows lots MEANING("Lots delivered in one blend, each with its clay, its forming and its place in the fire");
    packed_float2 pack PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length along a course and height up the wall laid from one pack, 0 for pieces mixed one by one") USUAL(0.0F, 3.0F);
    float coherence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of the pieces of one pack, in lot and in place in the setting");
    float temperature PARAMETER(parameter_unit_kelvin, 800.0F, 2000.0F, "Peak in the middle of the setting") USUAL(1100.0F, 1500.0F) PER_PIECE;
    float gradient PARAMETER(parameter_unit_kelvin, -500.0F, 500.0F, "Kelvin from the foot of the setting to its top") USUAL(0.0F, 120.0F) PER_PIECE;
    float drift PARAMETER(parameter_unit_kelvin, 0.0F, 300.0F, "Standard deviation of heat across one face") USUAL(0.0F, 40.0F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between hot and cool places of a face") USUAL(0.03F, 0.2F);
    float arris PARAMETER(parameter_unit_kelvin, -300.0F, 300.0F, "Kelvin an arris gained over its face") USUAL(-40.0F, 60.0F);
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance in from the arris over which that fades") USUAL(0.002F, 0.02F);
    material_flame_rows flames MEANING("Ways the fire came at the pieces");
    material_kiss_marks kissed;
    float heart PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the firing the middle of a piece was starved of air");
    float rind PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth air reached from the nearest side") USUAL(0.002F, 0.03F);
    float sintered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a skin melted to glass") USUAL(0.15F, 0.5F);
    uint32_t seed SEED("Draw of the kiln");
#ifdef __METAL_VERSION__
    auto exposure(const Unit_identity unit, const float3 center, const float2 period) const -> struct Kiln_exposure;
    auto distorted(const Unit_identity unit, const float3 center, const float2 period, const material_clay_rows clays) const -> Unit_distortion;
    auto reached(const Surface_state held, const struct Kiln_exposure piece) const -> struct Kiln_heat;
    auto fired(const Surface_state held, const struct Kiln_exposure piece, const material_clay_rows clays, const uint inlaid = 0U, const Dual<2> share = 0.0F) const -> Surface_state;
#endif
} material_kiln;

#ifdef __METAL_VERSION__

struct Kiln_exposure {
    material_fired_lot lot;
    material_flame flame;
    float temperature MEANING("Kelvin the piece reached");
    float reach MEANING("How much more of a side the flame reached on this piece, in standard deviations of its patches");
    float4 draw MEANING("Whether the flame licked it, whether others crossed it, and the place and turn of those");
    float4 departure MEANING("Its color, size, bend and heat against its lot, in standard deviations");
};

struct Kiln_heat {
    Dual<2> temperature;
    Dual<2> reduction;
    Dual<2> licked MEANING("Share the flame reached");
    Dual<2> skin MEANING("Share that still has the face it was fired with");
};

struct Fired_body {
    Band_spectrum absorbed;
    Dual<2> pores;
    Dual<2> glass;
    Dual<2> hardness;

    auto joined(const Fired_body other, const Dual<2> share) const -> Fired_body {
        return {mix(absorbed, other.absorbed, share.value), mix(pores, other.pores, share), mix(glass, other.glass, share), mix(hardness, other.hardness, share)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLAY]

[[gnu::always_inline]] inline auto material_clay::fired(const float3 own, const Kiln_heat heat, const Dual<2> hardened) const -> Fired_body {
    const Dual<2> kelvin = heat.temperature;
    const float lost = kelvin.variance + metal::length_squared(kelvin.slope) / 12.0F;
    const float airless = starved.knots.count > 0U ? metal::saturate(heat.reduction.value) : 0.0F;
    const auto shaded = [&](const field_response answer) { return Pigment::from(answer.knots.count > 0U ? tinted(own, answer(kelvin.value, lost).rgb) : own).absorption; };
    const auto answered = [&](const field_response answer, const Dual<2> absent) { return answer.knots.count > 0U ? answer(kelvin) : absent; };
    const Band_spectrum clean = shaded(tint);
    return {airless > 0.0F ? mix(clean, shaded(starved), airless) : clean, answered(pores, 1.0F), answered(glass, 0.0F), answered(hardness, hardened)};
}

template <auto Response>
static inline auto clay_answer(const material_clay_rows clays, const uint name, const float kelvin, const float absent) -> float4 {
    const auto answered = [&] {
        const uint found = row_named<&material_clay::name>(clays, name);
        const field_response answer = clays.first[found < clays.count ? found : 0U].*Response;
        return answer.knots.count > 0U ? answer(kelvin) : float4(absent);
    };
    return clays.count > 0U ? answered() : float4(absent);
}

// --- [SETTING]

inline auto material_kiln::exposure(const Unit_identity unit, const float3 center, const float2 period) const -> Kiln_exposure {
    const auto drawn = [&](const uint stream) { return unit_draws(int2(as_type<int>(unit.element), as_type<int>(stream)), seed); };
    const auto packed_draw = [&](const uint stream) { return correlated_draw(drawn(stream).x, center.xy, float2(pack), coherence, period, branch(seed, stream), 1.0F); };
    const auto delivered = [&]() -> material_fired_lot {
        const auto stated = [&](const uint name) { return name != 0U ? row_named<&material_fired_lot::name>(lots, name) : lots.count; };
        const uint own = stated(unit.lot);
        const uint found = own < lots.count ? own : stated(unit.kind);
        return lots.first[found < lots.count ? found : row_drawn<&material_fired_lot::share, &material_fired_lot::name>(lots, packed_draw)];
    };
    const material_fired_lot lot = lots.count > 0U ? delivered() : material_fired_lot{};
    const material_flame flame = entry_named<material_flame>(flames, lot.flame);
    const float4 departure = normal_quantile(drawn(1U));
    const auto reach = [&] {
        constexpr float most = 0.99F;
        const float apart = metal::min(flame.between, most);
        const float mean = normal_quantile(metal::clamp(flame.licked.share, 1.0F - most, most));
        return (metal::sqrt(apart) * normal_quantile(drawn(3U).x) + mean) * metal::rsqrt(1.0F - apart) - mean;
    };
    return {lot, flame, temperature + lot.temperature + gradient * (packed_draw(2U) - 0.5F) + lot.spread * departure.w, flame.between > 0.0F ? reach() : 0.0F, drawn(0U), departure};
}

inline auto material_kiln::distorted(const Unit_identity unit, const float3 center, const float2 period, const material_clay_rows clays) const -> Unit_distortion {
    const Kiln_exposure piece = exposure(unit, center, period);
    const uint clay = piece.lot.clay;
    const auto firm = [&](const float kelvin) { return clay_answer<&material_clay::hardness>(clays, clay, kelvin, 1.0F).x; };
    const auto shrunk = [&](const float kelvin) { return clay_answer<&material_clay::shrinkage>(clays, clay, kelvin, 0.0F).x; };
    const float strain = shrunk(piece.temperature) - shrunk(temperature) + piece.lot.size * piece.departure.y;
    const float2 bent = clay_answer<&material_clay::bow>(clays, clay, piece.temperature, 0.0F).xy * metal::sign(piece.departure.z) + piece.lot.bow * piece.departure.z;
    return {float2(strain), bent, safe_div(firm(piece.temperature), firm(temperature), 1.0F)};
}

// --- [FIRE]

[[gnu::always_inline]] inline auto material_kiln::reached(const Surface_state held, const Kiln_exposure piece) const -> Kiln_heat {
    const Opened_body body = Opened_body::of(held);
    const Dual<2> face = 1.0F - body.deeper(0.0F, metal::max(rind, finest_relief));
    const auto crossed = [&] {
        const float pitch = metal::max(kissed.pitch, kissed.band);
        const Dual<2> along = plane_axis(held.unit.within, bearing(kissed.skew * normal_quantile(piece.draw.w))) + pitch * piece.draw.z;
        return periodic_coverage(along, pitch, kissed.band) * face;
    };
    const Dual<2> covered = piece.draw.y < kissed.share && kissed.band > 0.0F ? crossed() : Dual<2>();
    const material_flame flame = piece.flame;
    const Dual<2> licked = piece.draw.x < flame.share && on_side(held.unit, flame.faces) ? flame.licked(held.stock, Dual<2>(piece.reach)) * (face * (1.0F - covered)) : Dual<2>();
    const Dual<2> uneven = drift > 0.0F ? rough(held.stock, patch, heat_hurst, branch(seed, 1U)) * drift : Dual<2>();
    const Dual<2> rimmed = arris != 0.0F && margin > 0.0F && held.unit.sawn == 0U ? exp(min(held.edge, 0.0F) * (1.0F / margin)) * (arris * face) : Dual<2>();
    const Dual<2> core = heart > 0.0F && rind > 0.0F ? body.deeper(0.5F * rind, 1.5F * rind) * heart : Dual<2>();
    return {
        piece.temperature + uneven + rimmed + licked * flame.heat - covered * kissed.heat,
        1.0F - (1.0F - licked * flame.reduction) * (1.0F - core) * (1.0F - piece.lot.reduction),
        licked,
        1.0F - body.deeper(0.0F, finest_relief)
    };
}

[[gnu::always_inline]] inline auto material_kiln::fired(const Surface_state held, const Kiln_exposure piece, const material_clay_rows clays, const uint inlaid, const Dual<2> share) const
    -> Surface_state {
    constexpr float glass_index = 1.52F;
    const material_fired_lot lot = piece.lot;
    const material_flame flame = piece.flame;
    const Kiln_heat heat = reached(held, piece);
    const material_clay first = entry_named<material_clay>(clays, lot.clay);
    const float3 body = first.body.matrix.body.stated() ? float3(first.body.matrix.body.solved().color) : held.surface.base.rgb;
    const auto ripened = [&](const material_clay clay) {
        const float3 own = clay.body.matrix.body.stated() ? float3(clay.body.matrix.body.solved().color) : body;
        return clay.fired(metal::any(float3(clay.color) > 0.0F) ? float3(clay.color) : own, heat, held.hardness);
    };
    const auto other = [&](const uint name) { return ripened(entry_named<material_clay>(clays, name)); };
    const auto streaks = [&] { return patches(rough(held.stock, lot.streak, heat_hurst, branch(seed, 2U)), lot.mixture, 1.0F); };
    const Fired_body own = ripened(first);
    const Fired_body mixed_body = lot.mixture > 0.0F ? own.joined(other(lot.second), lot.streak > 0.0F ? streaks() : Dual<2>(lot.mixture)) : own;
    const Fired_body clay = share.value > 0.0F ? mixed_body.joined(other(inlaid), share) : mixed_body;
    const Band_spectrum raw = Pigment::from(Band_spectrum::reflecting(held.surface.base.rgb, held.surface.metamerism)).absorption;
    const Band_spectrum changed = clay.absorbed.mapped(Pigment::from(body).absorption, [](const float4 burnt, const float4 stated) { return burnt / metal::max(stated, FLT_EPSILON); });
    const Band_spectrum baked = Pigment{raw * changed, 1.0F}.opaque();
    const float3 color = tinted(baked.color(), float3(metal::exp(lot.stray * piece.departure.x)));
    const Dual<2> glass = clay.glass * heat.skin;
    const float shine = mixed_roughness(held.surface.roughness, sintered, glass.value);
    const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::metamerism>(recolored(held.surface, color), shine, baked.metamerism());
    const Dual<2> melted = heat.licked * glass;
    const Dual<2> ash = max(flame.ash - max(held.surroundings.worn, 0.0F), 0.0F);
    const auto ashed = [&] { return phase_mixed(face, overlaid(face, float3(flame.glass), glass_index, sintered, ash.value), melted.value); };
    const Dual<2> laid = melted * ash;
    return held.with<&Surface_state::surface, &Surface_state::coat, &Surface_state::pores, &Surface_state::hardness, &Surface_state::heat>(
        laid.value > 0.0F ? ashed() : face, held.coat + laid, held.pores * clay.pores, clay.hardness, heat.temperature.value);
}

#endif
