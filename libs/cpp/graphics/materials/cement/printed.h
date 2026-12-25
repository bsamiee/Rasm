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

inline auto material_printed_concrete::operator()(const Surface_state held) const -> Surface_state {
    constexpr float persistence = 0.55F;
    const Surface_location at = held.site;
    const Dual<2> sag = slump > 0.0F ? undulation(at, float3(reach, 8.0F * height, reach), branch(seed, 1U)) * slump : Dual<2>();
    const Dual<2> level = (plane_axis(at, float2(0.0F, 1.0F)) + sag) * (1.0F / height);
    const float bead = metal::floor(level.value);
    const uint key = branch(seed, as_type<uint>(int(bead)));
    const float seen = noise_visibility(metal::length(level.slope));
    const Dual<2> mean = Dual<2>(fullness / (fullness + 1.0F)) + hidden(level, 4.0F * fullness * fullness / metal::max(2.0F * fullness - 1.0F, 0.5F), seen);
    const auto section = [&](const float place) { return 1.0F - metal::powr(metal::abs(2.0F * metal::fract(place) - 1.0F), fullness); };
    const Dual<2> rounded_out = mix(mean, seen > 0.0F ? swept(section, level) : Dual<2>(), seen);
    const Dual<2> strayed = stray * seen > 0.0F ? undulation(at, reach, branch(key, 1U)) * (stray * seen) : Dual<2>();
    const Dual<2> torn = tear * grain > 0.0F ? ruggedness(at, float3(stretch * grain, grain, grain), persistence, branch(seed, 2U)) * tear : Dual<2>();
    const Surface_state skin = held >> paste;
    const float shade = lognormal(tone * seen, normal_quantile(unit_draws(pcg(uint3(key, 2U, 0U))).x));
    return skin.with<&Surface_state::surface, &Surface_state::element>(retoned(skin.surface, shade), key).raised(rounded_out * bulge + strayed + torn);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_printed_concrete material_printed_concrete_walled = {
    .paste = {.cement = {.color = {0.77F, 0.768F, 0.71F}, .roughness = 0.8F, .ior = 1.52F}, .shade = {0.7F, 0.698F, 0.645F}, .shaded = 0.3F, .cloud = 0.6F, .stretch = 0.3F, .contrast = 0.2F, .flour = 0.05F, .grain = 0.0008F, .relief = 0.00005F, .laitance = 0.1F, .seed = 1U},
    .height = 0.018F, .bulge = 0.005F, .fullness = 2.4F, .slump = 0.0012F, .stray = 0.0012F, .reach = 0.18F, .tear = 0.0003F, .grain = 0.004F, .stretch = 8.0F, .tone = 0.03F, .seed = 2U
};
