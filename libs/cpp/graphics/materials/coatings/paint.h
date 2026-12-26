#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "films.h"

#ifdef __METAL_VERSION__
#include "../../shading/cells.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.01F) material_flakes {
    packed_float3 color REFLECTANCE("Reflectance of a flake facing the light, linear Rec.709");
    packed_float3 edge REFLECTANCE("Reflectance of a flake seen at 82 degrees, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a flake stops, the rest reaching the paint below");
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Width of a flake") USUAL(0.00001F, 0.0003F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the area flakes hide");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a flake's slope from the film") USUAL(0.03F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face of one flake");
    float shell PARAMETER(parameter_unit_micrometer, 0.0F, 3.0F, "Thickness of the clear shell around a pearl, 0 for bare metal") USUAL(0.05F, 0.7F);
    float shell_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that thickness between flakes over the mean");
    float shell_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of the shell");
    uint32_t seed MEANING("Draw of the flakes");
    STAGE
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const float carrier) const -> Surface_state;
#endif
} material_flakes;

typedef struct ROLE(finish, 0.3F) material_paint {
    material_coating primer MEANING("First coat, whose binder grips the ground");
    material_coating color MEANING("Coat that hides it");
    material_flakes flakes MEANING("Flakes floating at the top of the color");
    material_coating clear MEANING("Lacquer over them");
    STAGE
#ifdef __METAL_VERSION__
    auto over(const struct Surface_state bare, const struct Surface_state attacked, const Coating_exposure weather, const float primer_age) const -> struct Surface_state;
#endif
} material_paint;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIGMENT_FLAKES]

inline auto material_flakes::over(const Surface_state held, const float carrier) const -> Surface_state {
    const auto apply_flakes = [&] {
        const float seen = noise_visibility(held.site.footprint() / size);
        const auto sample_flake = [&] {
            const auto nearest = Cells<>{{}, 1.0F, 0.0F}(placed(held.site.point.xy / size).branched(seed)).first;
            const float4 lean = normal_quantile(unit_draws(nearest.cell, branch(seed, 2U)));
            return float4(tilt * lean.xy, metal::max(1.0F + shell_spread * lean.w, 0.0F), float(unit_draws(nearest.cell, branch(seed, 1U)).x < cover));
        };
        const float4 mean(0.0F, 0.0F, 1.0F, cover);
        const float4 sample = seen > 0.0F ? metal::mix(mean, sample_flake(), seen) : mean;
        const auto flake = with<&metal_surface_properties::conductor,
            &metal_surface_properties::edge,
            &metal_surface_properties::conductor_weight,
            &metal_surface_properties::roughness,
            &metal_surface_properties::film_weight,
            &metal_surface_properties::film_thickness,
            &metal_surface_properties::film_ior>(
            held.surface, float4(color, 1.0F), edge, 1.0F, roughness, float(shell > 0.0F), shell * sample.z, metal::select(held.surface.film_ior, shell_ior, shell > 0.0F));
        const float shown = sample.w * opacity * carrier;
        const Dual<2> facing = Dual<2>(0.0F, held.site.differential(float3(sample.xy * shown, 0.0F))) + held.site.hidden(2.0F * shown * tilt * tilt, seen);
        const float inherited = held.glint_density * (1.0F - shown);
        const float added = (1.0F - seen) * cover * opacity * carrier / (size * size);
        const float density = inherited + added;
        const float width = metal::sqrt(safe_div(inherited * held.glint_roughness * held.glint_roughness + added * roughness * roughness, density));
        return held.replaced(flake, shown, held.constituent + 1U)
            .with<&Surface_state::height, &Surface_state::glint_density, &Surface_state::glint_roughness>(held.height + facing, density, width);
    };
    return cover * size * carrier > 0.0F ? apply_flakes() : held;
}

inline auto material_flakes::operator()(const Surface_state held) const -> Surface_state { return over(held, 1.0F); }

// --- [COATING_LAYERS]

inline auto material_paint::over(const Surface_state bare, const Surface_state attacked, const Coating_exposure weather, const float primer_age) const -> Surface_state {
    const auto coat = [&](const Surface_state below, const material_coating layer, const float above, const Coating_exposure damage) {
        const auto exposure = with<&Surface_surroundings::worn>(bare.surroundings, max(bare.surroundings.worn - above, 0.0F));
        const Surface_state ground = below.with<&Surface_state::surroundings>(exposure);
        return layer.film.thickness > 0.0F ? layer.applied(ground, damage.dose > 0.0F ? attacked : ground, damage) : Coating_sample{below, 0.0F};
    };
    const auto primed = coat(bare, primer, color.film.thickness + clear.film.thickness, with<&Coating_exposure::dose>(weather, primer_age));
    const auto pigmented = coat(primed.surface, color, clear.film.thickness, weather);
    return coat(flakes.over(pigmented.surface, pigmented.coverage), clear, 0.0F, weather).surface;
}

inline auto material_paint::operator()(const Surface_state held) const -> Surface_state { return over(held, held, {}, 0.0F); }

#endif
