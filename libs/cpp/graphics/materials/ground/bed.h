#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_stones {
    material_aggregate aggregate;
    material_exposure exposure MEANING("Depth of open gaps down to what holds or bears the stones, and which fell out of it");
    material_roughness face MEANING("Relief of a stone's own broken or worn face");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a stone's face, low where tires or water polished it") USUAL(0.35F, 0.9F);
    float dip PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Lean of flat stones against the water that laid them, each resting on the next one downstream") USUAL(0.0F, 0.67F);
    float current PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way that water ran");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Median thickness of the bitumen or resin over a stone, which weather and wheels take from its highest faces first, 0 for loose stones")
        USUAL(0.000006F, 0.0001F);
    float adhesion PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that thickness between stones") USUAL(0.2F, 1.0F);
    float stripping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stones it never held to") USUAL(0.0F, 0.05F);
#ifdef __METAL_VERSION__
    auto settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold) const -> Surface_state;
#endif
} material_stones;

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_bed {
    material_matrix fines MEANING("Sand, silt and clay, or the mastic of asphalt, its skin the film of binder that is black until weather and wheels take it");
    material_roughness swell MEANING("Rise and fall of the ground as it was laid");
    material_stones stones MEANING("Gravel, crumbs or crushed rock in the fines, none for a bed of sand");
    float loose PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of its top that lies loose while dry, which wind and a rake heap into crests and a broom sweeps off") USUAL(0.0F, 0.05F);
    STAGE
} material_bed;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_stones::settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float translucent = 3.0e-6F;
        const Surface_state& held = bed.state;
        const auto laid = [&]() __attribute__((always_inline)) {
            const float worn = metal::max(held.surroundings.worn.value, 0.0F);
            const auto finished = [&](const Particle_mineral& mineral, const Aggregate_sample& found) __attribute__((always_inline)) {
                const shading_surface_properties fresh = mineral.surface;
                const float spread = metal::length(float2(fresh.roughness * fresh.roughness, roughness * roughness));
                const auto dry = with<&shading_surface_properties::roughness, &shading_surface_properties::diffuse_roughness>(fresh, metal::sqrt(metal::saturate(spread)), roughness);
                const bool distinct = found.share.value > 0.0F;
                const float2 draw = unit_draws(found.element, aggregate.packing.seed, 8U).xy;
                const auto remaining = [&] {
                    const float mean = film * metal::exp(0.5F * adhesion * adhesion);
                    const float limit = worn > 0.0F ? metal::log(worn / film) / adhesion : -INFINITY;
                    const float kept = normal_survival(limit);
                    return float2(mean * normal_survival(limit - adhesion), kept);
                };
                const float2 layer = distinct ? float2(film * metal::exp(adhesion * normal_quantile(draw.x)), 1.0F) * float(draw.y >= stripping)
                                              : (film * adhesion > 0.0F ? remaining() : float2(film, 1.0F)) * (1.0F - stripping);
                const float coat = metal::fdim(layer.x, worn * layer.y);
                const float shown = 1.0F + expm1(-safe_div(coat, translucent * layer.y)) * layer.y;
                return with<&Particle_mineral::surface, &Particle_mineral::relief, &Particle_mineral::wear>(
                    mineral, phase_mixed(dry, held.surface, 1.0F - shown), mineral.relief + found.textured(face) + coat, film > 0.0F ? shown : 0.0F);
            };
            const float3 axis = safe_normalize(metal::cross(held.stock.normal(), float3(bearing(current), 0.0F)));
            const metal::float3x3 leaning = dip > 0.0F && metal::any(axis != 0.0F) ? turned(axis, dip) : metal::float3x3(1.0F);
            return aggregate(with<&Particle_bed::state>(bed, held.with<&Surface_state::stock>(leaning * held.stock)), {exposure, depth, hold}, finished);
        };
        return aggregate.packing.volume > 0.0F ? laid() : bed.surface();
    });
}

[[gnu::always_inline]] inline auto material_bed::operator()(const Surface_state held) const -> Surface_state {
    const float dry = 1.0F - fines.moisture;
    const Dual<2> rise = swell(held.stock, branch(fines.seed, 3U));
    const float contrast = swell.active() ? fines.mottle * safe_div(swell.amplitude, swell.amplitude + dry * fines.relief) : 0.0F;
    const auto drained = [&] {
        const float tone = surface_tone(held, swell.wavelength, safe_div(rise.value, swell.amplitude), contrast);
        return with<&material_matrix::mottle>(fines.colored(tinted(float3(fines.body.color), float3(tone))), fines.mottle - contrast);
    };
    const auto ground = contrast > 0.0F ? drained() : fines;
    const Particle_bed spread = ground.formed(held, {.diameter = stones.aggregate.packing.grading.diameter(), .standing = dry});
    const Surface_state level = spread.state.with<&Surface_state::constituent>(0U).raised(rise);
    const Surface_state paved = stones.settled(with<&Particle_bed::state>(spread, level), max(stones.exposure.recess - max(held.surroundings.worn, 0.0F), 0.0F), stones.exposure.hold);
    return paved.with<&Surface_state::stock, &Surface_state::surroundings>(held.stock, paved.surroundings.settled(loose * dry, spread.host));
}

#endif
