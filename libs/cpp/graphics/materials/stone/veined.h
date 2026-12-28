#pragma once

#include "finish.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/flow.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/grain.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_vein_generations = 6, material_rock_motions = 2, material_fleck_kinds = 2, material_fleck_levels = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.3F) material_ground {
    material_layering foliation MEANING("Layers that carry the impurity");
    material_variation grading MEANING("Change of the impurity from layer to layer");
    material_constituent matrix MEANING("Mineral of the body");
    material_constituent impurity MEANING("Mineral dispersed in it");
    material_constituent clast MEANING("Body of the pieces broken from another bed, that of the rest where it states none");
    float clasts PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces broken from that bed") USUAL(0.0F, 0.4F);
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
    auto concentration(const struct Surface_location at, const uint element, const Dual<2> strain) const -> Dual<2>;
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
    auto cover(const struct Surface_location at) const -> Dual<2>;
#endif
    STAGE
} material_flecks;

typedef struct material_vein {
    material_fractures fractures;
    material_grain grain MEANING("Crystals of its filling, long ones standing across the set, of size 0 where they are too fine to tell apart");
    uint32_t after PARAMETER(parameter_unit_one, 0, material_rock_motions, "Motions of the rock that were over when it opened, the later ones carrying it along");
} material_vein;

typedef struct ROLE(substance, 1.5F) material_veined {
    material_slabs slabs;
    material_flow motions MEANING("Motions of the rock, oldest first")[material_rock_motions];
    material_ground ground;
    material_flecks flecks[material_fleck_kinds];
    material_vein veins MEANING("Generations of veins, oldest first, each crossing the ones before it")[material_vein_generations];
    material_stone_finish finish;
    STAGE
} material_veined;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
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
    float3 kept = 1.0F;
    Dual<2> rise;
    Stone_cut cut;

    auto over(const material_constituent below, const Dual<2> share, const Dual<2> relief, const float opacity = 1.0F, const Stone_cut worked = {}) const -> Overlay {
        const Dual<2> area = saturate(share);
        const float absorbed = area.value * opacity;
        const float colored = transmittance * absorbed;
        const float turned = colored * below.scattering;
        const Dual<2> glossed = exposed * area;
        const float squared = below.roughness * below.roughness;
        return {
            .color = color + colored * float3(below.color) * kept,
            .path = path + turned * float3(below.free_path),
            .transmittance = transmittance * (1.0F - absorbed),
            .scattered = scattered + turned,
            .conducting = conducting + colored * below.metalness,
            .index = index + glossed.value * below.ior,
            .gloss = gloss + glossed.value * squared * squared,
            .exposed = exposed * (1.0F - area),
            .kept = kept,
            .rise = rise + glossed * relief,
            .cut = cut.over(worked, glossed)
        };
    }

    auto open() const -> bool { return transmittance > least_share; }

    auto constituent() const -> material_constituent {
        const float hidden = 1.0F - transmittance;
        const float covered = 1.0F - exposed.value;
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

inline auto material_ground::concentration(const Surface_location at, const uint element, const Dual<2> strain) const -> Dual<2> {
    const auto enriched = [&] {
        const Strata_point point = restored(foliation, at);
        const auto grade = grading.contrast > 0.0F ? foliation.graded_layer(point, grading).grade[0] : Dual<3>(1.0F);
        const metal::float3x3 axes(point.along.slope, point.depth.slope, point.strike.slope);
        const Surface_location flat{point.position(), point.pixel[0] * axes, point.pixel[1] * axes};
        const float3 habit(stretch, 1.0F, stretch);
        const Dual<2> cloudy = cloud * clouding > 0.0F ? patches<5U>(flat, cloud * habit, branch(seed, 1U))(clouding) : 1.0F;
        const Dual<2> veiled = veil * veiling > 0.0F ? patches<4U>(flat, veil * habit, branch(seed, 3U))(veiling) : 1.0F;
        const float own = variety > 0.0F ? lognormal(variety, normal_quantile(unit_draws(pcg(uint4(element, seed, 0U, 0U))).x)) : 1.0F;
        const Dual<2> load = max(0.0F, share * along(grade, at) * (1.0F + straining * strain) * cloudy * veiled * own);
        const float transmitted = metal::exp(-load.value);
        return load.mapped(shading::removed_share(load.value, transmitted), transmitted, -transmitted);
    };
    return share > 0.0F ? enriched() : Dual<2>();
}

template <typename Flecks>
static inline auto ground_section(const material_ground& ground, const Surface_location at, const uint element, const Dual<2> strain, const Overlay above, const Flecks flecks, const Stone_tool& tool)
    -> Overlay {
    constexpr uint crystals = 2U;
    const bool foreign = ground.clasts > 0.0F && element != 0U && unit_draws(pcg(uint4(element, ground.seed, 0U, 0U))).y < ground.clasts;
    const material_constituent matrix = foreign && ground.clast.stated() ? ground.clast : ground.matrix;
    const auto read = [&](const Surface_location point, const Overlay specks) {
        const Dual<2> fraction = ground.concentration(point, element, strain);
        const auto body = fraction.value > 0.0F ? mixed<Mixing::intimate>(matrix, ground.impurity, fraction.value) : matrix;
        return specks.over(body, 1.0F, mix(matrix.relief, ground.impurity.relief, fraction));
    };
    const Overlay specks = flecks(at);
    const Overlay face = read(at, specks);
    const material_constituent skin = face.constituent();
    const auto translucent = [&] {
        const float3 inward = -ground.clarity * at.normal();
        const auto below = [&](const float depth) {
            const Surface_location point{at.point + depth * inward, at.dx, at.dy};
            return read(point, flecks(point)).constituent();
        };
        const material_constituent body = mixed(below(laguerre_nodes.x), below(laguerre_nodes.y), laguerre_weights.y);
        return with<&material_constituent::color, &material_constituent::free_path, &material_constituent::scattering>(skin, body.color, body.free_path, body.scattering);
    };
    const material_constituent rock = ground.clarity > 0.0F ? translucent() : skin;
    const auto finished = [&](const material_constituent body, const Dual<2> relief, const Stone_cut cut) { return above.over(body, 1.0F, relief, 1.0F, specks.cut.over(cut, specks.exposed)); };
    const auto granular = [&] {
        const Crystal lump = crystal(ground.grain, undeformed(ground.foliation, at), branch(ground.seed, crystals));
        return finished(grained(ground.grain, lump, rock), face.rise + lump.relief(), tool.grain(ground.grain, lump, at));
    };
    return ground.grain.size > 0.0F ? granular() : finished(rock, face.rise, tool.plain());
}

inline auto material_ground::operator()(const Surface_state held) const -> Surface_state {
    const Overlay rock = ground_section(*this, held.stock, held.element, held.strain.field(), Overlay{}, [](const Surface_location) { return Overlay{}; }, Stone_tool{});
    return held.with<&Surface_state::surface, &Surface_state::constituent>(rock.constituent().surface(held.surface), 0U).raised(rock.rise);
}

// --- [FLECKS]

inline auto material_flecks::cover(const Surface_location at) const -> Dual<2> {
    constexpr uint outlines = 2U;
    const float hollow = 1.0F - shell;
    const float middle = 1.0F - 0.5F * shell;
    const float filled_share = (1.0F - hollow * hollow * hollow) * elongation * elongation;

    struct Nearest {
        Dual<2> edge;
        uint count;
    };

    struct Layer {
        Dual<2> edge;
        Boolean_level level;
    };

    metal::array<Layer, material_fleck_levels> layers{};
    const auto painted = [&](const Nearest held, const Boolean_element<3> fleck) {
        const auto turn = turned(safe_normalize(2.0F * fleck.draw.yzw - 1.0F), math_tau * unit_draws(fleck.words).x);
        const Dual<2> radial = length(turn * fleck.local * float3(1.0F, float2(1.0F / elongation)));
        const auto distance = [&](const float radius) { return shell < 1.0F ? metal::abs(radius - middle) : radius; };
        return distance(radial.value) < distance(held.edge.value) ? Nearest{radial, 0U} : held;
    };
    const auto collected = [&](const Nearest held, const Nearest placed, const Boolean_level level) {
        layers[held.count] = {placed.edge, level};
        return Nearest{INFINITY, held.count + 1U};
    };
    const Boolean_model law{.share = share, .size = size, .least = least, .levels = Steps<material_fleck_levels>(levels).count, .stray = grading + raggedness};
    const auto placed = boolean_fold<3>(law, at, seed, Nearest{INFINITY, 0U}, painted, collected);
    return fold(Steps<material_fleck_levels>(placed.count), Dual<2>(), [&](const uint index, const Dual<2> total) {
        const Layer layer = layers[index];
        const Boolean_level level = layer.level;
        const Dual<2> edge = layer.edge;
        const auto outlined = [&] {
            const auto offset = [&] {
                const Wander wave = wander<4U>(at.point, level.size, hurst, ductility, at.footprint(), branch(seed, outlines));
                return raggedness * max(-1.0F, min(wave.uneven(0, at).standard, 1.0F));
            };
            const Dual<2> radius = raggedness > 0.0F ? max(1.0F - offset(), 0.0F) : Dual<2>(1.0F);
            return shell < 1.0F ? band_coverage(edge - middle * radius, 0.5F * shell * radius, 2.0F * grading) : coverage(edge - radius, 2.0F * grading);
        };
        const Dual<2> seen = edge.value < INFINITY ? outlined() : 0.0F;
        const Dual<2> covered = mix(shading::removed_share(level.share * filled_share), seen, level.seen);
        return mix(total, 1.0F, covered);
    });
}

inline auto material_flecks::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> area = cover(held.stock);
    return held.replaced(body.surface(held.surface), area * opacity, 1U).raised(area * body.relief);
}

// --- [VEINS]

inline auto material_veined::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint spar = 40U;

    struct Descent {
        Overlay above;
        Surface_location stock;
        Dual<2> strain;
        uint element;
        uint motions;
    };

    const Surface_state sawn = slabs(held);
    const Stone_tool tool = Stone_tool::on(finish, sawn);
    const auto moves = [&](const uint motion) { return motions[motion].shear.spacing > 0.0F || motions[motion].folds[0].octaves + motions[motion].folds[1].octaves > 0U; };
    const auto restored = [&](const Descent& at, const uint after) {
        return fold(Steps<material_rock_motions>(metal::subsat(at.motions, after)), at, [&](const uint, const Descent& later) {
            const uint motion = later.motions - 1U;
            const Flowed before = moves(motion) ? motions[motion].undone(later.stock) : Flowed{later.stock, Dual<2>()};
            return Descent{later.above, before.stock, later.strain + before.strain, later.element, motion};
        });
    };
    const Descent rock = fold(
        Steps<material_vein_generations>(),
        Descent{Overlay{}, sawn.stock, sawn.strain.field(), sawn.element, material_rock_motions},
        [&](const uint age, const Descent younger) {
            const auto& vein = veins[uint(material_vein_generations) - 1U - age];
            const auto& set = vein.fractures;
            const auto crossed = [&] {
                const Descent at = restored(younger, vein.after);
                const Fractured found = fractures(set, at.stock);
                const Filled laid = filled(set, found);
                const Overlay bordered = at.above.over(laid.residue, laid.margin, 0.0F, 1.0F, tool.plain());
                const auto sparry = [&] {
                    const auto axes = set.network.attitude();
                    const Crystal lump = crystal(vein.grain, Strata_point::framed(metal::float3x3(axes[1], axes[0], axes[2]), at.stock), branch(set.network.seed, spar));
                    return bordered.over(grained(vein.grain, lump, laid.body), laid.share, lump.relief(), laid.opacity, tool.grain(vein.grain, lump, at.stock));
                };
                const Overlay above = vein.grain.size > 0.0F && laid.share.value > 0.0F ? sparry() : bordered.over(laid.body, laid.share, 0.0F, laid.opacity, tool.plain());
                return Descent{
                    with<&Overlay::kept, &Overlay::rise>(above, above.kept * laid.kept, above.rise + at.above.exposed * laid.rise),
                    found.stock,
                    at.strain,
                    set.network.divides() ? found.piece : at.element,
                    at.motions
                };
            };
            return set.network.active() ? crossed() : younger;
        },
        [](const Descent at) { return at.above.open(); });
    const auto grounded = [&] {
        const Descent at = restored(rock, 0U);
        const auto flecked = [&](const Surface_location below) {
            return fold(Steps<material_fleck_kinds>(), Overlay{}, [&](const uint index, const Overlay fleck) {
                const auto& kind = flecks[index];
                return kind.share > 0.0F ? fleck.over(kind.body, kind.cover(below), kind.body.relief, kind.opacity, tool.plain()) : fleck;
            });
        };
        return ground_section(ground, at.stock, at.element, at.strain, at.above, flecked, tool);
    };
    const Overlay whole = rock.above.open() ? grounded() : rock.above;
    const uint kind = uint(rock.above.transmittance < 0.5F);
    const auto exposed = sawn.with<&Surface_state::surface, &Surface_state::constituent>(whole.constituent().surface(held.surface), kind).raised(whole.rise);
    return tool.applied(finish, exposed, whole.cut);
}

#endif
