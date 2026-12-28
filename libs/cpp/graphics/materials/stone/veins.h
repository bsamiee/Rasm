#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/flow.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_vein_generations = 6, material_rock_motions = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_vein {
    material_fractures fractures;
    material_grain grain MEANING("Crystals of its filling, long ones standing across the set, of size 0 where they are too fine to tell apart");
    uint32_t after PARAMETER(parameter_unit_one, 0, material_rock_motions, "Motions of the rock that were over when it opened, the later ones carrying it along");
} material_vein;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/layering.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"

struct Overlay {
    float3 color = 0.0F;
    float3 path = 0.0F;
    float transmittance = 1.0F;
    float scattered = 0.0F;
    float conducting = 0.0F;
    float index = 0.0F;
    float gloss = 0.0F;
    Dual<2> exposed = 1.0F;
    Dual<2> rise;
    Dual<2> hardness;
    Dual<2> unstated;
    float3 kept = 1.0F;
    float foremost = 0.0F;
    Dual<2> edge = -FLT_MAX;
    float breadth = INFINITY;

    auto over(const material_constituent below, const Dual<2> share, const Dual<2> relief, const float opacity = 1.0F, const Dual<2> border = -FLT_MAX, const float grain = INFINITY) const -> Overlay {
        const Dual<2> area = saturate(share);
        const float absorbed = area.value * opacity;
        const float colored = transmittance * absorbed;
        const float turned = colored * below.scattering;
        const Dual<2> glossed = exposed * area;
        const float squared = below.roughness * below.roughness;
        const bool nearest = glossed.value > foremost;
        return {
            .color = color + colored * float3(below.color) * kept,
            .path = path + turned * float3(below.free_path),
            .transmittance = transmittance * (1.0F - absorbed),
            .scattered = scattered + turned,
            .conducting = conducting + colored * below.metalness,
            .index = index + glossed.value * below.ior,
            .gloss = gloss + glossed.value * squared * squared,
            .exposed = exposed * (1.0F - area),
            .rise = rise + glossed * relief,
            .hardness = hardness + glossed * below.hardness,
            .unstated = below.hardness > 0.0F ? unstated : unstated + glossed,
            .kept = kept,
            .foremost = metal::max(foremost, glossed.value),
            .edge = nearest ? border : edge,
            .breadth = nearest ? grain : breadth
        };
    }

    auto open() const -> bool { return transmittance > least_share; }

    auto constituent() const -> material_constituent {
        const float hidden = 1.0F - transmittance;
        const float covered = 1.0F - exposed.value;
        const float stated = covered - unstated.value;
        return {
            .color = color / hidden,
            .free_path = safe_div(path, float3(scattered)),
            .scattering = scattered / hidden,
            .roughness = metal::sqrt(metal::sqrt(gloss / covered)),
            .ior = index / covered,
            .metalness = conducting / hidden,
            .relief = 0.0F,
            .hardness = stated > 0.5F * covered ? hardness.value / stated : 0.0F
        };
    }

    auto laid(const Surface_state held, const uint kind) const -> Surface_state {
        return held
            .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::hardness, &Surface_state::constituent_edge, &Surface_state::constituent_breadth>(
                constituent().surface(held.surface), kind, hardness + unstated * held.hardness, edge, breadth)
            .raised(rise);
    }
};

struct Rock_place {
    Surface_location stock MEANING("Place in the rock before anything younger moved it");
    Dual<2> strain;
    uint element MEANING("Fragment, or the slab or stone it was cut into");
    Overlay above MEANING("What the younger veins already show");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto veined(const material_flow (&motions)[material_rock_motions], const material_vein (&veins)[material_vein_generations], const Surface_state& sawn) -> Rock_place {
    constexpr uint spar = 40U;

    struct Descent {
        Rock_place place;
        uint motions;
    };

    const auto moves = [&](const uint motion) { return motions[motion].shear.spacing > 0.0F || motions[motion].folds[0].octaves + motions[motion].folds[1].octaves > 0U; };
    const auto restored = [&](const Descent& at, const uint after) {
        return fold(Steps<material_rock_motions>(metal::subsat(at.motions, after)), at, [&](const uint, const Descent& later) {
            const uint motion = later.motions - 1U;
            const auto unmoved = [&] {
                const Flowed before = motions[motion].undone(later.place.stock);
                return with<&Rock_place::stock, &Rock_place::strain>(later.place, before.stock, later.place.strain + before.strain);
            };
            return Descent{moves(motion) ? unmoved() : later.place, motion};
        });
    };
    const Descent oldest = fold(
        Steps<material_vein_generations>(),
        Descent{{sawn.stock, sawn.strain.field(), sawn.element, Overlay{}}, material_rock_motions},
        [&](const uint age, const Descent& younger) {
            const auto& vein = veins[uint(material_vein_generations) - 1U - age];
            const auto& set = vein.fractures;
            const auto crossed = [&] {
                const Descent at = restored(younger, vein.after);
                const Surface_location stock = at.place.stock;
                const Fractured found = fractures(set, stock);
                const Filled laid = filled(set, found);
                const Overlay bordered = at.place.above.over(laid.residue, laid.margin, laid.residue.relief);
                const auto sparry = [&] {
                    const auto axes = set.network.attitude();
                    const Grain_sample lump = vein.grain(Strata_point::framed(metal::float3x3(axes[1], axes[0], axes[2]), stock), branch(set.network.seed, spar));
                    return bordered.over(grained(vein.grain, lump, laid.body), laid.share, laid.body.relief + lump.relief(), laid.opacity, lump.edge, vein.grain.size);
                };
                const Overlay above = vein.grain.size > 0.0F && laid.share.value > 0.0F ? sparry() : bordered.over(laid.body, laid.share, laid.body.relief, laid.opacity);
                return Descent{{found.stock, at.place.strain, set.network.divides() ? found.piece : at.place.element, with<&Overlay::kept>(above, above.kept * laid.kept)}, at.motions};
            };
            return set.network.active() ? crossed() : younger;
        },
        [](const Descent& at) { return at.place.above.open(); });
    return oldest.place.above.open() ? restored(oldest, 0U).place : oldest.place;
}

#endif
