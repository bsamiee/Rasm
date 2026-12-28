#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_board_walls = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.2F) SUBJECT(form) material_corrugation {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from one flute tip to the next, 0 for a flat sheet") USUAL(0.002F, 0.01F);
    float height PARAMETER(parameter_unit_meter,
        0.0F,
        0.1F,
        "Height a tip stands over the trough. The whole flute for the medium between two liners, 0.01 to 0.1 mm for a liner drawn down between the tips it is glued to") USUAL(0.00001F, 0.005F);
    float drawn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shape between two tips, the even wave of a medium at 0 and the sag of a liner hung from narrow glue lines at 1");
    float glue PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the glue line that holds a liner to a tip") USUAL(0.0005F, 0.002F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the flutes run in");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that height from flute to flute over its mean") USUAL(0.0F, 0.3F);
    float crushed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the height lost where a press, a scorer or a load flattened the flutes");
    uint32_t seed SEED("Draw of the flutes");
    STAGE
} material_corrugation;

typedef struct SUBJECT(form) material_flute {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from one tip to the next, 0 for no such wall") USUAL(0.002F, 0.01F);
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the medium from trough to tip, its own caliper left out") USUAL(0.0005F, 0.005F);
    float caliper PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the medium") USUAL(0.00015F, 0.0003F);
    float shift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of its first tip, in pitches");
} material_flute;

typedef struct ROLE(finish, 0.2F) SUBJECT(form) material_board_edge {
    material_flute flutes MEANING("Walls of the board from its face to its back")[material_board_walls];
    float liner PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the liners and of the sheet between two walls") USUAL(0.00015F, 0.0005F);
    float face PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Height on the material plane where the face of the board lies, its thickness running down from there");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Air between one board and the next in a stack, 0 for a single board");
    float cut PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the cut and the flutes, a right angle across them and 0 along them") USUAL(0.4F, 1.5708F);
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

// --- [FACE]

inline auto material_corrugation::operator()(const Surface_state held) const -> Surface_state {
    const auto fluted = [&] {
        const Strand_guide run = straight_guide(held.stock, direction);
        const bool squared = metal::abs(run.across.slope.x * run.across.slope.y) <= FLT_EPSILON * metal::length_squared(run.across.slope);
        const float length = metal::abs(run.across.slope.x) > metal::abs(run.across.slope.y) ? held.period.length.x : held.period.length.y;
        const Lattice_repeat repeat = Lattice_repeat::fitted(Pattern_period(squared ? float2(length, 0.0F) : float2(0.0F)), float2(pitch));
        const Dual<2> place = run.across * (1.0F / repeat.pitch.x);
        const float tip = metal::rint(place.value);
        const Dual<2> aside = place - tip;
        const float seen = frequency_clamp(metal::length(place.slope));
        const float rounding = metal::max(0.5F * glue / repeat.pitch.x, 0.5F * metal::length(place.slope));
        const float ends = metal::length(float2(0.5F, rounding));
        const Dual<2> wave = 0.5F * cospi(2.0F * aside) + 0.5F;
        const Dual<2> hung = (ends - length(aside, Dual<2>(rounding))) * (1.0F / (ends - rounding));
        const Dual<2> sag = hung * hung;
        const float whole = height * (1.0F - crushed);
        const float mean = whole * metal::mix(0.5F, 1.0F / 3.0F, drawn);
        const float own = normal_draws(int2(int(repeat.wrapped(float2(tip, 0.0F)).x), 0), seed).x;
        const float stood = whole * metal::max(1.0F + unevenness * own, 0.0F);
        const float power = metal::mix(0.5F * M_PI_F * M_PI_F, 16.0F / 3.0F, drawn) * whole * whole;
        return held.raised(mix(wave, sag, Dual<2>(drawn)) * (stood * seen) + (mean * (1.0F - seen) - whole) + hidden(place, power, seen));
    };
    return pitch > 0.0F && height > 0.0F ? fluted() : held;
}

// --- [EDGE]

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
    const auto wall = [&](const material_flute flute) { return flute.pitch > 0.0F ? flute.height * kept + flute.caliper : 0.0F; };
    const float thickness = fold(Steps<material_board_walls>(), liner, [&](const uint index, const float sum) { return flutes[index].pitch > 0.0F ? sum + wall(flutes[index]) + liner : sum; });
    const Dual<2> across = plane_axis(at, float2(1.0F, 0.0F));
    const Dual<2> down = plane_axis(at, float2(0.0F, 1.0F)) - face;
    const float stack = spacing > 0.0F ? thickness + spacing : 0.0F;
    const float board = stack > 0.0F ? metal::floor(down.value / stack) : 0.0F;
    const Dual<2> strayed = fray > 0.0F ? rough(at, fiber, ragged, branch(seed, 0U)) * fray : Dual<2>();
    const Dual<2> depth = down - board * stack + strayed;
    const auto sheet = [&](const float middle) { return abs(depth - middle) - 0.5F * liner; };
    const Cut_board start{.liners = sheet(0.5F * liner), .from = liner};
    const Cut_board found = fold(Steps<material_board_walls>(), start, [&](const uint index, const Cut_board before) -> Cut_board {
        const material_flute flute = flutes[index];
        const auto walled = [&]() -> Cut_board {
            const float turned = metal::sin(cut);
            const float slid = unit_draws(int2(int(board), int(index)), branch(seed, 1U)).x;
            const Dual<2> phase = across * (2.0F * turned / flute.pitch) + 2.0F * (flute.shift + slid);
            const float rise = 0.5F * flute.height * kept;
            const Dual<2> middle = cospi(phase) * -rise + (before.from + 0.5F * wall(flute));
            const Dual<2> steepness = cospi(phase - 0.5F) * (rise * 2.0F * M_PI_F * turned / flute.pitch);
            const Dual<2> bent = abs(depth - middle) / sqrt(squared(steepness) + 1.0F) - 0.5F * flute.caliper;
            const float next = before.from + wall(flute) + liner;
            return {min(before.liners, sheet(next - 0.5F * liner)), min(before.mediums, bent), next};
        };
        return flute.pitch > 0.0F ? walled() : before;
    });
    const Dual<2> inside = max(-depth, depth - thickness);
    const Dual<2> lined = shape_coverage(found.liners);
    const Dual<2> waved = shape_coverage(found.mediums) * (1.0F - lined);
    const Dual<2> open = 1.0F - lined - waved;
    const float within = shape_coverage(inside).value;
    const auto browned = with<&metal_surface_properties::base>(held.surface, float4(float3(medium), held.surface.base.a));
    const auto solid = phase_mixed(held.surface, browned, safe_div(waved.value, lined.value + waved.value));
    const auto behind = with<&metal_surface_properties::roughness>(browned, 1.0F);
    const auto seen = phase_mixed(solid, behind, open.value);
    return held
        .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::local_visibility, &Surface_state::constituent>(
            with<&metal_surface_properties::opacity, &metal_surface_properties::thin_wall>(seen, seen.opacity * within, 0.0F),
            max(held.edge, inside),
            held.local_visibility * metal::mix(1.0F, shaded, open.value),
            held.constituent + uint(waved.value > lined.value))
        .raised(open * -recess);
}

#endif
