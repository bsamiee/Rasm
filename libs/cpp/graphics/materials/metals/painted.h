#pragma once

#include "alloys.h"
#include "corrosion.h"
#include "graphics/materials/coatings/paint.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/materials/weathering/leaks.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.2F) material_painted_metal {
    material_metal metal;
    material_paint paint MEANING("Coats over it, sound where no front arrived");
    material_corrosion corrosion MEANING("Corrosion of the ground before painting and at places opened by a later failure");
    material_leaks leaks MEANING("Material deposited by water from old sources and from newly opened coating failures");
    material_fronts failure MEANING("Points and cuts where the coats fail, exposing primer and metal and feeding runoff as they grow, the dose being years");
    float age PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time since painting. Zero leaves the prior finish and defects specified in the coats");
    float primer PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that age the primer has been failing for") USUAL(0.7F, 1.0F);
    float bare PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that age the metal has been corroding for") USUAL(0.5F, 1.0F);
    float edge_delay PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Exposure before a cut edge or fixing starts to lift the coating, 0 for sealed edges");
    STAGE
} material_painted_metal;

#ifdef __METAL_VERSION__

#include "graphics/materials/coatings/films.h"
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/shading/numerics/dual.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_painted_metal::operator()(const Surface_state substrate) const -> Surface_state {
    const float elapsed = failure.active() || metal::min(failure.sites.speed, edge_delay) > 0.0F ? age : 0.0F;
    const float primer_age = paint.coats.count > 1U ? elapsed * primer : elapsed;
    const float bare_metal_age = metal::min(primer_age, elapsed * bare);
    const Surface_state bare_surface = substrate >> metal;
    const Front opened = bare_metal_age > 0.0F ? failure(bare_surface, bare_metal_age, edge_delay) : Front{};
    const auto intact = [&]() __attribute__((always_inline)) {
        const auto ground = [&](const Surface_state at) { return corrosion(at >> metal); };
        const Surface_state corroded = corrosion(bare_surface);
        const auto failing = with<&material_detachment::fronts, &material_detachment::age, &material_detachment::border_delay>(paint.loss, failure, elapsed, edge_delay);
        const auto coats = with<&material_paint::loss, &material_paint::undercoat>(paint, failing, primer);
        return coats.over(corroded, laid_over(substrate, paint.coats.first[0].film, corroded, ground), {.share = opened.covered, .inside = -opened.depth});
    };
    const Surface_state sealed = opened.covered.value < 1.0F ? (paint.coats.count > 0U ? intact() : corrosion(bare_surface)) : bare_surface;
    const auto weathered = [&] {
        const Surface_state exposed = corrosion.over(bare_surface, {.age = corrosion.age + max(opened.age, 0.0F), .covered = 1.0F});
        return covered(sealed, exposed, opened.covered);
    };
    const Surface_state coated = opened.covered.value > 0.0F ? weathered() : sealed;
    const float reach = saturating_growth(max(opened.depth + opened.radius, 0.0F), corrosion.system.bleed).value;
    const Dual<2> halo = opened.beyond(reach) * (1.0F - opened.covered) * corrosion.spilled(corrosion.air(bare_surface), bare_metal_age);
    return leaks.over(corrosion.stained(coated, halo), bare_surface, failure, bare_metal_age);
}

#endif
