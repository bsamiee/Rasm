#pragma once

#include "graphics/materials/layouts/matching.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_slabs {
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width and height of a slab, 0 for one that covers the wall") USUAL(0.3F, 3.2F);
    material_match match;
    uint32_t leaves PARAMETER(parameter_unit_one, 0U, 1000000U, "Rows of slabs from one block before the next block, 0 for all of them");
    float strike PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the saw enters the block in");
    float dip PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Lean of the saw from the face of the block");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the slab in its own plane");
    float feed PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth from one slab to the next in the block, the saw's kerf included") USUAL(0.01F, 0.05F);
    float kerf PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Share of that depth the saw turned to dust. The two faces of one cut lie this far apart") USUAL(0.004F, 0.012F);
#ifdef __METAL_VERSION__
    auto row() const -> float2 { return float2(match == material_match_box || match == material_match_book ? 2.0F : 1.0F, match == material_match_box ? 2.0F : 1.0F); }

    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{grid_steps(row() * float2(extent))}}; }
#endif
    STAGE
} material_slabs;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/random/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_slabs::operator()(const Surface_state held) const -> Surface_state {
    constexpr float quarry = 32.0F;
    const Lattice_repeat lattice = Lattice_repeat::fitted(held.period, float2(extent), row());
    const float2 point = held.stock.point.xy;
    const bool2 cut = lattice.pitch > 0.0F;
    const float2 place = safe_div(point, lattice.pitch);
    const float2 cell = metal::floor(place);
    const float2 inside = place - cell - 0.5F;
    const float2 page = lattice.wrapped(cell);

    const bool parted = metal::any(cut) && match != material_match_continuous;
    const Matched_piece piece = Matched_piece::of(match, page.yx, leaves);
    const float2 facing = parted ? piece.facing.yx : float2(1.0F);
    const float2 local = metal::select(point, facing * inside * lattice.pitch, cut && parted);
    const int number = match == material_match_box ? 0 : int(page.y);
    const float3 start = parted ? quarry * unit_draws(int4(int2(piece.block), number, 0), held.element).xyz : float3(0.0F);
    const float side = facing.x * facing.y;
    const float depth = parted ? piece.depth(feed, kerf, side) : 0.0F;

    const metal::float3x3 block = turned(float3(0.0F, 0.0F, 1.0F), strike) * turned(float3(1.0F, 0.0F, 0.0F), dip) * turned(float3(0.0F, 0.0F, 1.0F), turn);
    const Surface_location turned_block = block * (held.stock * float3(facing, side));
    const float2 border = lattice.pitch * (0.5F - metal::abs(inside));
    const bool across = !cut.y || (cut.x && border.x < border.y);
    const float2 way = float2(across, !across) * metal::sign(inside);
    const Dual<2> edge(-(across ? border.x : border.y), float2(metal::dot(way, held.stock.dx.xy), metal::dot(way, held.stock.dy.xy)));
    return held.with<&Surface_state::stock, &Surface_state::edge, &Surface_state::element>(
        with<&Surface_location::point, &Surface_location::sides>(
            turned_block, block * (float3(local, side * held.stock.point.z - depth) + start), metal::any(cut) ? metal::float2x3(0.0F) : turned_block.sides),
        metal::any(cut) ? max(edge, held.edge) : held.edge,
        metal::any(cut) ? hashed(int4(int2(page), 0, 0), held.element).x : held.element);
}

#endif
