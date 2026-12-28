#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_board_walls = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.2F) SUBJECT(form) material_corrugation {
    field_pressing flutes
        MEANING("Flutes in meters, their seams level with the sheet. A depth below 0 hangs it from the tips it is glued to: the whole flute for the medium between two liners, 0.01 to 0.1 mm "
                "for a liner, whose fillet is half the width of its glue line");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that depth from flute to flute over its mean") USUAL(0.0F, 0.3F);
    uint32_t seed SEED("Draw of the flutes");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{flutes.steps()}}; }
#endif
    STAGE
} material_corrugation;

typedef struct SUBJECT(form) material_flute {
    field_pressing flutes
        MEANING("Flutes of the medium in meters across the cut, their seams at the face of the wall and a turn drawing them out where the cut runs aslant. A pitch of 0 leaves the wall out");
    float caliper PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the medium") USUAL(0.00015F, 0.0003F);
} material_flute;

typedef struct ROLE(finish, 0.2F) SUBJECT(form) material_board_edge {
    material_flute walls MEANING("Walls of the board from its face to its back")[material_board_walls];
    float liner PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the liners and of the sheet between two walls") USUAL(0.00015F, 0.0005F);
    float face PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Height on the material plane where the face of the board lies, its thickness running down from there");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Air between one board and the next in a stack, 0 for a single board");
    float squeezed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thickness the knife pressed out of the flutes");
    float recess PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth at which the inside of a flute is seen") USUAL(0.002F, 0.02F);
    float fray PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a cut sheet from its line, where the knife dragged fibers") USUAL(0.0F, 0.0001F);
    packed_float3 medium COLOR("Color of the medium, linear Rec.709");
    uint32_t seed SEED("Draw of the cut");
    STAGE
} material_board_edge;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_corrugation::operator()(const Surface_state held) const -> Surface_state {
    constexpr float straightest = 64.0F;
    const auto varied = [&] { return undulation(lay_axes(flutes.turn + M_PI_2_F, straightest) * held.stock, 2.0F * flutes.pitch[0], seed) * unevenness + 1.0F; };
    return held.raised(flutes(held.stock, held.period, flutes.corners.first) * (unevenness * flutes.pitch[0] > 0.0F ? varied() : Dual<2>(1.0F)));
}

inline auto material_board_edge::operator()(const Surface_state held) const -> Surface_state {
    struct Cut_board {
        Dual<2> liners = INFINITY;
        Dual<2> mediums = INFINITY;
        float from;
    };

    constexpr float ragged = 0.6F;
    constexpr float fiber = 0.0006F;
    constexpr float shaded = 0.12F;
    const Surface_location at = held.stock;
    const float kept = 1.0F - squeezed;
    const auto deep = [&](const material_flute wall) { return wall.flutes.pitch[0] > 0.0F ? metal::abs(wall.flutes.depth) * kept + wall.caliper + liner : 0.0F; };
    const float thickness = fold(Steps<material_board_walls>(), liner, [&](const uint index, const float sum) { return sum + deep(walls[index]); });
    const Dual<2> down = plane_axis(at, float2(0.0F, 1.0F)) - face;
    const float stack = spacing > 0.0F ? thickness + spacing : 0.0F;
    const float board = metal::floor(down.value * safe_div(1.0F, stack));
    const Dual<2> depth = down - board * stack + (fray > 0.0F ? rough(at, fiber, ragged, branch(seed, 0U)) * fray : Dual<2>());
    const auto sheet = [&](const Dual<2> middle, const float caliper) {
        const Dual<2> from = depth - middle;
        return abs(from) * safe_div(metal::length(depth.slope), metal::length(from.slope), 1.0F) - 0.5F * caliper;
    };
    const Cut_board found = fold(Steps<material_board_walls>(), Cut_board{.liners = sheet(0.5F * liner, liner), .from = liner}, [&](const uint index, const Cut_board before) -> Cut_board {
        const material_flute wall = walls[index];
        const auto walled = [&]() -> Cut_board {
            const float slid = unit_draws(int2(int(board), int(index)), branch(seed, 1U)).x * wall.flutes.pitch[0];
            const Dual<2> hung = metal::max(wall.flutes.depth, 0.0F) - wall.flutes(plane_axis(at, float2(1.0F, 0.0F)) + slid, Dual<2>(), wall.flutes.corners.first);
            const float next = before.from + deep(wall);
            return {min(before.liners, sheet(next - 0.5F * liner, liner)), min(before.mediums, sheet(hung * kept + (before.from + 0.5F * wall.caliper), wall.caliper)), next};
        };
        return wall.flutes.pitch[0] > 0.0F ? walled() : before;
    });
    const Dual<2> inside = max(-depth, depth - thickness);
    const float lined = shape_coverage(found.liners).value;
    const float waved = shape_coverage(found.mediums).value;
    const Dual<2> open = (1.0F - shape_coverage(found.liners)) * (1.0F - shape_coverage(found.mediums));
    const auto browned = with<&metal_surface_properties::base>(held.surface, float4(float3(medium), held.surface.base.a));
    const auto seen = phase_mixed(phase_mixed(with<&metal_surface_properties::roughness>(browned, 1.0F), browned, waved), held.surface, lined);
    return held
        .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::local_visibility, &Surface_state::constituent>(
            with<&metal_surface_properties::opacity, &metal_surface_properties::thin_wall>(seen, seen.opacity * shape_coverage(inside).value, 0.0F),
            max(held.edge, inside),
            held.local_visibility * metal::mix(1.0F, shaded, open.value),
            held.constituent + uint(waved * (1.0F - lined) > lined))
        .raised(open * -recess);
}

#endif
