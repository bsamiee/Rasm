#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/flow.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/primitives.h"
#include "slabs.h"
#include "veins.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fleck_kinds = 2, material_fleck_levels = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.3F) material_ground {
    material_layering foliation MEANING("Layers that carry the impurity");
    material_dispersion content MEANING("How the impurity gathers in layers, clouds, veils and strained places");
    material_constituent matrix MEANING("Mineral of the body");
    material_constituent impurity MEANING("Mineral dispersed in it");
    float rise PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height the impurity stands above the rest of a worn face, below 0 where it goes first") USUAL(-0.0002F, 0.0002F);
    material_constituent clast MEANING("Body of the pieces broken from another bed, that of the rest where it states none");
    float clasts PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces broken from that bed") USUAL(0.0F, 0.4F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the impurity");
    float variety PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between fragments");
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth under the face from which clouds and flecks still show, 0 for an opaque rock") USUAL(0.0F, 0.008F);
    material_grain grain MEANING("Crystals that interlock where the rock grew anew");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    template <typename Flecks>
    auto under(const struct Rock_place& at, const Flecks flecks) const -> struct Overlay;
#endif
    STAGE
} material_ground;

typedef struct ROLE(finish, 0.3F) material_flecks {
    material_constituent body MEANING("Mineral of a fleck, or the wall of a shell");
    float rise PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height it stands above a worn face, below 0 where it was lost") USUAL(-0.0005F, 0.0002F);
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

typedef struct ROLE(substance, 1.5F) material_veined {
    material_slabs slabs;
    material_flow motions MEANING("Motions of the rock, oldest first")[material_rock_motions];
    material_ground ground;
    material_flecks flecks[material_fleck_kinds];
    material_vein veins MEANING("Generations of veins, oldest first, each crossing the ones before it")[material_vein_generations];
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HOST_ROCK]

template <typename Flecks>
inline auto material_ground::under(const Rock_place& at, const Flecks flecks) const -> Overlay {
    constexpr uint crystals = 2U;
    const float4 draw = unit_draws(at.element, seed);
    const float own = share * (variety > 0.0F ? lognormal(variety, normal_quantile(draw.x)) : 1.0F);
    const material_constituent bed = at.element != 0U && draw.y < clasts && clast.stated() ? clast : matrix;
    const auto read = [&](const Surface_location place, const Overlay& specks) {
        const auto enriched = [&] {
            const Dual<2> load = content.content(foliation, restored(foliation, place), at.strain, seed) * own;
            const float left = metal::exp(-load.value);
            return load.mapped(shading::removed_share(load.value, left), left, -left);
        };
        const Dual<2> fraction = own > 0.0F ? enriched() : Dual<2>();
        const auto body = fraction.value > 0.0F ? mixed<Mixing::intimate>(bed, impurity, fraction.value) : bed;
        const float hardness = bed.hardness * impurity.hardness > 0.0F ? body.hardness : bed.hardness;
        return specks.over(with<&material_constituent::hardness>(body, hardness), 1.0F, fraction * rise);
    };
    const Overlay face = read(at.stock, flecks(at.stock));
    const material_constituent skin = face.constituent();
    const auto translucent = [&] {
        const float3 inward = -clarity * at.stock.normal();
        const auto below = [&](const float depth) {
            const Surface_location place{at.stock.point + depth * inward, at.stock.dx, at.stock.dy};
            return read(place, flecks(place)).constituent();
        };
        const material_constituent body = mixed(below(laguerre_nodes.x), below(laguerre_nodes.y), laguerre_weights.y);
        return with<&material_constituent::color, &material_constituent::free_path>(skin, body.color, body.free_path);
    };
    const material_constituent rock = clarity > 0.0F ? translucent() : skin;
    const auto granular = [&] {
        const Grain_sample lump = grain(undeformed(foliation, at.stock), branch(seed, crystals));
        return at.above.over(grained(grain, lump, rock), 1.0F, face.rise + lump.relief(), 1.0F, lump.edge, grain.size);
    };
    return grain.size > 0.0F ? granular() : at.above.over(rock, 1.0F, face.rise);
}

inline auto material_ground::operator()(const Surface_state held) const -> Surface_state {
    return under({held.stock, held.strain.field(), held.element, Overlay{}}, [](const Surface_location) { return Overlay{}; }).laid(held, 0U);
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
    return held.replaced(body.surface(held.surface), area * opacity, 1U).raised(area * rise);
}

// --- [SLABS_AND_BLOCKS]

inline auto material_veined::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state sawn = slabs(held);
    const auto flecked = [&](const Surface_location below) {
        return fold(Steps<material_fleck_kinds>(), Overlay{}, [&](const uint index, const Overlay& fleck) {
            const auto& kind = flecks[index];
            return kind.share > 0.0F ? fleck.over(kind.body, kind.cover(below), kind.rise, kind.opacity) : fleck;
        });
    };
    const Rock_place at = veined(motions, veins, sawn);
    const Overlay whole = at.above.open() ? ground.under(at, flecked) : at.above;
    return whole.laid(sawn, uint(at.above.transmittance < 0.5F));
}

#endif
