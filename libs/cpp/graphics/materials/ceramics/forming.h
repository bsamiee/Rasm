#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/random/distributions.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_clay_mark {
    material_strands strands MEANING("Lines of a wire, a die, a comb or a drawn grain of grit, or the folds of a thrown clot");
    uint32_t faces PARAMETER(parameter_unit_one, 0, 7, "Sides it was made on, 1 the laid face, 2 the ends and 4 the beds added together, 0 for all");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of a line from its path as the clay tears") USUAL(0.0F, 0.004F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of that path, 1 for one long bend and 0.4 for a line that tears at every grain") USUAL(0.4F, 1.0F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the natural logarithm of its depth, along a line and between pieces") USUAL(0.0F, 0.8F);
} material_clay_mark;

ROWS(material_clay_mark);

typedef struct material_clay_crack {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces that cracked as they dried") USUAL(0.0F, 0.05F);
    float gape PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a crack at the edge it starts from") USUAL(0.0002F, 0.001F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance it runs in from that edge, 0 to cross the whole piece") USUAL(0.01F, 0.1F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of a crack from its straight line") USUAL(0.0F, 0.004F);
    uint32_t seed SEED("Draw of the cracks");
#ifdef __METAL_VERSION__
    auto opened(const Surface_state held, const float cracked) const -> Dual<2>;
#endif
} material_clay_crack;

typedef struct material_forming {
    uint32_t name WORD("Name a lot finds it by");
    material_clay_mark_rows marks MEANING("Marks of the tools and the hand, in any number");
    material_guide press MEANING("Relief of the mold, a roller or a stamp in the frame of each piece, in meters proud of the face");
    uint32_t pressed PARAMETER(parameter_unit_one, 0, 7, "Sides that relief is on, 1 the laid face, 2 the ends and 4 the beds added together, 0 for all");
    material_spots sand MEANING("Sand of the mold or the table bonded to the face");
    material_patches bare MEANING("Places that came away without their sand");
    material_spots pores MEANING("Pits left where grains fell or burned out");
    material_roughness swell MEANING("Departure of the face from flat");
    material_clay_crack crack;
    float lamination PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the layers an auger or a press left, along which a broken face steps, 0 for clay thrown or molded soft")
        USUAL(0.0F, 0.01F);
    uint32_t seed SEED("Draw of the mold");
#ifdef __METAL_VERSION__
    auto shaped(const Surface_state held, const float skin, const float cracked = 0.0F) const -> Surface_state;
#endif
} material_forming;

ROWS(material_forming);

#ifdef __METAL_VERSION__

struct Opened_body {
    Dual<2> worn MEANING("Meters wear took off the whole face");
    Dual<2> broken MEANING("Share of the texel broken or cut open");
    Dual<2> depth MEANING("Meters from there to the nearest side the piece was fired with");

    static auto of(const Surface_state held) -> Opened_body;

    auto deeper(const float from, const float to) const -> Dual<2> { return mix(smoothstep(from, to, worn), smoothstep(from, to, max(depth, worn)), broken); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIECES]

template <typename Entry, typename Rows>
[[gnu::always_inline]] static inline auto entry_named(const Rows rows, const uint name) -> Entry {
    const auto held = [&]() -> Entry {
        const uint found = row_named<&Entry::name>(rows, name);
        return rows.first[found < rows.count ? found : 0U];
    };
    return rows.count > 0U ? held() : Entry{};
}

static inline auto cut_through(const Surface_unit unit) -> bool { return unit.face != 0U && unit.sawn != 0U; }

static inline auto on_side(const Surface_unit unit, const uint sides) -> bool { return sides == 0U || ((sides >> unit.face) & 1U) != 0U; }

inline auto Opened_body::of(const Surface_state held) -> Opened_body {
    const Surface_unit unit = held.unit;
    const auto buried = [&] {
        const Surface_location at = unit.within;
        const auto beside = [&](const int axis, const float2 heading) { return unit.half_extent[axis] - abs(plane_axis(at, heading)); };
        return min(Dual<2>(-at.point.z, -float2(at.dx.z, at.dy.z)), min(beside(0, float2(1.0F, 0.0F)), beside(1, float2(0.0F, 1.0F))));
    };
    const Dual<2> worn = max(held.surroundings.worn, 0.0F);
    const Dual<2> broken = unit.broken.field();
    return cut_through(unit) ? Opened_body{worn, 1.0F, buried()} : Opened_body{worn, broken, safe_div(unit.break_depth.field(), broken)};
}

// --- [FORMING]

inline auto material_clay_crack::opened(const Surface_state held, const float cracked) const -> Dual<2> {
    const float4 draw = unit_draws(int2(as_type<int>(held.element), 0), seed);
    const float2 half_extent(held.unit.half_extent[0], held.unit.half_extent[1]);
    const auto split = [&] {
        constexpr float farthest_turn = M_PI_4_F;
        constexpr float torn = 0.7F;
        const Dual<2> line = plane_axis(held.unit.within, bearing((2.0F * draw.y - 1.0F) * farthest_turn)) - (2.0F * draw.z - 1.0F) * half_extent.x;
        const Dual<2> path = wander > 0.0F ? line + rough(held.stock, 2.0F * half_extent.y, torn, branch(seed, held.element)) * wander : line;
        const Dual<2> width = run > 0.0F ? max(gape * (1.0F + min(held.edge, 0.0F) * (1.0F / run)), FLT_MIN) : Dual<2>(gape);
        return crowned(1.0F)(path * 2.0F / width) * (-0.5F * farthest_deviation * width);
    };
    return draw.x < share + cracked && gape > 0.0F && metal::all(metal::isfinite(half_extent)) ? split() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_forming::shaped(const Surface_state held, const float skin, const float cracked) const -> Surface_state {
    const Surface_unit unit = held.unit;
    const Dual<2> worn = held.surroundings.worn;
    const Dual<2> left = worn.value > 0.0F ? unit_coverage(worn - metal::max(skin, finest_relief)) : Dual<2>(1.0F);
    const Dual<2> face = cut_through(unit) ? Dual<2>() : (1.0F - unit.broken.field()) * left;
    const auto touched = [&](const uint sides) { return face.value > 0.0F && on_side(unit, sides); };
    const Dual<2> struck = fold(Steps<field_rows_limit>(marks.count), Dual<2>(), [&](const uint index, const Dual<2> before) {
        const material_clay_mark mark = marks.first[index];
        const float run = mark.strands.length;
        const auto drawn = [&] {
            const uint stream = branch(mark.strands.seed, held.element);
            const Dual<2> path = mark.wander > 0.0F ? rough(held.stock, 2.0F * farthest_deviation * run, mark.hurst, branch(stream, 1U)) * mark.wander : Dual<2>();
            const auto weighed = [&] {
                const float own = normal_quantile(unit_draws(int2(as_type<int>(stream), 0), seed)).x;
                return exp((rough<1U>(held.stock, run, 1.0F, branch(stream, 2U)) + own) * (M_SQRT1_2_F * mark.pressure)) * face;
            };
            return before + mark.strands.relief(straight_guide(held.stock, 0.0F, held.period).steered(path)) * (mark.pressure > 0.0F ? weighed() : face);
        };
        return touched(mark.faces) ? drawn() : before;
    });
    const Dual<2> cut = struck + crack.opened(held, cracked);
    const Dual<2> torn = skin > 0.0F ? unit_coverage(cut + skin) * face : Dual<2>();
    const Dual<2> relief = touched(pressed) ? press(unit.within * float3(1.0F, -1.0F, 1.0F)) * face : Dual<2>();
    const Dual<2> broken = unit.broken.field();
    const auto stepped = [&] {
        constexpr float riser = 0.15F;
        const Dual<2> layers = safe_div(unit.break_depth.field(), broken) * (1.0F / lamination) + rough(held.stock, 32.0F * lamination, 0.8F, branch(seed, 3U)) * 0.25F;
        const float whole = metal::floor(layers.value);
        const float seen = frequency_clamp(metal::length(layers.slope));
        return (layers - whole - smoothstep(0.5F - riser, 0.5F + riser, layers - whole)) * (lamination * seen) * broken;
    };
    const Dual<2> ledges = lamination > 0.0F && broken.value > 0.0F ? stepped() : Dual<2>();
    const Surface_state open = broken_off(held, Chipped{-cut * torn, torn});
    const Surface_state worked = open.raised(cut * (1.0F - torn) + relief + ledges + swell(held.stock, seed));
    return pores.settled(sand.settled(worked, face * (1.0F - torn) * (1.0F - bare(held.stock))), 1.0F);
}

#endif
