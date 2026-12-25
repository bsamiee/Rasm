#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "films.h"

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
} material_flakes;

typedef struct ROLE(finish, 0.3F) material_paint {
    material_coating primer MEANING("First coat, whose binder grips the ground");
    material_coating color MEANING("Coat that hides it");
    material_flakes flakes MEANING("Flakes floating at the top of the color");
    material_coating clear MEANING("Lacquer over them");
    STAGE
#ifdef __METAL_VERSION__
    template <typename Ground>
    auto over(const struct Surface_state held, const struct Surface_state bare, const Ground ground, const struct Surface_state attacked) const -> struct Surface_state;
#endif
} material_paint;

#ifdef __METAL_VERSION__

#include "../../shading/cells.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_flakes::operator()(const Surface_state held) const -> Surface_state {
    struct Flake {
        float share;
        float2 slope;
        float shell;
        float hidden_slope;
        float density;
    };

    const float pixel = metal::max(metal::length(held.site.dx), metal::length(held.site.dy));
    const auto alone = [&] {
        const auto nearest = Cells<>{{}, 1.0F, 0.0F}(placed(held.site.point.xy / size).branched(seed)).first;
        const float4 lean = normal_quantile(unit_draws(nearest.cell, branch(seed, 2U)));
        return Flake{float(unit_draws(nearest.cell, branch(seed, 1U)).x < cover), tilt * lean.xy, metal::max(1.0F + shell_spread * lean.w, 0.0F), 0.0F, 0.0F};
    };
    const auto scattered = [&] {
        const Flake seen = pixel > size ? Flake{cover, float2(0.0F), 1.0F, tilt * tilt, cover / (size * size)} : alone();
        const auto flake = with<&metal_surface_properties::conductor,
            &metal_surface_properties::edge,
            &metal_surface_properties::conductor_weight,
            &metal_surface_properties::roughness,
            &metal_surface_properties::film_weight,
            &metal_surface_properties::film_thickness,
            &metal_surface_properties::film_ior>(
            held.surface, float4(color, 1.0F), edge, 1.0F, roughness, float(shell > 0.0F), shell * seen.shell, metal::select(held.surface.film_ior, shell_ior, shell > 0.0F));
        const float shown = seen.share * opacity;
        const Dual<2> facing(0.0F,
            shown * float2(metal::dot(held.site.dx.xy, seen.slope), metal::dot(held.site.dy.xy, seen.slope)),
            metal::float2x2(0.0F),
            0.0F,
            shown * seen.hidden_slope * (metal::length_squared(held.site.dx) + metal::length_squared(held.site.dy)));
        return held.replaced(flake, shown, held.constituent + 1U)
            .with<&Surface_state::height, &Surface_state::glint_density, &Surface_state::glint_roughness>(held.height + facing, metal::mix(held.glint_density, seen.density, seen.share), roughness);
    };
    return cover > 0.0F ? scattered() : held;
}

template <typename Ground>
inline auto material_paint::over(const Surface_state held, const Surface_state bare, const Ground ground, const Surface_state attacked) const -> Surface_state {
    const auto widest = [](const material_film film) { return film.thickness > 0.0F ? film.leveling : 0.0F; };
    const Leveled_ground under = leveled(held, metal::max3(widest(primer.film), widest(color.film), widest(clear.film)), bare, ground);
    const auto coated = [&](const Surface_state below, const material_coating coat, const float laid) {
        return coat.film.thickness > 0.0F ? coat.over(below, mix(below.coat, under.broad + laid, under.share(coat.film.leveling)), attacked) : below;
    };
    return coated(coated(coated(under.bare, primer, 0.0F), color, primer.film.thickness) >> flakes, clear, primer.film.thickness + color.film.thickness);
}

inline auto material_paint::operator()(const Surface_state held) const -> Surface_state { return held >> primer >> color >> flakes >> clear; }

#endif
