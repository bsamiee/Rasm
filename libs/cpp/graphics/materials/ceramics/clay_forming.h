#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/breakage/chipping.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_clay_mark {
    material_strands strands MEANING("Lines of a wire, a die, a comb or a drawn grain of grit, or the folds of a thrown clot");
    uint32_t sides PARAMETER(parameter_unit_one, 0, 7, "Sides of the piece it was made on, 1 the long face, 2 the ends and 4 the beds added together, 0 for all");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of a line from its path as the clay tears") USUAL(0.0F, 0.004F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of that path, 1 for one long bend and 0.4 for a line that tears at every grain") USUAL(0.4F, 1.0F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the natural logarithm of its depth, along a line and between pieces") USUAL(0.0F, 0.8F);
} material_clay_mark;

ROWS(material_clay_mark);

typedef struct SUBJECT(relief) material_clay_crack {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pieces that cracked as they dried") USUAL(0.0F, 0.05F);
    float gape PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a crack at the edge it starts from") USUAL(0.0002F, 0.001F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance it runs in from that edge, 0 to cross the whole piece") USUAL(0.01F, 0.1F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of a crack from its straight line") USUAL(0.0F, 0.004F);
    uint32_t seed SEED("Draw of the cracks");
#ifdef __METAL_VERSION__
    auto opened(const Surface_state& held, const float cracked) const -> Dual<2>;
#endif
} material_clay_crack;

typedef struct SUBJECT(form) material_forming {
    uint32_t name WORD("Name a lot finds it by");
    float lamination PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the layers an auger or a press left, along which a broken face steps, 0 for clay thrown or molded soft")
        USUAL(0.0F, 0.01F);
    material_clay_mark_rows marks MEANING("Marks of the tools and the hand, in any number");
    material_spots sand MEANING("Sand of the mold or the table bonded to the face");
    material_patches bare MEANING("Places that came away without their sand");
    material_spots pores MEANING("Pits left where grains fell or burned out");
    material_roughness swell MEANING("Departure of the face from flat");
    material_clay_crack crack;
    uint32_t seed SEED("Draw of the mold");
#ifdef __METAL_VERSION__
    auto shaped(const Surface_state& held, const material_mix& clay, const float cracked = 0.0F) const -> Surface_state;
#endif
} material_forming;

ROWS(material_forming);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Opened_body {
    Dual<2> worn MEANING("Meters gone from the whole face");
    Dual<2> broken MEANING("Share of the texel broken or cut open");
    Dual<2> depth MEANING("Meters from the open part to the nearest side the piece was made with");

    [[gnu::always_inline]] static auto of(const Surface_state& held) -> Opened_body {
        const Dual<2> broken = held.unit.broken.field();
        return {max(held.surroundings.worn, 0.0F), broken, safe_div(held.unit.break_depth.field(), broken)};
    }

    auto deeper(const float from, const float to) const -> Dual<2> { return mix(smoothstep(from, to, worn), smoothstep(from, to, max(depth, worn)), broken); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto on_side(const Surface_unit& unit, const uint sides) -> bool { return sides == 0U || ((sides >> unit.face) & 1U) != 0U; }

inline auto material_clay_crack::opened(const Surface_state& held, const float cracked) const -> Dual<2> {
    const float4 draw = unit_draws(int2(as_type<int>(held.element), 0), seed);
    const float2 half_extent = float3(held.unit.half_extent).xy;
    const Dual<2> radius = 0.5F * gape * (run > 0.0F ? 1.0F + min(held.edge, 0.0F) / run : Dual<2>(1.0F));
    const auto split = [&] {
        constexpr float farthest_turn = M_PI_4_F;
        constexpr float torn = 0.7F;
        const Dual<2> line = plane_axis(held.unit.within, bearing((2.0F * draw.y - 1.0F) * farthest_turn)) - (2.0F * draw.z - 1.0F) * half_extent.x;
        const Dual<2> path = wander > 0.0F ? line + rough(held.stock, 2.0F * half_extent.y, torn, branch(seed, held.element)) * wander : line;
        return crowned(1.0F)(path / radius) * (-farthest_deviation * radius);
    };
    return draw.x < share + cracked && radius.value > 0.0F && present(half_extent) ? split() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_forming::shaped(const Surface_state& held, const material_mix& clay, const float cracked) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const float skin = clay.matrix.skin.thickness;
        const Opened_body body = Opened_body::of(held);
        const Dual<2> face = 1.0F - body.deeper(0.0F, metal::max(skin, finest_relief));
        const auto strike = [&](const uint index, const Dual<2> before) __attribute__((noinline)) -> Dual<2> {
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
            return on_side(held.unit, mark.sides) ? drawn() : before;
        };
        const Dual<2> struck = fold(Steps<field_rows_limit>(face.value > 0.0F ? marks.count : 0U), Dual<2>(), strike);
        const Dual<2> cut = struck + crack.opened(held, cracked);
        const Dual<2> torn = skin > 0.0F ? unit_coverage(cut + skin) * face : Dual<2>();
        const auto stepped = [&]() __attribute__((always_inline)) {
            constexpr float riser = 0.15F;
            const Dual<2> layers = body.depth * (1.0F / lamination) + rough(held.stock, 32.0F * lamination, 0.8F, branch(seed, 3U)) * 0.25F;
            const Dual<2> part = layers - metal::floor(layers.value);
            return (part - smoothstep(0.5F - riser, 0.5F + riser, part)) * (lamination * frequency_clamp(metal::length(layers.slope))) * body.broken;
        };
        const Dual<2> ledges = lamination > 0.0F && body.broken.value > 0.0F && held.unit.sawn == 0U ? stepped() : Dual<2>();
        const Dual<2> relief = ledges + swell(held.stock, seed);
        const float profile = safe_div(relief.value + cut.value, metal::max(swell.amplitude, clay.matrix.relief));
        const Surface_state worked = clay.formed(broken_off(held, Chipped{-cut * torn, torn}), {.profile = profile}).raised(cut * (1.0F - torn) + relief);
        return pores.settled(sand.settled(worked, face * (1.0F - torn) * (1.0F - bare(held.stock))), 1.0F);
    });
}

#endif
