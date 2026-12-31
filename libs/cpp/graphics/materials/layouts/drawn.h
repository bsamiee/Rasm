#pragma once

#include "data/parameters/parameter.h"

#include "unit_list.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/relief/regions.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#else
#include "graphics/vector/outlines.h"
#endif

#ifndef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

#pragma clang assume_nonnull begin

typedef struct material_drawing {
    const vector_paths* paths MEANING("Outlines of the units, a path for each with its holes, in meters of the material with y up. Units may touch and never overlap");
    const material_set_unit* _Nullable units MEANING("A row for each path, null where the paths say it all. A size of 0 takes the middle, the direction and the size of the area its path encloses. "
                                                     "Its number of the piece, corners, region, depth of the piece and stock are not read");
    vector_fill_rule rule MEANING("What a path encloses");
    float flatness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Most an edge may leave its curve by, 0 for the finest a drawing holds");
} material_drawing;

static_assert(sizeof(material_drawing) == 24U && alignof(material_drawing) == 8U);

#pragma clang assume_nonnull end

#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawn_edge {
    Dual<2> distance;
    uint unit;
    float2 copy;
};

struct Drawn_outlines {
    const device field_tree* tree;
    float2 corner;
    metal::float2x2 repeat;

    auto at(const Surface_location& place, const uint skip = field_none, const float2 other = 0.0F) const -> Drawn_edge {
        struct Image {
            float2 copy;
            Path_place edge;
        };

        const Path_tree outlines{tree};
        const float seam = tree->seam;
        const Surface_location upright = place * wall_axes;
        const float2 squared(metal::length_squared(repeat[0]), metal::length_squared(repeat[1]));
        const bool2 repeated = squared > 0.0F;
        const float2 turns = metal::floor(safe_div((upright.point.xy - corner) * repeat, squared));
        const auto moved = [&](const float2 copy) { return float3(upright.point.xy + copy, 0.0F); };
        const int2 radius = int2(repeated);
        const uint2 span = uint2(2 * radius + 1);
        const uint copies = span.x * span.y;
        const Image nearest = fold(Steps<9U>(copies), Image{float2(0.0F), Path_place::beyond(INFINITY)}, [&](const uint index, const Image held) {
            const uint middle = (index + copies / 2U) % copies;
            const int2 step = int2(uint2(middle % span.x, middle / span.x)) - radius;
            const float2 copy = repeat * (float2(step) - turns);
            const float3 point = moved(copy);
            const Path_place start = Path_place::beyond(held.edge.distance + seam);
            const auto beside = [&] {
                return outlines.walked(
                    start,
                    [&](const device field_tree_node& node) { return outlines.apart(node, point); },
                    [&](const Path_place best) { return best.distance + seam; },
                    [&](const field_tree_leaf leaf, const uint entry, const Path_place best) { return leaf.source == skip ? best : outlines.nearer(point, Path_search{}, leaf, entry, best); });
            };
            const Path_place edge = skip != field_none && metal::length_squared(copy - other) <= seam * seam ? beside() : outlines.nearest(point, Path_search{}, start);
            const bool tied = metal::abs(edge.distance - held.edge.distance) <= seam;
            return edge.found() && (tied ? edge.side < held.edge.side : edge.distance < held.edge.distance) ? Image{copy, edge} : held;
        });
        const field_nearest found = outlines.answer(moved(nearest.copy), nearest.edge);
        return {Dual<2>(metal::min(found.distance, FLT_MAX), upright.differential(float3(found.direction))), found.source, nearest.copy};
    }
};

struct Drawn_unit {
    Surface_unit laid;
    Surface_location stock;
    Dual<2> lift;

    [[gnu::always_inline]] static auto of(const material_set_unit unit, const imaging_region_stock cut, const Surface_location place, const float2 copy) -> Drawn_unit {
        const float2 given(unit.along);
        const float2 along = metal::any(given != 0.0F) ? given : float2(1.0F, 0.0F);
        const float4 draws = normal_draws(int4(int(unit.element), 0, 0, 0), cut.seed);
        const float3 leant = normal_draws(int4(int(unit.element), 1, 0, 0), cut.seed).xyz;
        const Surface_location beside = (place * wall_axes).shifted(float3(copy - float2(unit.middle), 0.0F));
        const Surface_location within = turned_by(metal::transpose(rotation(along)), beside);
        const Surface_location raw = turned_by(rotation(cut.turn * draws.w), within) * wall_axes;
        const float3 size(float2(unit.size), unit.depth);
        return {
            {.own = {.element = unit.element, .place = unit.element, .kind = unit.kind, .lot = unit.lot, .standing = 0.5F + unit.standing},
                .within = within,
                .half_extent = metal::select(float3(INFINITY), 0.5F * size, size > 0.0F),
                .center = float3(float2(unit.middle), 0.0F),
                .along = float3(along, 0.0F),
                .address = int3(unit.address[0], unit.address[1], unit.address[2]),
                .projection = unit.projection},
            raw.shifted(draws.xyz * float3(cut.spread)),
            plane_axis(beside, cut.tilt * leant.xy) + (cut.rise * leant.z + unit.projection)
        };
    }
};

#endif
