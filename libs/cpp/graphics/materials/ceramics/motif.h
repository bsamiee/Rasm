#pragma once

#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/fields/symmetry.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_motif_frame : uint32_t {
    material_motif_frame_tile MEANING("Drawn again on each tile, stretched to it from the extent of its field"),
    material_motif_frame_panel MEANING("Drawn once over the panel at its own size, each tile holding its part")
} material_motif_frame;

typedef struct material_motif {
    material_guide shape PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of its drawing, below 0 inside. The whole face where it follows no field");
    uint32_t kind WORD("Kind of piece it is on, every kind where none is stated");
    uint32_t lot WORD("Lot of pieces it is on, every lot where none is stated");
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

#ifdef __METAL_VERSION__

struct Tile_frame {
    static constexpr constant float3 down = float3(1.0F, -1.0F, 1.0F);
    float2 half_extent;
    float2 cut_from;
    float3 center;
    float2 along;
    Unit_identity own;
    bool cut;

    static auto of(const Surface_unit unit, const float2 slab = 0.0F, const uint seed = 0U) -> Tile_frame {
        const float2 finished = float3(unit.half_extent).xy;
        const float2 whole = metal::max(0.5F * slab, finished);
        const float2 place = 2.0F * unit_draws(int2(as_type<int>(unit.own.element), 0), seed).xy - 1.0F;
        const bool sawn = metal::any(slab > 0.0F) && metal::all(metal::isfinite(finished));
        return {whole, sawn ? place * (whole - finished) : float2(0.0F), float3(unit.center), float3(unit.along).xy, unit.own, sawn};
    }

    auto holds(const uint kind, const uint lot) const -> bool { return (kind == 0U || kind == own.kind) && (lot == 0U || lot == own.lot); }

    auto on_tile(const Surface_state held) const -> Surface_location {
        const Surface_location within = held.unit.within;
        return Surface_location{within.point + float3(cut_from, 0.0F), within.dx, within.dy} * down;
    }

    auto on_panel(const Surface_state held) const -> Surface_location {
        const Surface_location within = held.unit.within;
        const auto turned = [&](const float3 step) { return float3(rotation(along) * step.xy, step.z); };
        return Surface_location{turned(within.point) + center, turned(within.dx), turned(within.dy)} * down;
    }

    auto rim(const Surface_state held) const -> Dual<2> {
        const Surface_location at = on_tile(held);
        return cut ? max(abs(plane_axis(at, float2(1.0F, 0.0F))) - half_extent.x, abs(plane_axis(at, float2(0.0F, 1.0F))) - half_extent.y) : held.edge;
    }
};

struct Motif_trace {
    Dual<2> edge MEANING("Meters past the edge of the drawing, below 0 inside");
    Surface_location place MEANING("Point in view on the sheet it was drawn on");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto unfolded(const Surface_location at, const shading_symmetry symmetry) -> Surface_location {
    const auto folded = [&] {
        const float sector = symmetry.mirrored != 0U ? 0.5F * M_PI_F / float(metal::max(symmetry.turns, 1U)) : 0.0F;
        const Pattern_copy own = repeating(symmetry, metal::float2x2(0.0F)).nearest(bearing(symmetry.axis - sector), at.point.xy);
        const auto turned = [&](const float3 step) { return float3(own.inverse * step.xy, step.z); };
        return Surface_location{turned(at.point), turned(at.dx), turned(at.dy)};
    };
    return symmetry.turns > 1U || symmetry.mirrored != 0U ? folded() : at;
}

[[gnu::always_inline]] inline auto material_motif::traced(const Surface_state held, const Tile_frame tile) const -> Motif_trace {
    constexpr float inside = -1.0F;
    const bool single = frame == material_motif_frame_tile;
    const float2 extent(shape.extent);
    const float2 fit = single && metal::all(extent > 0.0F && metal::isfinite(tile.half_extent)) ? 0.5F * extent / tile.half_extent : float2(1.0F);
    const float2 placed = shift > 0.0F ? shift * normal_quantile(unit_draws(int2(as_type<int>(tile.own.element), 0), seed)).xy : float2(0.0F);
    const Surface_location at = single ? tile.on_tile(held) : tile.on_panel(held);
    const Surface_location place = unfolded(Surface_location{at.point - float3(placed, 0.0F), at.dx, at.dy} * float3(fit, 1.0F), symmetry);
    const Dual<2> strayed = wander > 0.0F ? rough(held.stock, reach, hurst, branch(seed, tile.own.element)) * wander : Dual<2>();
    return {shape.field > 0U ? shape(place) * metal::rsqrt(fit.x * fit.y) + strayed : Dual<2>(inside), place};
}

#endif
