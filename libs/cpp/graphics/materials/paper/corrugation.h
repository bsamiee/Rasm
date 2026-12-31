#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_liner : uint32_t {
    material_liner_double_backer MEANING("Liner glued on last, at the seams of the medium"),
    material_liner_single_face MEANING("Liner glued on first, half a pitch from those seams")
} material_liner;

typedef struct ROLE(finish, 0.2F) SUBJECT(form) material_corrugation {
    field_pressing flutes MEANING("Section of the medium or sag of a liner in meters. A depth below 0 hangs the sheet from the tips, by 0.01 to 0.1 mm for a liner");
    packed_float2 glue PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Widths of the glue lines that round the crests of the two liners, up to half a pitch. Leave both at 0 for the medium")
        LANES("double_backer", "single_face");
    material_liner liner;
    float residue PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Extra light scattered by glue and torn fibers on an exposed liner, over what the liner scatters");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that depth from flute to flute over its mean") USUAL(0.0F, 0.3F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a glue line from its path across the sheet");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the medium runs between sideways bends");
    uint32_t seed SEED("Draw of the flutes");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{flutes.steps()}}; }
#endif
    STAGE
} material_corrugation;

typedef struct SUBJECT(form) material_flute {
    field_pressing flutes MEANING("Flutes of the medium in meters across the cut, their seams at the face of the wall and a turn drawing them out where the cut runs aslant");
    float caliper PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the medium") USUAL(0.00015F, 0.0003F);
} material_flute;

ROWS(material_flute);

typedef struct ROLE(finish, 0.2F) SUBJECT(form) material_board_edge {
    material_flute_rows walls MEANING("Walls of the board from its face to its back, any number of them");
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

typedef struct ROLE(finish, 0.1F) SUBJECT(form) material_book_block {
    uint32_t leaves PARAMETER(parameter_unit_one, 1, 100000, "Leaves in the block");
    uint32_t gatherings PARAMETER(parameter_unit_one, 1, 100000, "Groups of leaves that bend together");
    float face PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Height of the first leaf on the material plane");
    float pitch PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Mean thickness of a leaf with the air beside it");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Air between leaves in one gathering");
    packed_float2 wavelength PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Shortest and longest wave along the edge");
    packed_float2 wave PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Least and greatest height of a wave from trough to crest");
    packed_float2 length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Shortest and longest opening between gatherings");
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Greatest separation between gatherings at the middle of an opening");
    float recess PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth seen between parted leaves");
    uint32_t seed SEED("Draw of the gatherings");
    STAGE
} material_book_block;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_corrugation::operator()(const Surface_state held) const -> Surface_state {
    constexpr float straightest = 64.0F;
    const float pitch = flutes.pitch.x;
    const float sag = metal::abs(flutes.depth);
    const bool back = liner == material_liner_single_face;
    const float width = metal::min(back ? glue.y : glue.x, 0.5F * pitch);
    const float2 heading = bearing(flutes.turn);
    const float2 origin = float2(flutes.origin) + (back ? 0.5F * pitch : 0.0F) * heading;
    const float radius = width * sag > 0.0F ? width * (pitch * pitch + 4.0F * sag * sag) / (8.0F * sag * pitch) : flutes.fillet;
    const field_pressing section = with<&field_pressing::origin, &field_pressing::fillet>(flutes, packed_float2(origin), radius);
    const auto bent = [&] { return held.stock.moved(float3(heading, 0.0F), undulation(held.stock, reach, branch(seed, 1U)) * wander); };
    const Surface_location at = wander * reach > 0.0F ? bent() : held.stock;
    const auto varied = [&] { return undulation(lay_axes(flutes.turn + M_PI_2_F, straightest) * at, 2.0F * pitch, seed) * unevenness + 1.0F; };
    const auto exposed = [&]() __attribute__((always_inline)) {
        const auto axes = metal::transpose(repeating(section.steps(), held.period.on(at)).stated);
        const Dual<2> across = plane_axis(at, axes[0]) - metal::dot(origin, heading);
        return turbid(held.surface, residue * periodic_coverage(across, pitch, width).value);
    };
    return held.with<&Surface_state::surface>(residue * width > 0.0F ? exposed() : held.surface)
        .raised(section(at, held.period, section.corners.first) * (unevenness * pitch > 0.0F ? varied() : Dual<2>(1.0F)));
}

[[gnu::always_inline]] inline auto material_board_edge::operator()(const Surface_state held) const -> Surface_state {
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
    const Steps<field_rows_limit> count(walls.count);
    const auto deep = [&](const device material_flute& wall) { return metal::abs(wall.flutes.depth) * kept + wall.caliper + liner; };
    const float thickness = fold(count, liner, [&](const uint index, const float sum) __attribute__((always_inline)) { return sum + deep(walls.first[index]); });
    const Dual<2> down = plane_axis(at, float2(0.0F, 1.0F)) - face;
    const float stack = spacing > 0.0F ? thickness + spacing : 0.0F;
    const float board = metal::floor(down.value * safe_div(1.0F, stack));
    const Dual<2> depth = down - board * stack + (fray > 0.0F ? rough(at, fiber, ragged, branch(seed, 0U)) * fray : Dual<2>());
    const auto sheet = [&](const Dual<2> middle, const float caliper) __attribute__((always_inline)) {
        const Dual<2> from = depth - middle;
        return abs(from) * safe_div(metal::length(depth.slope), metal::length(from.slope), 1.0F) - 0.5F * caliper;
    };
    const Cut_board found = fold(count, Cut_board{.liners = sheet(0.5F * liner, liner), .from = liner}, [&](const uint index, const Cut_board& before) __attribute__((always_inline)) -> Cut_board {
        const device material_flute& wall = walls.first[index];
        const float slid = unit_draws(int2(int(board), int(index)), branch(seed, 1U)).x * wall.flutes.pitch[0];
        const Dual<2> hung = metal::max(wall.flutes.depth, 0.0F) - wall.flutes(plane_axis(at, float2(1.0F, 0.0F)) + slid, Dual<2>(), wall.flutes.corners.first);
        const float next = before.from + deep(wall);
        return {min(before.liners, sheet(next - 0.5F * liner, liner)), min(before.mediums, sheet(hung * kept + (before.from + 0.5F * wall.caliper), wall.caliper)), next};
    });
    const Dual<2> inside = max(-depth, depth - thickness);
    const Dual<2> lined = shape_coverage(found.liners);
    const Dual<2> waved = shape_coverage(found.mediums);
    const Dual<2> open = (1.0F - lined) * (1.0F - waved);
    const auto browned = with<&shading_surface_properties::base>(held.surface, float4(float3(medium), held.surface.base.a));
    const auto seen = phase_mixed(phase_mixed(with<&shading_surface_properties::roughness>(browned, 1.0F), browned, waved.value), held.surface, lined.value);
    return held
        .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::local_visibility, &Surface_state::constituent>(
            with<&shading_surface_properties::opacity, &shading_surface_properties::thin_wall>(seen, seen.opacity * shape_coverage(inside).value, 0.0F),
            max(held.edge, inside),
            held.local_visibility * metal::mix(1.0F, shaded, open.value),
            held.constituent + uint(waved.value * (1.0F - lined.value) > lined.value))
        .raised(open * -recess);
}

[[gnu::always_inline]] inline auto material_book_block::operator()(const Surface_state held) const -> Surface_state {
    struct Boundary {
        Dual<2> middle;
        Dual<2> gap;
    };

    const auto place = in_plane(held.stock);
    const Dual<2> down = place[1] - face;
    const float groups = float(metal::max(1U, metal::min(leaves, gatherings)));
    const float sheets = metal::max(float(leaves), 1.0F) / groups;
    const float depth = sheets * pitch;
    const auto boundary = [&](const float index) __attribute__((always_inline)) -> Boundary {
        const float4 draw = unit_draws(seed, uint(index));
        const float period = metal::mix(wavelength.x, wavelength.y, draw.x);
        const float height = metal::min(metal::mix(wave.x, wave.y, draw.y), depth - pitch);
        const auto bend = [&] { return cospi(2.0F * (place[0] / period + draw.z)) * (0.5F * height * frequency_clamp(metal::length(place[0].slope) / period)); };
        const float longest = metal::max(length.x, length.y);
        const auto parted = [&] {
            const Dual<2> cell = place[0] / longest + draw.w;
            const float slot = metal::floor(cell.value);
            const float4 own = unit_draws(int2(int(index), int(slot)), branch(seed, 1U));
            const float span = metal::mix(length.x, length.y, own.x) / longest;
            const Dual<2> offset = cell - slot - metal::mix(0.5F * span, 1.0F - 0.5F * span, own.y);
            const float width = metal::min(opening, depth - pitch - height) * own.z;
            return span > 0.0F ? max(1.0F - squared(offset * (2.0F / span)), 0.0F) * (0.5F * width) : Dual<2>();
        };
        return {index * depth + (period > 0.0F ? bend() : Dual<2>()), index > 0.0F && index < groups && opening * longest > 0.0F ? parted() : Dual<2>()};
    };
    const float nearest = metal::clamp(metal::rint(down.value / depth), 0.0F, groups);
    const Boundary seam = boundary(nearest);
    const bool after = nearest <= 0.0F || (nearest < groups && down.value >= seam.middle.value);
    const Boundary other = boundary(nearest + (after ? 1.0F : -1.0F));
    const float first = nearest - float(!after);
    const float count = metal::rint((first + 1.0F) * sheets) - metal::rint(first * sheets);
    const Dual<2> start = after ? seam.middle + seam.gap : other.middle + other.gap;
    const Dual<2> end = after ? other.middle - other.gap : seam.middle - seam.gap;
    const Dual<2> inside = max(start - down, down - end);
    const Dual<2> leaf = (down - start) * count / (end - start);
    const Dual<2> lined = spacing > 0.0F ? periodic_coverage(leaf, 1.0F, metal::saturate(spacing / pitch)) : Dual<2>();
    const Dual<2> air = seam.gap.value > 0.0F ? max(lined, 1.0F - shape_coverage(inside)) : lined;
    const Dual<2> outer = max((first <= 0.0F ? start : boundary(0.0F).middle) - down, down - (first + 1.0F >= groups ? end : boundary(groups).middle));
    const auto cut = with<&shading_surface_properties::opacity, &shading_surface_properties::thin_wall>(held.surface, held.surface.opacity * shape_coverage(outer).value, 0.0F);
    return held.with<&Surface_state::surface, &Surface_state::edge, &Surface_state::local_visibility>(cut, max(held.edge, outer), held.local_visibility * (1.0F - air.value)).raised(-air * recess);
}

#endif
