#pragma once

#include "data/parameters/parameter.h"
#include "formwork.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_printed_wall {
    material_mix paste MEANING("Concrete, clay or lime with its sand and stone, its skin the fines the nozzle drew over them, which hide the stone until weather or a grind takes them");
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
    auto spacings() const -> metal::array<shading_pattern_steps, 3>;
#endif
    STAGE
} material_printed_wall;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_printed_wall::spacings() const -> metal::array<shading_pattern_steps, 3> {
    const auto along = [](const float span) { return shading_pattern_steps{float2(span, 0.0F), float2(0.0F), 0.0F}; };
    return {{along(surge > 0.0F ? pulse : 0.0F), along(weave > 0.0F ? wavelength : 0.0F), along(splice > 0.0F ? run : 0.0F)}};
}

[[gnu::always_inline]] inline auto material_printed_wall::operator()(const Surface_state substrate) const -> Surface_state {
    const Surface_state body = substrate >> paste;
    const auto printed = [&]() __attribute__((always_inline)) {
        const Surface_location at = substrate.site;
        const Pattern_period period = substrate.period;
        const Dual<2> travel = plane_axis(at, float2(1.0F, 0.0F));
        const auto closed = [&](const float span) { return Lattice_repeat::fitted(period, float2(span, beads.height)); };
        const material_lifts courses = with<&material_lifts::height>(beads, closed(0.0F).pitch.y);
        const Lift bead = courses.laid(at, period);
        const uint key = branch(seed, bead.key);
        const float4 draw = unit_draws(key);
        const Dual<2> seen = bead.visibility(at);
        const Dual<2> place = bead.fraction();
        const Dual<2> mean = Dual<2>(fullness / (fullness + 1.0F)) + unresolved_slopes(place, 4.0F * fullness * fullness / metal::max(2.0F * fullness - 1.0F, 0.5F), seen.value);
        const Dual<2> across = 2.0F * place - 1.0F;
        const Dual<2> profile = mix(mean, seen.value > 0.0F ? crowned(fullness)(across + sag * (1.0F - squared(across))) : Dual<2>(), seen);
        const auto beat = [&](const float span, const float phase) __attribute__((always_inline)) {
            const Dual<2> turns = travel * (1.0F / span) + phase;
            return cospi(2.0F * turns) * frequency_clamp(length(gradient(turns.without_unresolved_variance())));
        };
        const auto restarted = [&] {
            const float length = closed(run).pitch.x;
            const float2 ends(metal::min(0.5F, splice / length), metal::min3(0.5F, splice / length, courses.height / length));
            const Dual<2> through = travel / length + stagger * draw.x;
            const float risen = metal::max(bulge / length, 0x1p-10F);
            const float2 radius = ends * ends / risen;
            const auto corners = [=](const uint index) {
                return index == 0U ? field_section_corner{} : index == 1U ? field_section_corner{ends.x, risen, radius.x} : field_section_corner{1.0F - ends.y, risen, radius.y};
            };
            return mix(Dual<2>(1.0F - 0.5F * (ends.x + ends.y)), drawn_section(corners, 3U)(through, 1.0F) / risen, seen);
        };
        const Dual<2> feed = run * splice > 0.0F ? restarted() : Dual<2>(1.0F);
        const Dual<2> strayed = stray * seen.value > 0.0F ? undulation(at, courses.reach, branch(key, 1U)) * stray : Dual<2>();
        const Dual<2> pumped = pulse * surge > 0.0F ? beat(closed(pulse).pitch.x, draw.y) * surge : Dual<2>();
        const auto swinging = [&]() __attribute__((always_inline)) {
            const Lattice_repeat swing = closed(wavelength);
            const float led = swing.count.y > 0.0F ? metal::rint(shift * swing.count.y) / swing.count.y : shift;
            return beat(swing.pitch.x, float(bead.course) * -led) * weave;
        };
        const Dual<2> swung = wavelength * weave > 0.0F ? swinging() : Dual<2>();
        const Dual<2> back = draw.z < waits ? exp(-max(bead.above, 0.0F) * safe_div(2.0F, courses.seam)) * courses.seam * seen : Dual<2>();
        const Surface_state skin = body >> with<&material_lifts::seam>(courses, 0.0F);
        const Dual<2> relief = (profile * (bulge + (strayed + pumped) * seen) + drag(at, branch(seed, 2U))) * feed + swung * seen - back;
        return skin.with<&Surface_state::element>(key).raised(relief);
    };
    return beads.height > 0.0F ? printed() : body;
}

#endif
