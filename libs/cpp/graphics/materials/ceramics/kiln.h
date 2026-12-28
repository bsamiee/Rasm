#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "forming.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/gathering.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float heat_hurst = 0.7F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_clay {
    uint32_t name WORD("Name a lot finds it by");
    packed_float3 color COLOR("Color it fires to where its tint is 1, linear Rec.709, black for the color of the body it is fired with");
    field_response tint TINT("Color a firing in clean air gives it over that color, by the kelvin it reached");
    field_response starved TINT("Color a firing starved of air gives it over that color, by the kelvin it reached");
    field_response pores PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Open pores left over those of the body, by the kelvin it reached");
    field_response glass PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its skin melted to glass, by the kelvin it reached");
    field_response hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs hardness over 10, by the kelvin it reached");
    field_response shrinkage PARAMETER(parameter_unit_one, -0.2F, 0.5F, "Share of its length lost since the mold, by the kelvin it reached");
    field_response bow PARAMETER(parameter_unit_per_meter, -5.0F, 5.0F, "Bend it took along and across its face, by the kelvin it reached");
    field_response cracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces that cracked in the fire, by the kelvin they reached");
#ifdef __METAL_VERSION__
    auto fired(const float3 body, const struct Kiln_heat heat, const Dual<2> hardened) const -> struct Fired_body;
#endif
} material_clay;

ROWS(material_clay);

typedef struct material_fired_lot {
    uint32_t name WORD("Lot or kind of unit in the layout it answers for, the first answering where none is named after either");
    float share SHARE("Share of the pieces delivered, against those of the other lots");
    uint32_t clay WORD("Clay it was molded from, the first where none is named");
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
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces it licked") USUAL(0.0F, 0.4F);
    material_patches licked MEANING("Places it reached on the face of such a piece");
    float heat PARAMETER(parameter_unit_kelvin, -500.0F, 500.0F, "Kelvin it added there") USUAL(0.0F, 150.0F);
    float reduction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the firing it starved that place of air");
    float ash PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Thickness of the glass its ash or salt left where the skin melted") USUAL(0.0F, 0.0003F);
    packed_float3 glass COLOR("Color light keeps after crossing that glass and back, linear Rec.709");
} material_flame;

typedef struct material_kiss_marks {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces others lay across in the setting") USUAL(0.0F, 0.2F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width each one covered") USUAL(0.04F, 0.12F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from one to the next, 0 where they touched") USUAL(0.06F, 0.25F);
    float heat PARAMETER(parameter_unit_kelvin, -500.0F, 500.0F, "Kelvin the covered band missed") USUAL(0.0F, 80.0F);
    float skew PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Standard deviation of their turn from straight across") USUAL(0.0F, 0.1F);
} material_kiss_marks;

typedef struct material_kiln {
    material_clay_rows clays MEANING("Clays the pieces were made of, the first answering for a lot that names none");
    material_fired_lot_rows lots MEANING("Lots delivered in one blend, each with its clay and its place in the fire");
    packed_float2 pack PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length along a course and height up the wall laid from one pack, 0 for pieces mixed one by one") USUAL(0.0F, 3.0F);
    float coherence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of the pieces of one pack, in lot and in place in the setting");
    float temperature PARAMETER(parameter_unit_kelvin, 800.0F, 2000.0F, "Peak in the middle of the setting") USUAL(1100.0F, 1500.0F) PER_PIECE;
    float gradient PARAMETER(parameter_unit_kelvin, -500.0F, 500.0F, "Kelvin from the foot of the setting to its top") USUAL(0.0F, 120.0F) PER_PIECE;
    float drift PARAMETER(parameter_unit_kelvin, 0.0F, 300.0F, "Standard deviation of heat across one face") USUAL(0.0F, 40.0F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between hot and cool places of a face") USUAL(0.03F, 0.2F);
    float arris PARAMETER(parameter_unit_kelvin, -300.0F, 300.0F, "Kelvin an arris gained over its face") USUAL(-40.0F, 60.0F);
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance in from the arris over which that fades") USUAL(0.002F, 0.02F);
    material_flame flame;
    material_kiss_marks kissed;
    float heart PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the firing the middle of a piece was starved of air");
    float rind PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth air reached from the nearest side") USUAL(0.002F, 0.03F);
    float sintered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a skin melted to glass") USUAL(0.15F, 0.5F);
    uint32_t seed SEED("Draw of the kiln");
#ifdef __METAL_VERSION__
    auto clay_of(const uint name) const -> material_clay;
    auto exposure(const Unit_identity unit, const float3 center, const float2 period) const -> struct Kiln_exposure;
    auto cracked(const struct Kiln_exposure piece) const -> float;
    auto distorted(const Unit_identity unit, const float3 center, const float2 period) const -> Unit_distortion;
    auto reached(const Surface_state held, const struct Kiln_exposure piece) const -> struct Kiln_heat;
    auto shrunk(const uint clay, const float kelvin) const -> float;
    auto fired(const Surface_state held, const struct Kiln_exposure piece, const float3 body, const uint inlaid = 0U, const Dual<2> share = 0.0F) const -> Surface_state;
#endif
} material_kiln;

#ifdef __METAL_VERSION__

struct Kiln_exposure {
    material_fired_lot lot;
    float temperature MEANING("Kelvin the piece reached");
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
    float3 absorbed;
    Dual<2> pores;
    Dual<2> glass;
    Dual<2> hardness;

    auto joined(const Fired_body other, const Dual<2> share) const -> Fired_body {
        return {metal::mix(absorbed, other.absorbed, share.value), mix(pores, other.pores, share), mix(glass, other.glass, share), mix(hardness, other.hardness, share)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLAY]

inline auto material_clay::fired(const float3 body, const Kiln_heat heat, const Dual<2> hardened) const -> Fired_body {
    const Dual<2> kelvin = heat.temperature;
    const float3 own = metal::any(float3(color) > 0.0F) ? float3(color) : body;
    const float lost = kelvin.variance + metal::length_squared(kelvin.slope) / 12.0F;
    const float airless = starved.knots.count > 0U ? metal::saturate(heat.reduction.value) : 0.0F;
    const auto shaded = [&](const field_response answer) { return kubelka_munk_ratio(answer.knots.count > 0U ? tinted(own, answer(kelvin.value, lost).rgb) : own); };
    const auto answered = [&](const field_response answer, const Dual<2> absent) { return answer.knots.count > 0U ? answer(kelvin) : absent; };
    const float3 clean = shaded(tint);
    return {airless > 0.0F ? metal::mix(clean, shaded(starved), airless) : clean, answered(pores, 1.0F), answered(glass, 0.0F), answered(hardness, hardened)};
}

inline auto material_kiln::clay_of(const uint name) const -> material_clay {
    const auto entry = [&]() -> material_clay {
        const uint found = row_named<&material_clay::name>(clays, name);
        return clays.first[found < clays.count ? found : 0U];
    };
    return clays.count > 0U ? entry() : material_clay{};
}

// --- [SETTING]

inline auto material_kiln::exposure(const Unit_identity unit, const float3 center, const float2 period) const -> Kiln_exposure {
    const auto drawn = [&](const uint stream) { return unit_draws(int2(as_type<int>(unit.element), as_type<int>(stream)), seed); };
    const auto packed_draw = [&](const uint stream) { return gathered_draw(drawn(stream).x, center.xy, float2(pack), coherence, period, branch(seed, stream), 1.0F); };
    const auto delivered = [&]() -> material_fired_lot {
        const uint kind = unit.kind != 0U ? row_named<&material_fired_lot::name>(lots, unit.kind) : lots.count;
        return lots.first[kind < lots.count ? kind : row_drawn<&material_fired_lot::share, &material_fired_lot::name>(lots, packed_draw)];
    };
    const material_fired_lot lot = lots.count > 0U ? delivered() : material_fired_lot{};
    const float4 departure = normal_quantile(drawn(1U));
    return {lot, temperature + lot.temperature + gradient * (packed_draw(2U) - 0.5F) + lot.spread * departure.w, drawn(0U), departure};
}

inline auto material_kiln::cracked(const Kiln_exposure piece) const -> float { return clay_of(piece.lot.clay).cracking.lanes(piece.temperature, 0.0F)[0].value; }

inline auto material_kiln::shrunk(const uint clay, const float kelvin) const -> float { return clay_of(clay).shrinkage.lanes(kelvin, 0.0F)[0].value; }

inline auto material_kiln::distorted(const Unit_identity unit, const float3 center, const float2 period) const -> Unit_distortion {
    const Kiln_exposure piece = exposure(unit, center, period);
    const material_clay clay = clay_of(piece.lot.clay);
    const auto firm = [&](const float kelvin) { return clay.hardness.lanes(kelvin, 1.0F)[0].value; };
    const float strain = shrunk(piece.lot.clay, piece.temperature) - shrunk(piece.lot.clay, temperature) + piece.lot.size * piece.departure.y;
    const float2 bent = clay.bow.lanes(piece.temperature, 0.0F).value().xy * metal::sign(piece.departure.z) + piece.lot.bow * piece.departure.z;
    return {float2(strain), bent, safe_div(firm(piece.temperature), firm(temperature), 1.0F)};
}

// --- [FIRE]

inline auto material_kiln::reached(const Surface_state held, const Kiln_exposure piece) const -> Kiln_heat {
    const Opened_body body = Opened_body::of(held);
    const Dual<2> face = 1.0F - body.deeper(0.0F, metal::max(rind, finest_relief));
    const auto crossed = [&] {
        const float pitch = metal::max(kissed.pitch, kissed.band);
        const Dual<2> along = plane_axis(held.unit.within, bearing(kissed.skew * normal_quantile(piece.draw.w))) + pitch * piece.draw.z;
        return periodic_coverage(along, pitch, kissed.band) * face;
    };
    const Dual<2> covered = piece.draw.y < kissed.share && kissed.band > 0.0F ? crossed() : Dual<2>();
    const Dual<2> licked = piece.draw.x < flame.share ? flame.licked(held.stock) * (face * (1.0F - covered)) : Dual<2>();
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

inline auto material_kiln::fired(const Surface_state held, const Kiln_exposure piece, const float3 body, const uint inlaid, const Dual<2> share) const -> Surface_state {
    constexpr float glass_index = 1.52F;
    const material_fired_lot lot = piece.lot;
    const Kiln_heat heat = reached(held, piece);
    const auto ripened = [&](const uint clay) { return clay_of(clay).fired(body, heat, held.hardness); };
    const auto streaks = [&] { return patches(rough(held.stock, lot.streak, heat_hurst, branch(seed, 2U)), lot.mixture, 1.0F); };
    const Fired_body own = ripened(lot.clay);
    const Fired_body mixed_body = lot.mixture > 0.0F ? own.joined(ripened(lot.second), lot.streak > 0.0F ? streaks() : Dual<2>(lot.mixture)) : own;
    const Fired_body clay = share.value > 0.0F ? mixed_body.joined(ripened(inlaid), share) : mixed_body;
    const float3 absorbed = kubelka_munk_ratio(held.surface.base.rgb) * clay.absorbed / metal::max(kubelka_munk_ratio(body), FLT_EPSILON);
    const float3 color = tinted(kubelka_munk_reflectance(absorbed, float3(1.0F)), float3(metal::exp(lot.stray * piece.departure.x)));
    const Dual<2> glass = clay.glass * heat.skin;
    const float shine = mixed_roughness(held.surface.roughness, sintered, glass.value);
    const auto face = with<&metal_surface_properties::roughness>(recolored(held.surface, color), shine);
    const Dual<2> melted = heat.licked * glass;
    const auto ashed = [&] { return phase_mixed(face, overlaid(face, float3(flame.glass), glass_index, sintered, flame.ash), melted.value); };
    const Dual<2> laid = melted * flame.ash;
    return held.with<&Surface_state::surface, &Surface_state::coat, &Surface_state::pores, &Surface_state::hardness, &Surface_state::heat>(
        laid.value > 0.0F ? ashed() : face, held.coat + laid, held.pores * clay.pores, clay.hardness, heat.temperature.value);
}

#endif
