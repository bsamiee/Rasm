#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/flow.h"
#include "../structure/fractures.h"
#include "../structure/grain.h"
#include "../structure/layering.h"
#include "finish.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_vein_generations = 5, material_fleck_kinds = 2, material_fleck_levels = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.3F) material_ground {
    material_layering foliation MEANING("Layers that carry the impurity");
    material_variation grading MEANING("Change of the impurity from layer to layer");
    material_constituent matrix MEANING("Mineral of the body");
    material_constituent impurity MEANING("Mineral dispersed in it");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the impurity");
    float clouding PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between clouds");
    float cloud PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the largest cloud");
    float stretch PARAMETER(parameter_unit_one, 1.0F, 40.0F, "Length of a cloud along the layers over its thickness");
    float veil PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Thickness of the strongest fine mineral veils parallel to the foliation");
    float veiling PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of the impurity within those veils");
    float variety PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between fragments");
    float straining PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Impurity gathered at unit strain over that of the resting rock");
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth under the face from which clouds and flecks still show, 0 for an opaque rock") USUAL(0.0F, 0.008F);
    material_grain grain MEANING("Crystals that interlock where the rock grew anew");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto mineral(const struct Surface_location at, const uint element, const float strain) const -> material_constituent;
    auto crystallized(const material_constituent body, const struct Surface_location at) const -> material_constituent;
#endif
    STAGE
} material_ground;

typedef struct ROLE(finish, 0.3F) material_flecks {
    material_constituent body MEANING("Mineral of a fleck, or the wall of a shell");
    float share PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Share of the rock taken by the balls that hold the flecks");
    float size PARAMETER(parameter_unit_meter, 0.00001F, 0.5F, "Length of the largest fleck");
    float least PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Smallest length over largest within one generation");
    uint32_t levels PARAMETER(parameter_unit_one, 0, material_fleck_levels, "Generations, each half as long as the one before");
    float elongation PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Breadth over length");
    float shell PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the breadth the wall takes, 1 for a solid fleck");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Wander of the outline over the length");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Frayed outline at 0, one that bends in wide sweeps at 1");
    float ductility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Kinks of the outline sharp at 0 and flowing at 1");
    float grading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length over which the edge fades into the rock");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the host color a fleck hides");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto cover(const struct Surface_location at) const -> float;
#endif
    STAGE
} material_flecks;

typedef struct material_vein {
    material_fractures fractures;
    uint32_t carried PARAMETER(parameter_unit_one, 0, 1, "1 for a vein that opened before the rock moved and moved with it");
    material_grain grain MEANING("Crystals of its filling, of size 0 where they are too fine to tell apart");
} material_vein;

typedef struct ROLE(substance, 1.5F) material_veined {
    material_slabs slabs;
    material_flow flow MEANING("Motion of the rock");
    material_ground ground;
    material_flecks flecks[material_fleck_kinds];
    material_vein veins[material_vein_generations];
    material_stone_finish finish;
    STAGE
} material_veined;

#ifdef __METAL_VERSION__

#include "../../shading/strewing.h"

struct Fleck_cover {
    Dual<2> edge;
    float share;
};

struct Overlay {
    float3 color = 0.0F;
    float3 path = 0.0F;
    float transmittance = 1.0F;
    float scattered = 0.0F;
    float conducting = 0.0F;
    float index = 0.0F;
    float gloss = 0.0F;
    float exposed = 1.0F;
    float3 kept = 1.0F;
    Dual<2> rise;

    auto over(const material_constituent below, const float share, const float opacity = 1.0F) const -> Overlay {
        const float area = metal::saturate(share);
        const float absorbed = area * opacity;
        const float colored = transmittance * absorbed;
        const float turned = colored * below.scattering;
        const float glossed = exposed * area;
        const float squared = below.roughness * below.roughness;
        return {
            .color = color + colored * float3(below.color) * kept,
            .path = path + turned * float3(below.free_path),
            .transmittance = transmittance * (1.0F - absorbed),
            .scattered = scattered + turned,
            .conducting = conducting + colored * below.metalness,
            .index = index + glossed * below.ior,
            .gloss = gloss + glossed * squared * squared,
            .exposed = exposed * (1.0F - area),
            .kept = kept,
            .rise = rise
        };
    }

    auto open() const -> bool { return transmittance > least_share; }

    auto constituent() const -> material_constituent {
        const float hidden = 1.0F - transmittance;
        const float covered = 1.0F - exposed;
        return {
            .color = color / hidden,
            .free_path = safe_div(path, float3(scattered)),
            .scattering = scattered / hidden,
            .roughness = metal::sqrt(metal::sqrt(gloss / covered)),
            .ior = index / covered,
            .metalness = conducting / hidden,
            .relief = 0.0F
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HOST_ROCK]

inline auto material_ground::mineral(const Surface_location at, const uint element, const float strain) const -> material_constituent {
    const auto enriched = [&] {
        const Stratigraphy_sample layers = foliation(restored(foliation, at), Layer_grading::of(), Layer_grading::of(grading));
        const metal::float3x3 axes(layers.point.along.slope, layers.point.depth.slope, layers.point.strike.slope);
        const Surface_location flat{layers.point.position(), layers.point.pixel[0] * axes, layers.point.pixel[1] * axes};
        const float3 habit(stretch, 1.0F, stretch);
        const float cloudy = cloud * clouding > 0.0F ? patches<5U>(flat, cloud * habit, branch(seed, 1U))(clouding) : 1.0F;
        const float veiled = veil * veiling > 0.0F ? patches<4U>(flat, veil * habit, branch(seed, 3U))(veiling) : 1.0F;
        const float own = variety > 0.0F ? lognormal(variety, normal_quantile(unit_draws(pcg(uint4(element, seed, 0U, 0U))).x)) : 1.0F;
        const float load = share * layers.grade.x * (1.0F + straining * strain) * cloudy * veiled * own;
        return mingled(matrix, impurity, shading::removed_share(metal::max(load, 0.0F)));
    };
    return share > 0.0F ? enriched() : matrix;
}

inline auto material_ground::crystallized(const material_constituent body, const Surface_location at) const -> material_constituent {
    constexpr uint crystals = 2U;
    return grain.size > 0.0F ? grained(grain, crystal(grain, undeformed(foliation, at), branch(seed, crystals)), body) : body;
}

inline auto material_ground::operator()(const Surface_state held) const -> Surface_state {
    const material_constituent rock = crystallized(mineral(held.stock, held.element, 0.0F), held.stock);
    return held.with<&Surface_state::surface, &Surface_state::constituent>(surfaced(rock, held.surface), 0U).raised(rock.relief);
}

// --- [FLECKS]

inline auto material_flecks::cover(const Surface_location at) const -> float {
    constexpr uint outlines = 2U;
    const float hollow = 1.0F - shell;
    const float filled_share = (1.0F - hollow * hollow * hollow) * elongation * elongation;
    const auto painted = [&](const Fleck_cover held, const Strewn<3> fleck) {
        const float breadth = elongation * fleck.radius;
        const auto turn = turned(safe_normalize(2.0F * fleck.draw.yzw - 1.0F), math_tau * unit_draws(fleck.words).x);
        const Dual<2> outer = (length(turn * fleck.local * float3(1.0F, float2(1.0F / elongation))) - 1.0F) * breadth;
        return Fleck_cover{min(held.edge, shell < 1.0F ? max(outer, -(outer + shell * breadth)) : outer), held.share};
    };
    const auto merged = [&](const Fleck_cover held, const Fleck_cover placed, const Strewn_level level) {
        const auto outlined = [&] {
            const float ragged =
                raggedness > 0.0F ? raggedness * level.size * metal::clamp(wander<4U>(at.point, level.size, hurst, ductility, at.footprint(), branch(seed, outlines)).shift.x, -0.5F, 0.5F) : 0.0F;
            return coverage(placed.edge + ragged, grading * level.size).value;
        };
        const float seen = placed.edge.value < level.size ? outlined() : 0.0F;
        return Fleck_cover{held.edge, held.share + (1.0F - held.share) * metal::mix(shading::removed_share(level.share * filled_share), seen, level.seen)};
    };
    return strewn<3>({.share = share, .size = size, .least = least, .levels = levels, .stray = grading + raggedness}, at, seed, Fleck_cover{INFINITY, 0.0F}, painted, merged).share;
}

inline auto material_flecks::operator()(const Surface_state held) const -> Surface_state { return held.replaced(surfaced(body, held.surface), cover(held.stock) * opacity, 1U); }

// --- [VEINS]

inline auto material_veined::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint spar = 40U;

    struct Descent {
        Overlay above;
        Surface_location stock;
        uint element;
        float strain;
        bool resting;
    };

    const Surface_state sawn = slabs(held);
    const auto unmoved = [&](const Descent at) {
        const Flowed before = flow.undone(at.stock);
        return Descent{at.above, before.stock, at.element, before.strain, true};
    };
    const Descent rock = fold(
        Steps<material_vein_generations>(),
        Descent{Overlay{}, sawn.stock, sawn.element, 0.0F, false},
        [&](const uint age, const Descent younger) {
            const auto& vein = veins[uint(material_vein_generations) - 1U - age];
            const auto& set = vein.fractures;
            const auto crossed = [&] {
                const Descent at = vein.carried > uint(younger.resting) ? unmoved(younger) : younger;
                const Fractured found = fractures(set, at.stock);
                const Filled laid = filled(set, found);
                const auto sparry = [&] { return grained(vein.grain, crystal(vein.grain, Strata_point::framed(metal::float3x3(1.0F), at.stock), branch(set.seed, spar)), laid.body); };
                const material_constituent body = vein.grain.size > 0.0F && laid.share.value > 0.0F ? sparry() : laid.body;
                const Overlay above = at.above.over(laid.residue, laid.margin.value).over(body, laid.share.value, laid.opacity);
                return Descent{
                    with<&Overlay::kept, &Overlay::rise>(above, above.kept * laid.kept, above.rise + laid.rise + laid.share * (body.relief - laid.body.relief)),
                    found.stock,
                    set.divides() ? found.piece : at.element,
                    at.strain,
                    at.resting
                };
            };
            return set.sized() && set.divisions + set.sheets > 0U ? crossed() : younger;
        },
        [](const Descent at) { return at.above.open(); });
    const auto grounded = [&] {
        const Descent at = rock.resting ? rock : unmoved(rock);
        const float3 inward = safe_normalize(metal::cross(at.stock.dx, at.stock.dy)) * -ground.clarity;
        const auto read = [&](const float depth) {
            const Surface_location below{at.stock.point + depth * inward, at.stock.dx, at.stock.dy};
            const Overlay flecked = fold(Steps<material_fleck_kinds>(), Overlay{}, [&](const uint index, const Overlay fleck) {
                const auto& kind = flecks[index];
                return kind.share > 0.0F ? fleck.over(kind.body, kind.cover(below), kind.opacity) : fleck;
            });
            return flecked.over(ground.mineral(below, at.element, at.strain), 1.0F).constituent();
        };
        const material_constituent face = ground.crystallized(ground.clarity > 0.0F ? mingled(read(laguerre_nodes.x), read(laguerre_nodes.y), laguerre_weights.y) : read(0.0F), at.stock);
        return with<&Overlay::rise>(at.above.over(face, 1.0F), at.above.rise + at.above.exposed * face.relief);
    };
    const Overlay whole = rock.above.open() ? grounded() : rock.above;
    const uint kind = uint(rock.above.transmittance < 0.5F);
    return sawn.with<&Surface_state::surface, &Surface_state::constituent>(surfaced(whole.constituent(), held.surface), kind).raised(whole.rise) >> finish;
}

#endif
