#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) material_flakes {
    packed_float3 color REFLECTANCE("Reflectance of a flake facing the light, linear Rec.709");
    packed_float3 edge REFLECTANCE("Reflectance of a flake seen at 82 degrees, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a flake stops, the rest reaching what lies below");
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Width of a flake") USUAL(0.00001F, 0.0003F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the area flakes hide");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a flake's slope from the face") USUAL(0.03F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face of one flake");
    float shell PARAMETER(parameter_unit_micrometer, 0.0F, 3.0F, "Thickness of the clear shell around a pearl, 0 for bare metal") USUAL(0.05F, 0.7F);
    float shell_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that thickness between flakes over the mean");
    float shell_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of the shell");
    uint32_t seed SEED("Draw of the flakes");
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const Surface_location at, const Dual<2> carrier) const -> Surface_state;
#endif
} material_flakes;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_flakes::over(const Surface_state held, const Surface_location at, const Dual<2> carrier) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        struct Flake {
            Dual<2> plane;
            float gauge = 1.0F;
            float cover;
        };

        const auto apply_flakes = [&]() __attribute__((always_inline)) {
            const float seen = frequency_clamp(at.footprint() / size);
            const auto sample_flake = [&] {
                const uint stream = branch(seed, 1U);
                const auto point = (at * float3(1.0F / size)).coordinates();
                const auto domain = Place<3, 2, true>{point, metal::float2x2(1.0F), int3(0), 0U, 0U}.branched(seed);
                const auto cells = Cells<>{{}, 1.0F, 0.0F}(domain);
                const auto face = [&](const float3 from, const uint4 words) {
                    const float4 lean = normal_quantile(unit_draws(pcg(words)));
                    const float gauge = lognormal(lognormal_deviation(shell_spread), lean.w);
                    const Dual<2> plane(-size * metal::dot(from, tilt * lean.xyz), at.differential(tilt * lean.xyz));
                    const float covered = float(unit_draws(words).x < cover);
                    return Flake{plane * covered, gauge, covered};
                };
                const Flake own = face(cells.first.from, hashed(cells.first.cell, stream));
                const auto add = [&](const Flake mean, const Voronoi_section::Site& site, const Dual<2> area) {
                    const Flake adjacent = face(site.from, cell_words(site.draw));
                    return Flake{mean.plane + area * (adjacent.plane - own.plane), mean.gauge + area.value * (adjacent.gauge - own.gauge), mean.cover + area.value * (adjacent.cover - own.cover)};
                };
                const auto finish = [&](const Flake mean, const Dual<2> scale) {
                    const Dual<2> area = squared(scale);
                    return Flake{area * mean.plane, metal::mix(1.0F, mean.gauge, area.value), metal::mix(cover, metal::saturate(mean.cover), area.value)};
                };
                return seen > 0.0F ? integrate_cells(cells, stream, own, add, finish) : own;
            };
            const Flake sample = seen > 0.0F || shell * shell_spread > 0.0F ? sample_flake() : Flake{};
            const Dual<2> resolved = carrier * (opacity * seen);
            const float unresolved = opacity * carrier.value * (1.0F - seen) * cover;
            const float shown = resolved.value * sample.cover + unresolved;
            const float thickness = shell * sample.gauge;
            const auto flake = with<&shading_surface_properties::conductor,
                &shading_surface_properties::edge,
                &shading_surface_properties::conductor_weight,
                &shading_surface_properties::roughness,
                &shading_surface_properties::film_weight,
                &shading_surface_properties::film_thickness,
                &shading_surface_properties::film_ior>(
                held.surface, float4(color, 1.0F), edge, 1.0F, roughness, float(shell > 0.0F), thickness, metal::select(held.surface.film_ior, shell_ior, shell > 0.0F));
            const Dual<2> facing = sample.plane * resolved + hidden(sample.plane, resolved.value * (1.0F - resolved.value)) + at.hidden(2.0F * unresolved * tilt * tilt);
            const auto flashing = held.flakes.mixed(shading::Flakes::of(safe_div(unresolved, shown * size * size), roughness), shown);
            return held.replaced(flake, shown, held.constituent + 1U).with<&Surface_state::height, &Surface_state::flakes>(held.height + facing, flashing);
        };
        return cover * opacity * size * carrier.value > 0.0F ? apply_flakes() : held;
    });
}

#endif
