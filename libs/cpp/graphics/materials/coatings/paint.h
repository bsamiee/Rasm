#pragma once

#include "films.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_paint {
    material_coating_rows coats MEANING("Coats from the ground outward, as primer, color and varnish or one limewash over another, each with its own recipe, tool, age and loss");
    material_detachment loss MEANING("Failure of the whole paint from what it lies on, each coat drawing back from the one beneath");
    float undercoat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that time each coat under the top one has been open, 0 where the top one alone lets go") USUAL(0.7F, 1.0F);
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto over(const Surface_state bare, const Film_laying laying, const Layer_loss through = {}) const -> Surface_state;
#endif
    STAGE
} material_paint;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_paint::over(const Surface_state bare, const Film_laying laying, const Layer_loss through) const -> Surface_state {
    struct Painted {
        Surface_state sealed MEANING("Ground with every coat so far whole on it");
        Surface_state seen MEANING("What shows where a coat so far let go");
        Dual<2> peeled MEANING("Share that a coat lost by itself");
        Dual<2> failed MEANING("Share lost with the whole paint");
        Dual<2> opened MEANING("Share lost in all");
    };

    const Steps<field_rows_limit> laid(coats.count);
    const auto years_open = [&](const uint beneath) { return beneath > 0U ? loss.age * metal::powr(undercoat, float(beneath)) : loss.age; };
    const auto covering = [&](const uint index) { return fold(laid, 0.0F, [&](const uint next, const float held) { return next > index ? held + coats.first[next].film.total() : held; }); };
    const auto torn_at = [&](const uint beneath) {
        const float years = years_open(beneath);
        const float behind = loss.fronts.sites.speed * metal::max(years - years_open(laid.count), 0.0F);
        const Dual<2> receded = behind > 0.0F && metal::isfinite(through.inside.value) ? max(through.share, shape_coverage(through.inside - behind)) : through.share;
        const Layer_loss edge = with<&Layer_loss::share, &Layer_loss::inside>(through, receded, through.inside - behind);
        const auto failing = [&] {
            const Layer_loss own = with<&material_detachment::age>(loss, years).lost(bare);
            return with<&Layer_loss::share>(own.joined(edge), max(own.share, edge.share));
        };
        return metal::max(years, loss.share) > 0.0F ? failing() : edge;
    };
    const auto coated = [&](const uint index, const Painted below) -> Painted {
        const material_coating coat = coats.first[index];
        const auto applied = [&]() -> Painted {
            const Layer_loss torn = torn_at(laid.count - 1U - index);
            const Film_laying flowed =
                index > 0U ? laid_over(below.sealed.with<&Surface_state::surroundings>(with<&Surface_surroundings::spanned>(below.sealed.surroundings, 0.0F)), coat.film) : laying;
            const Film_laying here = with<&Film_laying::worn>(flowed, max(laying.worn - covering(index), 0.0F));
            const Coating_sample laid_coat = coat.applied(
                below.sealed,
                here,
                [&](const Surface_state, const Dual<2> thickness) { return coat.pigments.mixture(coat.film.ior, thickness); },
                [](const Surface_state painted, const Dual<2>) { return painted; },
                torn);
            const Dual<2> peeled = 1.0F - (1.0F - below.peeled) * (1.0F - laid_coat.opened);
            const Dual<2> failed = max(below.failed, torn.share);
            const Dual<2> opened = 1.0F - (1.0F - peeled) * (1.0F - failed);
            const Dual<2> bared = opened - below.opened;
            const Surface_state seen = bared.value > 0.0F ? covered(below.seen, laid_coat.bared, saturate(bared / (opened - through.share))) : below.seen;
            return {laid_coat.sealed, seen, peeled, failed, opened};
        };
        return coat.film.thickness > 0.0F ? applied() : below;
    };
    const Painted all = fold(laid, Painted{bare, bare, 0.0F, through.share, through.share}, coated);
    return all.opened.value > through.share.value ? covered(all.seen, all.sealed, saturate((1.0F - all.opened) / (1.0F - through.share))) : all.sealed;
}

inline auto material_paint::operator()(const Surface_state held) const -> Surface_state { return coats.count > 0U ? over(held, laid_over(held, coats.first[0].film)) : held; }

#endif
