#pragma once

#include "clay_forming.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/symmetry.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_piece_selection {
    uint32_t kind WORD("Kind of piece, every kind where none is stated");
    uint32_t lot WORD("Lot of pieces, every lot where none is stated");
    uint32_t sides PARAMETER(parameter_unit_one, 0, 7, "Sides of such a piece, 1 the laid face, 2 the ends and 4 the beds added together, 0 for all");
    float missed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of such pieces passed over") USUAL(0.0F, 0.5F);
#ifdef __METAL_VERSION__
    [[gnu::always_inline]] auto holds(const Surface_unit unit, const uint seed) const -> bool {
        const auto drawn = [&] { return unit_draws(int4(as_type<int>(unit.own.element), 0, 0, 1), seed).x >= missed; };
        return (kind == 0U || kind == unit.own.kind) && (lot == 0U || lot == unit.own.lot) && on_side(unit, sides) && (missed <= 0.0F || drawn());
    }
#endif
} material_piece_selection;

typedef struct SUBJECT(form) material_cut_tile {
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and height of the tile pieces were cut from after its fire, 0 for pieces fired in their own shape") USUAL(0.0F, 0.3F);
    uint32_t rejoined PARAMETER(
        parameter_unit_one, 0, 1, "1 where the pieces of one tile lie side by side again, its glaze and its drawing running on across their joints, 0 where each comes from a tile of its own");
} material_cut_tile;

typedef struct SUBJECT(pattern) material_motif_panel {
    packed_float2 middle PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of its drawing, right and down from the origin of the material");
    packed_float2 repeat PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Width and height after which the drawing starts over, 0 for one drawn once") USUAL(0.0F, 3.0F);
} material_motif_panel;

typedef enum __attribute__((enum_extensibility(closed))) material_motif_frame : uint32_t {
    material_motif_frame_tile MEANING("Drawn again on each tile, stretched to it from the extent of its field"),
    material_motif_frame_panel MEANING("Drawn once over the panel at its own size, each tile holding its part")
} material_motif_frame;

typedef struct SUBJECT(pattern) material_motif {
    material_guide shape PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of its drawing, below 0 inside. The whole face where it follows no field");
    material_piece_selection pieces MEANING("Pieces it is on");
    material_motif_frame frame;
    shading_symmetry symmetry MEANING("Turns and mirrors its drawn part is repeated by about the middle, the part lying clockwise from the mirror line");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of its edge from the drawing, by another hand on each tile") USUAL(0.0F, 0.0006F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Longest distance between those departures") USUAL(0.005F, 0.05F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of that edge, 1 for the long bends of a brush and 0.4 for a chiseled or crumbled one") USUAL(0.4F, 1.0F);
    float shift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of its place from tile to tile") USUAL(0.0F, 0.002F);
    uint32_t seed SEED("Draw of the hand that made it");
#ifdef __METAL_VERSION__
    auto traced(const Surface_state held, const struct Tile_frame tile) const -> struct Motif_trace;
#endif
} material_motif;

static_assert(sizeof(material_piece_selection) == 16U && sizeof(material_cut_tile) == 12U && sizeof(material_motif_panel) == 16U);

#ifdef __METAL_VERSION__

struct Tile_frame {
    static constexpr constant float3 down = float3(1.0F, -1.0F, 1.0F);
    float2 half_extent MEANING("Of the whole tile a piece was fired as");
    metal::float2x2 turned MEANING("Takes a length of the piece to the tile");
    float2 middle MEANING("Where the middle of the piece lies on the tile");
    metal::float2x2 laid MEANING("Takes a length of the piece to the panel");
    float3 center;
    uint key MEANING("Draw of the tile, which every piece cut from it shares");
    bool cut;
    bool rejoined MEANING("Its pieces lie side by side again");
    material_motif_panel panel{};

    [[gnu::always_inline]] static auto of(const Surface_unit unit, const material_cut_tile source = {}, const uint seed = 0U, const material_motif_panel panel = {}) -> Tile_frame {
        const float2 finished = float3(unit.half_extent).xy;
        const float2 whole = 0.5F * float2(source.size);
        const float3 center(unit.center);
        const auto along = rotation(float3(unit.along).xy);
        const auto fired_alone = [&] { return Tile_frame{finished, metal::float2x2(1.0F), 0.0F, along, center, unit.own.element, false, false}; };
        const auto drawn = [&] {
            const float2 place = 2.0F * unit_draws(int4(as_type<int>(unit.own.element), 0, 0, 2), seed).xy - 1.0F;
            const float2 least = metal::max(whole, finished);
            return Tile_frame{least, metal::float2x2(1.0F), place * (least - finished), along, center, unit.own.element, true, false};
        };
        const auto matched = [&] {
            const float2 cell = metal::floor(center.xy / (2.0F * whole));
            return Tile_frame{whole, along, center.xy - (2.0F * cell + 1.0F) * whole, along, center, hashed(int4(int2(cell), 0, 3), seed).x, true, true};
        };
        const bool sawn = metal::all(whole > 0.0F) && metal::all(metal::isfinite(finished));
        return with<&Tile_frame::panel>(!sawn ? fired_alone() : source.rejoined != 0U ? matched() : drawn(), panel);
    }

    [[gnu::always_inline]] static auto placed(const Surface_location within, const metal::float2x2 turn, const float3 middle) -> Surface_location {
        const metal::float3x3 frame(float3(turn[0], 0.0F), float3(turn[1], 0.0F), float3(0.0F, 0.0F, 1.0F));
        return (frame * within).shifted(middle) * down;
    }

    [[gnu::always_inline]] auto on_tile(const Surface_state held) const -> Surface_location { return placed(held.unit.within, turned, float3(middle, 0.0F)); }

    [[gnu::always_inline]] auto on_panel(const Surface_state held) const -> Surface_location {
        const float2 step = copy_steps(held.period, float2(panel.repeat));
        const float2 copy = step * metal::rint(safe_div(center.xy + laid * held.unit.within.point.xy - float2(panel.middle), step));
        return placed(held.unit.within, laid, center - float3(float2(panel.middle) + copy, 0.0F));
    }

    [[gnu::always_inline]] auto fired_at(const Surface_state held) const -> Surface_location {
        constexpr float apart = 64.0F;
        const auto shared = [&] {
            const Surface_location at = on_tile(held);
            return at.shifted(apart * unit_draws(int4(as_type<int>(key), 0, 0, 4), 0U).xyz);
        };
        return rejoined ? shared() : held.stock;
    }

    [[gnu::always_inline]] auto rim(const Surface_state held) const -> Dual<2> {
        const auto measured = [&] {
            const Surface_location at = on_tile(held);
            const Dual<2> inside = max(abs(plane_axis(at, float2(1.0F, 0.0F))) - half_extent.x, abs(plane_axis(at, float2(0.0F, 1.0F))) - half_extent.y);
            return min(inside, held.edge);
        };
        return cut ? measured() : held.edge;
    }
};

struct Motif_trace {
    Dual<2> edge MEANING("Meters past the edge of the drawing, below 0 inside");
    Surface_location place MEANING("Point in view on the sheet it was drawn on");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto unfolded(const Surface_location at, const shading_symmetry symmetry) -> Surface_location {
    const auto folded = [&] {
        const float sector = symmetry.mirrored != 0U ? 0.5F * M_PI_F / float(metal::max(symmetry.turns, 1U)) : 0.0F;
        const Pattern_copy own = repeating(symmetry, metal::float2x2(0.0F)).nearest(bearing(symmetry.axis - sector), at.point.xy);
        return metal::float3x3(float3(own.inverse[0], 0.0F), float3(own.inverse[1], 0.0F), float3(0.0F, 0.0F, 1.0F)) * at;
    };
    return symmetry.turns > 1U || symmetry.mirrored != 0U ? folded() : at;
}

[[gnu::always_inline]] inline auto material_motif::traced(const Surface_state held, const Tile_frame tile) const -> Motif_trace {
    constexpr float inside = -1.0F;
    const bool single = frame == material_motif_frame_tile;
    const float2 extent(shape.extent);
    const float2 fit = single && metal::all(extent > 0.0F && metal::isfinite(tile.half_extent)) ? 0.5F * extent / tile.half_extent : float2(1.0F);
    const float2 placed = shift > 0.0F ? shift * normal_quantile(unit_draws(int2(as_type<int>(tile.key), 0), seed)).xy : float2(0.0F);
    const Surface_location at = single ? tile.on_tile(held) : tile.on_panel(held);
    const Surface_location place = unfolded(at.shifted(-float3(placed, 0.0F)) * float3(fit, 1.0F), symmetry);
    const Dual<2> strayed = wander > 0.0F ? rough(at, reach, hurst, branch(seed, tile.key)) * wander : Dual<2>();
    return {shape.field > 0U ? shape.edge(place) * metal::rsqrt(fit.x * fit.y) + strayed : Dual<2>(inside), place};
}

#endif
