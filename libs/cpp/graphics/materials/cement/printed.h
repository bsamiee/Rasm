#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "concrete.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_printed_concrete {
    material_paste paste;
    float height PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Height of one bead over the next") USUAL(0.005F, 0.05F);
    float bulge PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance the middle of a bead stands before the seam to its neighbor") USUAL(0.001F, 0.02F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of its section: 1 a ridge, 2 round, more flatter as a side blade leaves it") USUAL(2.0F, 5.0F);
    float slump PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Standard deviation of a seam's height along a wall") USUAL(0.0F, 0.003F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of how far a bead stands out along its length") USUAL(0.0F, 0.003F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance along a bead between those departures") USUAL(0.05F, 0.5F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 30.0F, "Length the nozzle travels before stopping, 0 for an uninterrupted bead");
    float splice PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of the restart before the nozzle feeds a full bead");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the travel distance by which restarts are shifted from bead to bead");
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of the skin as the nozzle dragged it") USUAL(0.0F, 0.001F);
    float grain PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the coarsest of those drags") USUAL(0.001F, 0.01F);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Their length over that height") USUAL(3.0F, 20.0F);
    float tone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between beads") USUAL(0.0F, 0.1F);
    uint32_t seed MEANING("Draw of the print");
    STAGE
} material_printed_concrete;

#ifdef __METAL_VERSION__

#include "../aggregates/packing.h"
#include "../structure/relief.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_printed_concrete::operator()(const Surface_state substrate) const -> Surface_state {
    constexpr float persistence = 0.55F;
    const Surface_location at = substrate.site;
    const Dual<2> sag = slump * reach > 0.0F ? undulation(at * float3(1.0F, 0.0F, 1.0F), reach, branch(seed, 1U)) * slump : Dual<2>();
    const Dual<2> level = (plane_axis(at, float2(0.0F, 1.0F)) + sag) * (1.0F / height);
    const float bead = metal::floor(level.value);
    const uint key = branch(seed, as_type<uint>(int(bead)));
    const float seen = noise_visibility(metal::length(level.slope));
    const Dual<2> mean = Dual<2>(fullness / (fullness + 1.0F)) + hidden(level, 4.0F * fullness * fullness / metal::max(2.0F * fullness - 1.0F, 0.5F), seen);
    const auto section = [&](const float place) { return 1.0F - metal::powr(metal::abs(2.0F * metal::fract(place) - 1.0F), fullness); };
    const Dual<2> bead_profile = mix(mean, seen > 0.0F ? swept(section, level) : Dual<2>(), seen);
    const auto restart_profile = [&] {
        const float shift = stagger * unit_draws(pcg(uint3(key, 3U, 0U))).x;
        const Dual<2> through = plane_axis(at, float2(1.0F, 0.0F)) / run + shift;
        const auto feed = [&](const float phase) {
            const float after = run * metal::fract(phase);
            const float approach = run - after;
            const float opening = metal::min(0.5F * run, splice);
            return metal::smoothstep(0.0F, opening, after) * metal::smoothstep(0.0F, metal::min(opening, height), approach);
        };
        const float visible = noise_visibility(metal::length(through.slope)) * seen;
        const float average = 1.0F - (metal::min(splice, 0.5F * run) + metal::min3(splice, 0.5F * run, height)) / (2.0F * run);
        return mix(Dual<2>(average), swept(feed, through), visible);
    };
    const Dual<2> feed_fraction = run * splice > 0.0F ? restart_profile() : Dual<2>(1.0F);
    const Dual<2> strayed = stray * seen > 0.0F ? undulation(at, reach, branch(key, 1U)) * (stray * seen) : Dual<2>();
    const Dual<2> nozzle_marks = tear * grain > 0.0F ? ruggedness(at, float3(stretch * grain, grain, grain), persistence, branch(seed, 2U)) * tear : Dual<2>();
    const Surface_state skin = substrate >> paste;
    const float shade = lognormal(tone * seen, normal_quantile(unit_draws(pcg(uint3(key, 2U, 0U))).x));
    const Dual<2> face = bead_profile * (bulge + strayed) + nozzle_marks;
    return skin.with<&Surface_state::surface, &Surface_state::element>(retoned(skin.surface, shade), key).raised(face * feed_fraction);
}

#endif
