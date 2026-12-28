#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/folding.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_torn_patches {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet torn away, 0 for none");
    float size PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance from one torn place to the next across the fibers") USUAL(0.01F, 0.3F);
} material_torn_patches;

typedef struct ROLE(wear, 0.3F) material_tearing {
    field_stroke path MEANING("Line the sheet was torn along. What lies to its right stays");
    material_torn_patches patches MEANING("Places torn out where a label, tape or a hand pulled");
    float grain PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fibers run in");
    float fingering PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of a torn finger along the fibers over its width, 1 for a sheet without grain") USUAL(1.5F, 12.0F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the tear from its line where it crosses the fibers. Along them it runs straighter by the length of a finger")
        USUAL(0.0002F, 0.004F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Longest distance between its turns across the fibers") USUAL(0.005F, 0.05F);
    float bevel PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean width over which the sheet thins to its edge and bares its body") USUAL(0.0005F, 0.006F);
    float pull PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side the lost part was pulled to. Toward the viewer at 1 the whole bevel shows, away at -1 it lies behind");
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the caliper torn away, 1 through the sheet and less where the face alone came off");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the lip curls up") USUAL(0.0F, 0.001F);
    float curl PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance over which it does") USUAL(0.002F, 0.02F);
    material_strands fibers MEANING("Fibers left standing past the edge, none at a density of 0");
    float fringe PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance they reach past it") USUAL(0.0002F, 0.003F);
    material_broken_face face MEANING("Body the tear bares");
    uint32_t seed SEED("Draw of the tear");
    STAGE
} material_tearing;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "optics.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Torn_edge {
    Dual<2> distance;
    Dual<2> bevel;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto kept_beside(const field_stroke path, const Surface_location at) -> Dual<2> {
    const auto nearest = [&] {
        const Path_tree tree{reinterpret_cast<const device field_tree*>(path.waypoints.first)};
        const field_nearest found = tree.answer(at.point, tree.nearest(at.point, Path_search{}, Path_place::beyond(INFINITY)));
        return Dual<2>(found.distance, at.differential(float3(found.direction)));
    };
    return path.waypoints.count > 1U ? nearest() : Dual<2>(INFINITY);
}

static inline auto torn_edge(const material_tearing tear, const Surface_location at) -> Torn_edge {
    constexpr float self_affine_tear = 0.6F;
    constexpr float steepness = 0.25F;
    constexpr float uneven = 0.6F;
    constexpr float bevel_reach = 4.0F;
    const metal::float3x3 axes = lay_axes(tear.grain, tear.fingering);
    const auto lost = [&] {
        const Dual<2> field = rough(axes * at, tear.patches.size, self_affine_tear, branch(tear.seed, 1U));
        return -(field + normal_quantile(metal::min(tear.patches.share, 1.0F - FLT_EPSILON))) * (steepness * tear.patches.size);
    };
    const Dual<2> line = kept_beside(tear.path, at);
    const Dual<2> nearest = tear.patches.share > 0.0F ? min(line, lost()) : line;
    const auto wandered = [&] { return nearest + rough(axes * at, tear.reach, self_affine_tear, branch(tear.seed, 2U)) * tear.stray; };
    const float shown = tear.bevel * (0.5F + 0.5F * tear.pull);
    const auto spread = [&] { return exp(rough(axes * at, bevel_reach * tear.bevel, self_affine_tear, branch(tear.seed, 3U)).without_unresolved_variance() * uneven) * shown; };
    return {metal::isfinite(nearest.value) && tear.stray > 0.0F ? wandered() : nearest, shown > 0.0F && metal::isfinite(nearest.value) ? spread() : Dual<2>()};
}

inline auto material_tearing::operator()(const Surface_state held) const -> Surface_state {
    constexpr float thinnest = 0x1p-6F;
    constexpr float loose = 0.2F;
    const Surface_location at = held.stock;
    const Torn_edge edge = torn_edge(*this, at);
    const auto torn = [&]() -> Surface_state {
        const Dual<2> kept = shape_coverage(-edge.distance);
        const Dual<2> bared = face.frayed(at, shape_coverage(edge.distance - edge.bevel), branch(seed, 4U));
        const Dual<2> thinned = edge.bevel.value > 0.0F ? saturate(edge.distance / edge.bevel) : kept;
        const Dual<2> left = 1.0F - (1.0F - thinned) * depth;
        const auto standing = [&] {
            const float past = metal::saturate(1.0F + safe_div(edge.distance.value, fringe));
            return with<&material_strands::seed>(fibers, branch(fibers.seed, seed)).contact(straight_guide(at, grain, held.period)).coverage() * past;
        };
        const float fringed = fringe > 0.0F && fibers.density > 0.0F && kept.value < 1.0F ? standing() : 0.0F;
        const bool parted = depth >= 1.0F;
        const auto broken = face(held.surface, bared.value);
        const auto divided = [&] {
            const float share = metal::max(metal::mix(left.value, loose, (1.0F - kept.value) * fringed), thinnest);
            return lit_through(broken, (Sheet_body::of(sheet_light(broken)) * share).light());
        };
        const bool through = broken.thin_wall >= 1.0F && broken.conductor.a <= 0.0F && broken.transmission.a <= 0.0F && left.value < 1.0F;
        const auto surface = with<&metal_surface_properties::opacity, &metal_surface_properties::thickness>(
            through ? divided() : broken, broken.opacity * (parted ? kept.value + (1.0F - kept.value) * fringed : 1.0F), broken.thickness * left.value);
        const Dual<2> lip = lift > 0.0F ? exp(-max(edge.distance, 0.0F) / curl) * kept * lift : Dual<2>();
        return held.with<&Surface_state::surface, &Surface_state::wear, &Surface_state::edge>(surface, metal::max(held.wear, bared.value), parted ? max(held.edge, -edge.distance) : held.edge)
            .raised((left - 1.0F) * held.surface.thickness + bared * face.nap + lip);
    };
    return metal::isfinite(edge.distance.value) ? torn() : held;
}

#endif
