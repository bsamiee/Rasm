#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/cement/concrete.h"
#include "graphics/materials/ground/granular.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_earth_mixes = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_earth_mix {
    packed_float3 color COLOR("Color of the mix while dry, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lifts rammed from it, against those of the other mixes");
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10 where the rammer packed it, raised by lime or cement, 0 for that of the soil") USUAL(0.1F, 0.35F);
    uint32_t reserved[3];
} material_earth_mix;

typedef struct ROLE(substance, 1.0F) material_rammed_earth {
    material_matrix soil MEANING("Clay, silt and sand packed in a form, its porosity that of the loose layer and its hardness that under the rammer");
    material_stones stones MEANING("Gravel in the mix, its recess the depth left open between stones where nothing was packed");
    material_earth_mix mixes MEANING("Earths the lifts are rammed from, the soil alone where none has a share")[material_earth_mixes];
    material_lifts lifts MEANING("Layers rammed one on the other, their slump the dish the rammer left");
    material_ties ties MEANING("Holes of the rods that held the form");
    material_fractures settlement MEANING("Cracks opened as the earth settled and dried");
    material_fracture_walls swell MEANING("Bow of the form between its props, which the wall keeps");
    float compaction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loose soil's pores closed right under the rammer") USUAL(0.4F, 0.65F);
    float foot PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Radius of the rammer's foot. Its pressure fades over that depth, so a tall lift stays open and soft at its base, 0 packing the whole lift alike")
        USUAL(0.028F, 0.09F);
    float skin PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the fines the form pressed over the face, which rain takes first") USUAL(0.0001F, 0.001F);
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness a smooth form took from that skin") USUAL(0.0F, 0.4F);
#ifdef __METAL_VERSION__
    auto pressure(const Dual<2> depth) const -> Dual<2>;
#endif
    STAGE
} material_rammed_earth;

static_assert(sizeof(material_earth_mix) == 32U);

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

    struct Rammed_mix {
        material_earth_mix earth;
        uint lot;
    };

    const Bedding bed_plane{substrate.stock.normal()};
    const Steps<material_earth_mixes> choices;
    const float mixed = fold(choices, 0.0F, [&](const uint index, const float sum) { return sum + mixes[index].share; });
    const material_earth_mix native{.color = soil.body.color, .hardness = soil.body.hardness};
    const auto rammed = [&](const Surface_state wall, const Bedding bedding) {
        const bool layered = lifts.height > 0.0F;
        const Lift lift = layered ? lifts.laid(wall.site) : Lift{};
        const Dual<2> seen = layered ? lift.visibility(wall.site) : Dual<2>();
        const uint key = branch(lifts.seed, as_type<uint>(lift.standard));
        const auto drawn = [&] {
            const uint index = weighted_index(choices, unit_draws(uint2(key)).x, mixed, [&](const uint next) { return mixes[next].share; });
            const float3 mean = fold(choices, float3(0.0F), [&](const uint next, const float3 sum) { return sum + mixes[next].share * float3(mixes[next].color); }) / mixed;
            const material_earth_mix own = mixes[index];
            return Rammed_mix{{.color = metal::mix(mean, float3(own.color), seen.value), .hardness = own.hardness > 0.0F ? own.hardness : soil.body.hardness}, branch(lifts.seed, index + 1U)};
        };
        const Rammed_mix chosen = mixed > 0.0F ? drawn() : Rammed_mix{native, 0U};
        const auto through = [&](const float exponent) {
            const auto levels = [&](const auto... part) { return (... + powr(pressure(lifts.height * part), exponent)) * (1.0F / float(sizeof...(part))); };
            const auto own = [&] { return mix(levels(0.125F, 0.375F, 0.625F, 0.875F), powr(pressure(lift.below), exponent), seen); };
            return layered && foot > 0.0F ? own() : Dual<2>(1.0F);
        };
        const Dual<2> openness = 1.0F - compaction * through(closing);
        const Dual<2> bowed = swell.amplitude > 0.0F ? granular_field(swell, wall.stock, bedding.bend, branch(soil.seed, 3U))(0) : Dual<2>();
        const auto batch = with<&material_matrix::body>(soil, with<&material_constituent::color>(soil.body, chosen.earth.color));
        const Particle_bed packed = batch.formed(wall.raised(bowed), {.diameter = stones.aggregate.packing.grading.diameter(), .openness = openness, .standing = openness, .bend = bedding.bend});
        const Dual<2> left = max(skin * (1.0F - openness) - wall.surroundings.worn, 0.0F);
        const Dual<2> covered_by_skin = saturate(left * safe_div(1.0F, skin));
        const Surface_state fines = packed.state.with<&Surface_state::surface, &Surface_state::hardness, &Surface_state::lot>(
            recolored(packed.state.surface, packed.state.surface.base.rgb, polish * covered_by_skin.value), chosen.earth.hardness * through(1.0F), chosen.lot);
        const Particle_bed ground = with<&Particle_bed::state, &Particle_bed::grains, &Particle_bed::bedding>(packed, fines, packed.grains * (1.0F - covered_by_skin), bedding);
        const Dual<2> open = max(openness * stones.exposure.recess - left, 0.0F);
        const Surface_state exposed = stones.aggregate.packing.volume > 0.0F ? stones.settled(ground, open, stones.exposure.hold * openness) : ground.surface();
        return exposed >> lifts >> ties;
    };
    const auto settled = [&] {
        const Fractured found = fractures(settlement, substrate.stock);
        return fractured(settlement, found, substrate, [&](const Surface_state wall) { return rammed(wall, bed_plane.moved(found)); });
    };
    return settlement.network.aperture > 0.0F && settlement.network.active() ? settled() : rammed(substrate, bed_plane);
}

#endif
