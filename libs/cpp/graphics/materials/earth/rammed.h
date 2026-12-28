#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/cement/concrete.h"
#include "graphics/materials/ground/bed.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_earth_mix {
    uint32_t name WORD("Name of the lot its lifts belong to, which joints, wear and growth can answer to");
    packed_float3 color COLOR("Color of the mix while dry, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lifts rammed from it, against those of the other mixes");
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10 where the rammer packed it, raised by lime or cement, 0 for that of the soil") USUAL(0.1F, 0.35F);
} material_earth_mix;

ROWS(material_earth_mix);

typedef struct ROLE(substance, 1.0F) material_rammed_earth {
    material_matrix soil MEANING(
        "Clay, silt and sand packed in a form, its porosity that of the loose layer, its hardness that under the rammer and its skin the fines the form pressed over the face, which rain takes first");
    material_stones stones MEANING("Gravel in the mix, its recess the depth left open between stones where nothing was packed");
    material_earth_mix_rows mixes MEANING("Earths the lifts are rammed from, the soil alone where none has a share");
    material_lifts lifts MEANING("Layers rammed one on the other, their slump the dish the rammer left");
    material_ties ties MEANING("Holes of the rods that held the form");
    material_fractures settlement MEANING("Cracks opened as the earth settled and dried");
    material_roughness swell MEANING("Bow of the form between its props, which the wall keeps");
    float compaction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loose soil's pores closed right under the rammer") USUAL(0.4F, 0.65F);
    float foot PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Radius of the rammer's foot. Its pressure fades over that depth, so a tall lift stays open and soft at its base, 0 packing the whole lift alike")
        USUAL(0.028F, 0.09F);
#ifdef __METAL_VERSION__
    auto pressure(const Dual<2> depth) const -> Dual<2>;
#endif
    STAGE
} material_rammed_earth;

static_assert(sizeof(material_earth_mix) == 24U && alignof(material_earth_mix) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPACTION]

inline auto material_rammed_earth::pressure(const Dual<2> depth) const -> Dual<2> {
    const Dual<2> down = max(depth, 0.0F);
    const Dual<2> spread = down / length(down, Dual<2>(foot));
    return 1.0F - spread * spread * spread;
}

// --- [WALL]

inline auto material_rammed_earth::operator()(const Surface_state substrate) const -> Surface_state {
    constexpr float closing = 0.25F;

    const Steps<field_rows_limit> choices(mixes.count);
    const float mixed = fold(choices, 0.0F, [&](const uint index, const float sum) { return sum + mixes.first[index].share; });
    const auto rammed = [&](const Surface_state wall) {
        const bool layered = lifts.height > 0.0F;
        const Lift lift = layered ? lifts.laid(wall.site) : Lift{};
        const Dual<2> seen = layered ? lift.visibility(wall.site) : Dual<2>();
        const uint key = branch(lifts.seed, as_type<uint>(lift.standard));
        const auto drawn = [&] {
            const material_earth_mix own = mixes.first[row_drawn<&material_earth_mix::share, &material_earth_mix::name>(mixes, [&](const uint name) { return unit_draws(key, name).x; })];
            const float3 mean = fold(choices, float3(0.0F), [&](const uint next, const float3 sum) { return sum + mixes.first[next].share * float3(mixes.first[next].color); }) / mixed;
            return material_earth_mix{.name = own.name, .color = metal::mix(mean, float3(own.color), seen.value), .hardness = own.hardness > 0.0F ? own.hardness : soil.body.hardness};
        };
        const material_earth_mix earth = mixed > 0.0F ? drawn() : material_earth_mix{.color = soil.body.solved().color, .hardness = soil.body.hardness};
        const auto through = [&](const float exponent) {
            const auto levels = [&](const auto... part) { return (... + powr(pressure(lifts.height * part), exponent)) * (1.0F / float(sizeof...(part))); };
            const auto own = [&] { return mix(levels(0.125F, 0.375F, 0.625F, 0.875F), powr(pressure(lift.below), exponent), seen); };
            return layered && foot > 0.0F ? own() : Dual<2>(1.0F);
        };
        const Dual<2> openness = 1.0F - compaction * through(closing);
        const Dual<2> washed = openness * stones.exposure.recess;
        const Dual<2> bowed = swell(wall.stock, branch(soil.seed, 3U));
        const Particle_bed packed =
            soil.colored(float3(earth.color))
                .formed(wall.raised(bowed), {.diameter = stones.aggregate.packing.grading.diameter(), .lost = washed, .pressed = through(closing), .openness = openness, .standing = openness});
        const Particle_bed ground = with<&Particle_bed::state>(packed, packed.state.with<&Surface_state::hardness, &Surface_state::lot>(earth.hardness * through(1.0F), earth.name));
        const Dual<2> open = washed * (1.0F - packed.covered);
        const Surface_state exposed = stones.aggregate.packing.volume > 0.0F ? stones.settled(ground, open, stones.exposure.hold * openness) : ground.surface();
        return exposed >> lifts >> ties;
    };
    const auto settled = [&] {
        const Fractured found = fractures(settlement, substrate.stock);
        return fractured(settlement, found, substrate, [&](const Surface_state wall) {
            return rammed(wall.with<&Surface_state::stock>(with<&Surface_location::curvature>(found.stock, substrate.stock.curvature + found.bend)));
        });
    };
    return settlement.network.aperture > 0.0F && settlement.network.active() ? settled() : rammed(substrate);
}

#endif
