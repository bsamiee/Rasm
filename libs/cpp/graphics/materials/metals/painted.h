#pragma once

#include "corrosion.h"
#include "graphics/materials/coatings/paint.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/leaks.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.2F) SUBJECT(color) material_painted_metal {
    material_paint paint MEANING("Coats over it. Where their loss starts, paint lifts, breaks after a while, and from then on bares metal that rusts and feeds a run");
    material_corrosion corrosion MEANING("Rust of the metal, its age that of the rust painted over, 0 for clean metal");
    material_leaks leaks MEANING("What water carried down, from old sources and from each place that broke");
    float supply PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rate at which metal rusts under paint that lifted and stayed closed, over that of bare metal") USUAL(0.05F, 0.6F);
    uint32_t reserved;
    STAGE
} material_painted_metal;

#ifdef __METAL_VERSION__

#include "graphics/materials/coatings/films.h"
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/shading/numerics/dual.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_painted_metal::operator()(const Surface_state held) const -> Surface_state {
    const auto ground = [&](const Surface_state at) { return corrosion(at); };
    const Surface_state bare = ground(held);
    const Local_air air = corrosion.air(held);
    const bool layered = paint.coats.count > 0U;
    const float years = layered ? paint.loss.age * metal::powr(paint.undercoat, float(paint.coats.count)) : paint.loss.age;
    const Layer_loss gone = with<&material_detachment::age>(paint.loss, years).lost(bare);
    const auto painted = [&]() __attribute__((always_inline)) {
        const Dual<2> swollen = corrosion.swelling(with<&Local_air::first_year>(air, air.first_year * supply), gone.standing) * gone.loosened;
        return paint.over(bare, laid_over(held, paint.coats.first[0].film, bare, ground), gone).raised(swollen);
    };
    const Surface_state sealed = layered && gone.share.value < 1.0F ? painted() : bare;
    const auto broken = [&] {
        const float open = metal::isfinite(gone.since) ? gone.since : 0.0F;
        const Dual<2> exposure = corrosion.age + open + (gone.standing - open) * supply;
        return covered(sealed, corrosion.over(held, {.age = exposure, .covered = 1.0F}), gone.share);
    };
    const Surface_state coated = gone.share.value > 0.0F ? broken() : sealed;
    const float oldest = metal::max(years - paint.loss.holding, 0.0F);
    const Dual<2> halo = gone.beside(corrosion.system.bleed) * (1.0F - gone.share) * corrosion.spilled(air, oldest);
    return leaks.over(corrosion.stained(coated, halo), bare, paint.loss.fronts, corrosion.climate.rain > 0.0F ? oldest : 0.0F);
}

#endif
