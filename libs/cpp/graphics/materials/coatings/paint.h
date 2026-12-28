#pragma once

#include "films.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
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
    auto over(const Surface_state held, const Surface_location at, const Dual<2> carrier) const -> Surface_state;
#endif
} material_flakes;

typedef struct ROLE(finish, 0.3F) material_paint {
    material_coating primer MEANING("First coat, whose binder grips the ground");
    material_coating color MEANING("Coat that hides it");
    material_flakes flakes MEANING("Flakes floating at the top of the color");
    material_coating clear MEANING("Lacquer over them");
    STAGE
#ifdef __METAL_VERSION__
    auto first_film() const -> material_film { return primer.film.thickness > 0.0F ? primer.film : color.film.thickness > 0.0F ? color.film : clear.film; }

    auto over(const Leveled_substrate under, const Surface_state attacked, const Coating_exposure weather, const float primer_age, const Dual<2> through) const -> Surface_state;
#endif
} material_paint;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIGMENT_FLAKES]

inline auto material_flakes::over(const Surface_state held, const Surface_location at, const Dual<2> carrier) const -> Surface_state {
    struct Flake {
        Dual<2> plane;
        float gauge = 1.0F;
        float cover;
    };

    const auto apply_flakes = [&] {
        const float seen = noise_visibility(at.footprint() / size);
        const auto sample_flake = [&] {
            const uint stream = branch(seed, 1U);
            const auto point = Dual_vector<3, 2>::made([&](const int axis) { return Dual<2>(at.point[axis], float2(at.dx[axis], at.dy[axis])) / size; });
            const auto domain = Place<3, 2, true>{point, metal::float2x2(1.0F), int3(0), 0U, 0U}.branched(seed);
            const auto cells = Cells<>{{}, 1.0F, 0.0F}(domain);
            const auto face = [&](const float3 from, const uint4 words) {
                const float4 lean = normal_quantile(unit_draws(pcg(words)));
                const float gauge = Unevenness<float>{lean.w}(lognormal_deviation(shell_spread));
                const Dual<2> plane(-size * metal::dot(from, tilt * lean.xyz), at.differential(tilt * lean.xyz));
                const float covered = float(unit_draws(words).x < cover);
                return Flake{plane * covered, gauge, covered};
            };
            const Flake own = face(cells.first.from, hashed(cells.first.cell, stream));
            const auto add = [&](const Flake mean, const Voronoi_section::Site site, const Dual<2> area) {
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
        const auto flake = with<&metal_surface_properties::conductor,
            &metal_surface_properties::edge,
            &metal_surface_properties::conductor_weight,
            &metal_surface_properties::roughness,
            &metal_surface_properties::film_weight,
            &metal_surface_properties::film_thickness,
            &metal_surface_properties::film_ior>(
            held.surface, float4(color, 1.0F), edge, 1.0F, roughness, float(shell > 0.0F), thickness, metal::select(held.surface.film_ior, shell_ior, shell > 0.0F));
        const Dual<2> facing = sample.plane * resolved + hidden(sample.plane, resolved.value * (1.0F - resolved.value)) + at.hidden(2.0F * unresolved * tilt * tilt);
        const float inherited = held.glint_density * (1.0F - shown);
        const float added = unresolved / (size * size);
        const float density = inherited + added;
        const float width = metal::sqrt(safe_div(inherited * held.glint_roughness * held.glint_roughness + added * roughness * roughness, density));
        return held.replaced(flake, shown, held.constituent + 1U).with<&Surface_state::height, &Surface_state::glint_density, &Surface_state::glint_roughness>(held.height + facing, density, width);
    };
    return cover * opacity * size * carrier.value > 0.0F ? apply_flakes() : held;
}

inline auto material_flakes::operator()(const Surface_state held) const -> Surface_state { return over(held, held.site, 1.0F); }

// --- [COATING_LAYERS]

inline auto material_paint::over(const Leveled_substrate under, const Surface_state attacked, const Coating_exposure weather, const float primer_age, const Dual<2> through) const -> Surface_state {
    const Surface_state bare = under.substrate;
    const auto fronts = weather.dose > 0.0F ? weather.fronts : color.film.thickness > 0.0F ? color.loss.fronts : clear.loss.fronts;
    const auto follows = [&](const material_coating layer) { return layer.film.thickness <= 0.0F || (layer.loss.dose > 0.0F && layer.loss.fronts.seed == fronts.seed); };
    const bool shared = weather.dose > 0.0F || (follows(primer) && follows(color) && follows(clear));
    const auto coat = [&](const Surface_state below, const material_coating layer, const float above, const float dose, const bool first) {
        const auto exposure = with<&Surface_surroundings::worn>(bare.surroundings, max(bare.surroundings.worn - above, 0.0F));
        const Surface_state ground = below.with<&Surface_state::surroundings>(exposure);
        return layer.film.thickness > 0.0F ? layer.applied(ground, first ? under.smoothed_height : ground.coat, shared ? attacked : ground, ground.wear, {fronts, dose, weather.edge_delay, shared})
                                           : Coating_sample{below, 0.0F, 0.0F, below.site};
    };
    const auto primed = coat(bare, primer, color.film.thickness + clear.film.thickness, primer_age, true);
    const auto pigmented = coat(primed.surface, color, clear.film.thickness, weather.dose, primer.film.thickness <= 0.0F);
    const auto tinted = flakes.over(pigmented.surface, pigmented.stock, pigmented.coverage);
    const auto glazed = coat(tinted, clear, 0.0F, weather.dose, primer.film.thickness + color.film.thickness <= 0.0F);
    const auto reveal = [](const Surface_state top, const Surface_state below, const Dual<2> opened, const Dual<2> deeper) {
        return opened.value > deeper.value ? covered(top, below, (opened - deeper) / (1.0F - deeper)) : top;
    };
    const Dual<2> to_ground = max(through, primed.opened);
    const Dual<2> to_primer = max(to_ground, pigmented.opened);
    const auto dulled = reveal(glazed.surface, tinted, glazed.opened, to_primer);
    const auto chipped = reveal(dulled, primed.surface, to_primer, to_ground);
    return reveal(chipped, bare, to_ground, through).with<&Surface_state::surroundings>(bare.surroundings);
}

inline auto material_paint::operator()(const Surface_state held) const -> Surface_state { return over(leveled(held, first_film()), held, {}, 0.0F, 0.0F); }

#endif
