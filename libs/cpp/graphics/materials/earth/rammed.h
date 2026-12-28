#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/cement/formwork.h"
#include "graphics/materials/ground/bed.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_earth_mix {
    material_matrix soil MEANING("Clay, silt and sand packed in a form, its porosity that of the loose layer, its hardness that under the rammer and its skin the fines the form pressed over the "
                                 "face, which rain takes first");
    material_stones stones MEANING("Gravel in it, its recess the depth left open between stones where nothing was packed");
    float compaction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loose soil's pores closed right under the rammer, less where it was rammed too dry or too wet") USUAL(0.4F, 0.65F);
    float share SHARE("Lifts rammed from it, where no mix states courses");
    uint32_t courses PARAMETER(parameter_unit_one, 0, 1024, "Lifts rammed from it before the next mix listed, the first following the last again. 0 throughout to draw each lift by the shares")
        USUAL(0, 12);
    float line PARAMETER(parameter_unit_meter,
        0.0F,
        1.0F,
        "Height of the line it makes along the top of its lift, the mix listed before it filling the rest, as lime rammed in to slow the rain on the face. 0 where it fills the lift")
        USUAL(0.0F, 0.06F);
    float proud PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Distance it stands out before the wall, below 0 behind it") USUAL(0.0F, 0.02F);
    uint32_t name WORD("Name of the lot its lifts belong to, which joints, wear and growth can answer to");
} material_earth_mix;

ROWS(material_earth_mix);

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_rammed_earth {
    material_earth_mix_rows mixes MEANING("Earths the lifts are rammed from, in the order they go up where they state courses. No wall without one");
    material_lifts lifts MEANING("Layers rammed one on the other, their slump the dish the rammer left");
    material_formwork form MEANING("Contact with the boards or sheets the earth was rammed against, which are the surface beneath, a joint where each climb of the form ended. Their marks lie in the "
                                   "skin and go with it");
    material_roughness swell MEANING("Bow of the form between its props, which the wall keeps");
    material_ties ties MEANING("Holes of the rods that held the form");
    material_fractures settlement MEANING("Cracks opened as the earth settled and dried");
    float foot PARAMETER(parameter_unit_meter,
        0.0F,
        1.0F,
        "Radius of the rammer's foot. Its pressure fades over that depth and comes back from the hard lift beneath, so a tall lift stays open and soft toward its base, 0 packing the whole lift alike")
        USUAL(0.028F, 0.09F);
    uint32_t seed SEED("Draw of the earth of each lift and of the bow");
#ifdef __METAL_VERSION__
    auto sequence() const -> uint {
        return fold(Steps<field_rows_limit>(mixes.count), 0U, [&](const uint row, const uint sum) { return sum + mixes.first[row].courses; });
    }

    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{{float2(0.0F, lifts.height * float(sequence())), float2(0.0F), 0.0F}}}; }

    auto pressure(const Dual<2> below, const Dual<2> above) const -> Dual<2>;
#endif
    STAGE
} material_rammed_earth;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPACTION]

inline auto material_rammed_earth::pressure(const Dual<2> below, const Dual<2> above) const -> Dual<2> {
    const auto reached = [&](const Dual<2> depth) {
        const Dual<2> down = max(depth, 0.0F);
        const Dual<2> spread = down / length(down, Dual<2>(foot));
        return 1.0F - spread * spread * spread;
    };
    return (reached(below) + reached(below + 2.0F * above)) / (1.0F + reached(2.0F * (below + above)));
}

// --- [WALL]

inline auto material_rammed_earth::operator()(const Surface_state substrate) const -> Surface_state {
    enum Stream : uint { earths = 1U, bowing = 3U };

    constexpr float closing = 0.25F;

    const Steps<field_rows_limit> choices(mixes.count);
    const uint order = sequence();
    const Pattern_period period = wall_period(substrate);
    const float pitch = Lattice_repeat::fitted(period, float2(0.0F, lifts.height), float2(1.0F, float(metal::max(order, 1U)))).pitch.y;
    const material_lifts layers = with<&material_lifts::height>(lifts, pitch);
    const bool layered = pitch > 0.0F;

    // --- [MIXES]

    const auto before = [&](const uint row) { return (row > 0U ? row : mixes.count) - 1U; };
    const auto color_of = [&](const uint row) {
        const material_constituent body = mixes.first[row].soil.body;
        return float3(body.solved().color);
    };
    const auto row_of = [&](const Lift lift) {
        const auto ordered = [&] {
            const int turn = lift.course % int(order);
            const uint place = uint(turn < 0 ? turn + int(order) : turn);
            return fold(choices, uint2(0U, place), [&](const uint row, const uint2 held) {
                const uint own = mixes.first[row].courses;
                return row == held.x && held.y >= own ? uint2(row + 1U, held.y - own) : held;
            }).x;
        };
        return order > 0U ? ordered() : row_drawn<&material_earth_mix::share, &material_earth_mix::name>(mixes, [&](const uint name) { return unit_draws(lift.key, branch(seed, earths), name).x; });
    };
    const auto mean = [&] {
        const float4 whole = fold(choices, float4(0.0F), [&](const uint row, const float4 sum) {
            const device material_earth_mix& next = mixes.first[row];
            const float part = next.line > 0.0F ? metal::saturate(next.line / pitch) : 1.0F;
            return sum + (order > 0U ? float(next.courses) : next.share) * float4(metal::mix(color_of(before(row)), color_of(row), part), 1.0F);
        });
        return whole.a > 0.0F ? whole.rgb / whole.a : color_of(0U);
    };

    const auto rammed = [&](const Surface_state wall) {
        const Lift lift = layered ? layers.laid(wall.site, period) : Lift{};
        const Dual<2> seen = layered ? lift.visibility(wall.site) : Dual<2>();
        const uint row = layered ? row_of(lift) : 0U;
        const float line = mixes.first[row].line;
        const Dual<2> within = layered ? shape_coverage(line > 0.0F ? lift.below - line : -min(lift.below, lift.above)) * seen : Dual<2>(1.0F);
        const material_earth_mix earth = mixes.first[line > 0.0F && within.value < 0.5F ? before(row) : row];
        const float3 dyed = line > 0.0F ? metal::mix(color_of(before(row)), color_of(row), within.value) : color_of(row);
        const float3 color = layered && mixes.count > 1U ? metal::mix(mean(), dyed, seen.value) : dyed;

        // --- [PACKING]

        const auto through = [&](const float exponent) {
            const auto levels = [&](const auto... part) { return (... + powr(pressure(pitch * part, pitch * (1.0F - part)), exponent)) * (1.0F / float(sizeof...(part))); };
            const auto own = [&] { return mix(levels(0.125F, 0.375F, 0.625F, 0.875F), powr(pressure(lift.below, lift.above), exponent), seen); };
            return layered && foot > 0.0F ? own() : Dual<2>(1.0F);
        };
        const Dual<2> firm = through(closing);
        const Dual<2> openness = 1.0F - earth.compaction * firm;
        const Dual<2> washed = openness * earth.stones.exposure.recess;
        const Surface_state cast = form.pressed(wall).state;
        const Surface_state front = cast.raised(swell(cast.stock, branch(seed, bowing)) + within * mixes.first[row].proud);
        const Particle_bed packed =
            earth.soil.colored(color).formed(front, {.diameter = earth.stones.aggregate.packing.grading.diameter(), .lost = washed, .pressed = firm, .openness = openness, .standing = openness});
        const Particle_bed ground = with<&Particle_bed::state>(packed, packed.state.with<&Surface_state::hardness, &Surface_state::lot>(earth.soil.body.hardness * through(1.0F), earth.name));
        const Surface_state exposed =
            earth.stones.aggregate.packing.volume > 0.0F ? earth.stones.settled(ground, washed * (1.0F - packed.covered), earth.stones.exposure.hold * openness) : ground.surface();
        return form.marked(exposed, wall, packed.covered) >> layers >> ties;
    };
    const Surface_state ground = form.transfer > 0.0F ? substrate.with<&Surface_state::stock, &Surface_state::period>(site_in_view(substrate), period) : substrate;
    const auto cracked = [&] {
        const Fractured crack = fractures(settlement, ground);
        return settlement.sealed(rammed(settlement.parted(ground, crack)), ground, filled(settlement, crack));
    };
    return mixes.count == 0U ? substrate : settlement.network.aperture > 0.0F && settlement.network.active() ? cracked() : rammed(ground);
}

#endif
