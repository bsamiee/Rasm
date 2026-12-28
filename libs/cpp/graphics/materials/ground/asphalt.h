#pragma once

#include "granular.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_asphalt {
    material_bed mastic MEANING("Bitumen, filler and fine sand between the stones, and the swells the roller left");
    material_stones stones;
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Median thickness of the bitumen over a stone") USUAL(0.000006F, 0.00002F);
    float adhesion PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that thickness between stones") USUAL(0.2F, 1.0F);
    float stripping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stones bitumen never held to") USUAL(0.0F, 0.05F);
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth tires took off the highest faces, baring each stone that reached above it") USUAL(0.0F, 0.0005F);
    float tracking PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that wear between wheel paths and the rest");
    float track PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between places tires wear most") USUAL(0.3F, 2.0F);
    float ravelling PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth of loose mastic worn out at an open crack") USUAL(0.0F, 0.004F);
    material_fractures cracks;
    uint32_t seed MEANING("Draw of the film");
    STAGE
} material_asphalt;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_asphalt::operator()(const Surface_state substrate) const -> Surface_state {
    const float grain = stones.aggregate.packing.grading.diameter();
    const Bedding bed_plane{substrate.stock.normal()};
    const auto sample_pavement = [&](const Surface_state ground, const Dual<2> loosened, const Bedding bedding) {
        const Particle_bed bed = mastic.formed(ground, grain, mastic.moisture, 1.0F, bedding);
        const Surface_state bound = bed.state;
        const auto traffic_wear_scale = [&] {
            const float2 travel = bearing(mastic.ruts.direction);
            const float along = metal::min(safe_div(track, mastic.ruts.reach), 1.0F);
            const metal::float3x3 lanes(float3(travel.x * along, -travel.y, 0.0F), float3(travel.y * along, travel.x, 0.0F), float3(0.0F, 0.0F, 1.0F));
            const Surface_location road = lanes * ground.site;
            const Dual<2> path = ruggedness(road, track, metal::exp2(-brownian), branch(seed, 2U));
            return exp((path - 0.5F * tracking * uneven(path).seen) * tracking);
        };
        const Dual<2> traffic = (track * tracking > 0.0F ? traffic_wear_scale() : Dual<2>(1.0F)) * (wear * (1.0F + max(ground.wear, bed.compaction)));
        const float amplitude = stones.face.amplitude;
        const auto weather_aggregate = [&](const Particle_mineral mineral, const Aggregate_sample aggregate_sample, const Dual<2> face) -> Particle_finish {
            const auto abrade_coarse_aggregate = [&]() -> Particle_finish {
                const float4 draw = unit_draws(pcg(uint4(aggregate_sample.element, seed, 1U, 0U)));
                const float coated = film * lognormal(adhesion, normal_quantile(draw.x));
                const Dual<2> reached = aggregate_sample.crown + face + mineral.relief - (amplitude + coated - traffic);
                const Dual<2> bare = film == 0.0F || draw.y < stripping ? Dual<2>(1.0F) : coverage(-reached);
                return {phase_mixed(bound.surface, mineral.surface, bare.value), (1.0F - bare) * coated - max(reached, 0.0F) * mineral.abrasion, bare.value};
            };
            const auto abrade_fine_aggregate = [&]() -> Particle_finish {
                const float abraded = normal_survival(safe_div(amplitude + film - traffic.value, amplitude + film));
                const float bare = film > 0.0F ? metal::mix(abraded, 1.0F, stripping) : 1.0F;
                return {.surface = phase_mixed(bound.surface, mineral.surface, bare), .wear = bare};
            };
            return aggregate_sample.share.value > 0.0F ? abrade_coarse_aggregate() : abrade_fine_aggregate();
        };
        const Dual<2> hold = mix(stones.exposure.hold, 1.0F, loosened);
        return stones.settled(bed, stones.exposure.recess + ravelling * loosened, hold, weather_aggregate);
    };
    const auto sample_cracked_pavement = [&] {
        const float depth = ravelling * grain > 0.0F ? -metal::log(least_share) * metal::max(grain, cracks.network.maximum_opening()) : 0.0F;
        const Fractured found = fractures(cracks, substrate.stock, 1.0F, depth);
        const Dual<2> reach = depth > 0.0F && found.presence.value > 0.0F ? found.presence * found.influence(max(grain, found.opening)) : Dual<2>();
        const Dual<2> loosened = reach.value > 0.0F ? saturate(exceeding(ruggedness(substrate.stock, grain, metal::exp2(-brownian), branch(seed, 3U)), 0.0F) * reach) : Dual<2>();
        return fractured(cracks, found, substrate, [&](const Surface_state ground) { return sample_pavement(ground, loosened, bed_plane.moved(found)); });
    };
    return cracks.network.aperture > 0.0F && cracks.network.active() ? sample_cracked_pavement() : sample_pavement(substrate, Dual<2>(), bed_plane);
}

#endif
