#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/folding.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_tearing {
    field_stroke path MEANING("Line the sheet was torn along. What lies to its right stays");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet torn out where a label, tape or a hand pulled, 0 for none");
    float size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance from one such place to the next across the fibers") USUAL(0.01F, 0.3F);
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
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_tearing::operator()(const Surface_state held) const -> Surface_state {
    constexpr float self_affine = 0.6F;
    constexpr float steepness = 0.25F;
    constexpr float uneven = 0.6F;
    constexpr float bevel_reach = 4.0F;
    constexpr float thinnest = 0x1p-6F;
    constexpr float loose = 0.2F;
    const Surface_location at = held.stock;
    const auto run = [&](const float wavelength, const uint stream) { return rough(lay_axes(grain, fingering) * at, wavelength, self_affine, branch(seed, stream)); };
    const auto beside = [&] {
        const Path_tree tree = path.tree();
        const Stroke_place seen = path.nearest(tree, at.point, float3(0.0F), INFINITY);
        const field_nearest found = tree.answer(seen.point, seen.place);
        return Dual<2>(found.distance, at.differential(float3(found.direction)));
    };
    const auto around = [&] { return -(run(size, 1U) + normal_quantile(metal::min(share, 1.0F - FLT_EPSILON))) * (steepness * size); };
    const Dual<2> line = path.waypoints.count > 1U ? beside() : Dual<2>(INFINITY);
    const Dual<2> nearest = share > 0.0F && size > 0.0F ? min(line, around()) : line;

    const auto torn = [&]() -> Surface_state {
        const float shown = bevel * (0.5F + 0.5F * pull);
        const Dual<2> distance = stray > 0.0F ? nearest + run(reach, 2U) * stray : nearest;
        const Dual<2> breadth = shown > 0.0F ? exp(run(bevel_reach * bevel, 3U).without_unresolved_variance() * uneven) * shown : Dual<2>();
        const Dual<2> kept = shape_coverage(-distance);
        const Dual<2> bared = face.frayed(at, shape_coverage(distance - breadth), branch(seed, 4U));
        const Dual<2> left = 1.0F - (1.0F - (shown > 0.0F ? saturate(distance / breadth) : kept)) * depth;
        const auto standing = [&] {
            const auto own = with<&material_strands::seed>(fibers, branch(fibers.seed, seed));
            return own.contact(straight_guide(at, grain, held.period)).coverage() * metal::saturate(1.0F + distance.value / fringe) * (1.0F - kept.value);
        };
        const float past = fringe > 0.0F && fibers.density > 0.0F && kept.value < 1.0F ? standing() : 0.0F;
        const auto broken = face(held.surface, bared.value);
        const bool divides = broken.thin_wall >= 1.0F && broken.conductor.a <= 0.0F && broken.transmission.a <= 0.0F && left.value < 1.0F;
        const auto thinned = [&] { return shading::repigmented(broken, [&](const Pigment own) { return own * metal::max(metal::mix(left.value, loose, past), thinnest); }); };
        const auto surface = with<&metal_surface_properties::opacity, &metal_surface_properties::thickness>(
            divides ? thinned() : broken, broken.opacity * (depth < 1.0F ? 1.0F : kept.value + past), broken.thickness * left.value);
        const Dual<2> lip = lift > 0.0F ? exp(-max(distance, 0.0F) / curl) * kept * lift : Dual<2>();
        return held.with<&Surface_state::surface, &Surface_state::wear, &Surface_state::edge>(surface, metal::max(held.wear, bared.value), depth < 1.0F ? held.edge : max(held.edge, -distance))
            .raised((left - 1.0F) * held.surface.thickness + bared * face.nap + lip);
    };
    return metal::isfinite(nearest.value) ? torn() : held;
}

#endif
