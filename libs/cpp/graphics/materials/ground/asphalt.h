#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "granular.h"

#ifdef __METAL_VERSION__
#include "../aggregates/packing.h"
#include "../structure/relief.h"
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
    const auto sample_pavement = [&](const Surface_state ground, const Dual<2> loosened) {
        const Particle_bed bed = mastic.formed(ground);
        const Surface_state bound = bed.state;
        const auto traffic_wear_scale = [&] {
            const float2 travel = bearing(mastic.ruts.direction);
            const float along = metal::min(safe_div(track, mastic.ruts.reach), 1.0F);
            const metal::float3x3 lanes(float3(travel.x * along, -travel.y, 0.0F), float3(travel.y * along, travel.x, 0.0F), float3(0.0F, 0.0F, 1.0F));
            const Surface_location road = lanes * ground.site;
            const Dual<2> path = ruggedness(road, track, brownian, branch(seed, 2U));
            return exp((path - 0.5F * tracking * uneven(path).seen) * tracking);
        };
        const Dual<2> traffic = (track * tracking > 0.0F ? traffic_wear_scale() : Dual<2>(1.0F)) * (wear * (1.0F + bound.wear));
        const float amplitude = stones.face.amplitude;
        const auto weather_aggregate = [&](const metal_surface_properties stone, const material_particle_kind mineral, const Aggregate_sample aggregate_sample, const Dual<2> face) -> Particle_finish {
            const auto abrade_coarse_aggregate = [&]() -> Particle_finish {
                const float4 draw = unit_draws(pcg(uint4(aggregate_sample.element, seed, 1U, 0U)));
                const float coated = film * lognormal(adhesion, normal_quantile(draw.x));
                const Dual<2> reached = aggregate_sample.crown + face + mineral.body.relief - (amplitude + coated - traffic);
                const Dual<2> bare = film == 0.0F || draw.y < stripping ? Dual<2>(1.0F) : coverage(-reached);
                return {phase_mixed(bound.surface, stone, bare.value), (1.0F - bare) * coated - max(reached, 0.0F) * mineral.abrasion, bare.value};
            };
            const auto abrade_fine_aggregate = [&]() -> Particle_finish {
                const float abraded = normal_survival(safe_div(amplitude + film - traffic.value, amplitude + film));
                const float bare = film > 0.0F ? metal::mix(abraded, 1.0F, stripping) : 1.0F;
                return {.surface = phase_mixed(bound.surface, stone, bare), .wear = bare};
            };
            return aggregate_sample.share.value > 0.0F ? abrade_coarse_aggregate() : abrade_fine_aggregate();
        };
        const auto recess = [&](const float3 point) {
            const float3 slope = surface_gradient(ground.stock, loosened);
            return max(Dual<3>(stones.exposure.recess + loosened.value + metal::dot(point - ground.stock.point, slope), slope), 0.0F);
        };
        const auto exposure = with<&material_exposure::hold>(stones.exposure, metal::mix(stones.exposure.hold, 1.0F, metal::saturate(safe_div(loosened.value, ravelling))));
        const auto coarse = with<&material_stones::exposure>(stones, exposure);
        return coarse.settled(bed, recess, weather_aggregate);
    };
    const auto sample_cracked_pavement = [&] {
        const Fractured found = fractures(cracks, substrate.stock);
        const float grain = stones.aggregate.packing.grading.diameter();
        const auto sample_ravelling = [&] {
            const float reach = metal::max(grain, found.opening);
            const Dual<2> weak = exceeding(ruggedness(substrate.stock, grain, brownian, branch(seed, 3U)), 0.0F);
            return weak * exp(-max(found.edge, 0.0F) / reach) * (ravelling * found.presence);
        };
        const Dual<2> loss = ravelling * grain > 0.0F && found.presence > 0.0F && metal::isfinite(found.edge.value) ? sample_ravelling() : Dual<2>();
        return fractured(cracks, found, substrate, [&](const Surface_state ground) { return sample_pavement(ground, loss); });
    };
    return cracks.aperture > 0.0F && cracks.sized() ? sample_cracked_pavement() : sample_pavement(substrate, Dual<2>());
}

#endif
