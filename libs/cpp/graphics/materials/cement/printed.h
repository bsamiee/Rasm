#pragma once

#include "formwork.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/ground/bed.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/ridges.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_printed_wall {
    material_matrix paste MEANING("Concrete, clay or lime the nozzle lays, its skin the fines the nozzle drew over the bead");
    material_stones stones MEANING("Stone in the mix, which the skin of a bead hides until weather or a grind takes it, their recess what was washed from between them");
    material_lifts beads MEANING("Beads laid one on the other, their seam the depth a bead stands back where it was laid on one already stiff");
    float waits PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the beads laid so") USUAL(0.0F, 0.2F);
    float bulge PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance the middle of a bead stands before the seam to its neighbor") USUAL(0.001F, 0.02F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of its section: 1 a ridge, 2 round, more flatter as a side blade leaves it") USUAL(2.0F, 5.0F);
    float sag PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Fall of a bead's belly toward the bead below, over half its height, as it carries the ones above") USUAL(0.0F, 0.4F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of how far a bead stands out along its length") USUAL(0.0F, 0.003F);
    float pulse PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of bead laid in one beat of the pump, 0 for a steady flow") USUAL(0.02F, 0.15F);
    float surge PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Swell of the bead over that beat") USUAL(0.0F, 0.001F);
    float weave PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance the path swings in and out of the wall, 0 for a straight one") USUAL(0.0F, 0.04F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of one swing along the wall") USUAL(0.03F, 0.4F);
    float shift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a swing by which each bead leads the one below, 0.5 knitting them");
    float run PARAMETER(parameter_unit_meter, 0.0F, 30.0F, "Length the nozzle travels before stopping, 0 for an uninterrupted bead");
    float splice PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of the restart before the nozzle feeds a full bead");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the travel distance by which restarts are shifted from bead to bead");
    material_roughness drag MEANING("Skin as the nozzle dragged it, long along the bead");
    uint32_t seed SEED("Draw of the print");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 3>;
#endif
    STAGE
} material_printed_wall;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_printed_wall::spacings() const -> metal::array<Pattern_steps, 3> {
    const auto along = [](const float span) { return Pattern_steps{float2(span, 0.0F), float2(0.0F), 0.0F}; };
    return {{along(surge > 0.0F ? pulse : 0.0F), along(weave > 0.0F ? wavelength : 0.0F), along(splice > 0.0F ? run : 0.0F)}};
}

inline auto material_printed_wall::operator()(const Surface_state substrate) const -> Surface_state {
    const Surface_location at = substrate.site;
    const Dual<2> travel = plane_axis(at, float2(1.0F, 0.0F));
    const auto closed = [&](const float span) { return Lattice_repeat::fitted(substrate.period, float2(span, beads.height)); };
    const material_lifts courses = with<&material_lifts::height>(beads, closed(0.0F).pitch.y);
    const Lift bead = courses.laid(at, substrate.period);
    const uint key = branch(seed, bead.key);
    const float4 draw = unit_draws(key);
    const Dual<2> seen = bead.visibility(at);
    const Dual<2> place = bead.fraction();
    const Dual<2> mean = Dual<2>(fullness / (fullness + 1.0F)) + hidden(place, 4.0F * fullness * fullness / metal::max(2.0F * fullness - 1.0F, 0.5F), seen.value);
    const auto section = [&](const Dual<2> height) {
        const Dual<2> across = 2.0F * saturate(height) - 1.0F;
        return 1.0F - powr(abs(across + sag * (1.0F - squared(across))), fullness);
    };
    const Dual<2> profile = mix(mean, seen.value > 0.0F ? swept(section, place) : Dual<2>(), seen);
    const auto beat = [&](const float span, const float phase) {
        const Dual<2> turns = travel * (1.0F / span) + phase;
        return cospi(2.0F * turns) * frequency_clamp(length(gradient(turns.without_unresolved_variance())));
    };
    const auto restarted = [&] {
        const float length = closed(run).pitch.x;
        const float lead = metal::min(0.5F * length, splice);
        const float tail = metal::min(lead, courses.height);
        const Dual<2> through = travel / length + stagger * draw.x;
        const auto fed = [&](const Dual<2> phase) {
            const Dual<2> after = length * (phase - metal::floor(phase.value));
            return smoothstep(0.0F, lead, after) * smoothstep(0.0F, tail, length - after);
        };
        return mix(Dual<2>(1.0F - 0.5F * (lead + tail) / length), swept(fed, through), frequency_clamp(metal::length(through.slope)) * seen);
    };
    const Dual<2> feed = run * splice > 0.0F ? restarted() : Dual<2>(1.0F);
    const Dual<2> strayed = stray * seen.value > 0.0F ? undulation(at, courses.reach, branch(key, 1U)) * stray : Dual<2>();
    const Dual<2> pumped = pulse * surge > 0.0F ? beat(closed(pulse).pitch.x, draw.y) * surge : Dual<2>();
    const auto swinging = [&] {
        const Lattice_repeat swing = closed(wavelength);
        const float led = swing.count.y > 0.0F ? metal::rint(shift * swing.count.y) / swing.count.y : shift;
        return beat(swing.pitch.x, float(bead.course) * -led) * weave;
    };
    const Dual<2> swung = wavelength * weave > 0.0F ? swinging() : Dual<2>();
    const Dual<2> back = draw.z < waits ? exp(-max(bead.above, 0.0F) * safe_div(2.0F, courses.seam)) * courses.seam * seen : Dual<2>();
    const bool stony = stones.aggregate.packing.volume > 0.0F;
    const Particle_bed laid = paste.formed(substrate, {.diameter = stony ? stones.aggregate.packing.grading.diameter() : 0.0F, .lost = stones.exposure.recess});
    const Surface_state body = stony ? stones.settled(laid, stones.exposure.recess * (1.0F - laid.covered), stones.exposure.hold) : laid.surface();
    const Surface_state skin = body >> with<&material_lifts::seam>(courses, 0.0F);
    const Dual<2> relief = (profile * (bulge + (strayed + pumped) * seen) + drag(at, branch(seed, 2U))) * feed + swung * seen - back;
    return skin.with<&Surface_state::element>(key).raised(relief);
}

#endif
