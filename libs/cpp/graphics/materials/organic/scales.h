#pragma once

#include "anatomy.h"
#include "creases.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "marking.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/ridges.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_scales {
    material_rows rows;
    float valley PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the fold between scales at half its depth, 0 for none") USUAL(0.0003F, 0.003F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of that fold") USUAL(0.0001F, 0.002F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Section of a scale, a cushion below 1 and a flat plate with steep sides above it") USUAL(0.8F, 3.0F);
    float corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a round scale draws back from its corners, leaving pockets of skin");
    float lap PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings of the fold from the side of a scale to its free rear end, and doublings to its hinge in front");
    float overlap PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of its length a scale lays over the one behind it, 0 for plates that meet at a hinge") USUAL(0.0F, 0.4F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of its free rear edge over its hinge, once scales overlap") USUAL(0.00005F, 0.0008F);
    float hang PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance that edge hangs over the scale behind") USUAL(0.0F, 0.0006F);
    float dome PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the middle of a scale over its rim") USUAL(0.0F, 0.001F);
    float grinding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that height ground flat, as shagreen is before it is dyed");
    float spread PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Standard deviation of the logarithm of size between scales") USUAL(0.0F, 0.25F);
    float pearl PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Doublings in size of the scales at the crown of the back, as on a ray");
    packed_float2 crown PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Half length and half width of that crown, around the spine where the neck starts") USUAL(0.002F, 0.03F);
    float skin PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Half the width of the bare skin at the bottom of the fold");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of the slope of a scale's face") USUAL(0.0F, 0.04F);
#ifdef __METAL_VERSION__
    auto laid() const -> bool { return rows.laid(); }

    auto grown(const Skin_place& place, const uint seed) const -> struct Scale_relief;
#endif
} material_scales;

typedef struct ROLE(substance, 0.3F) material_scaled_skin {
    material_constituent plate MEANING("Horn or enamel of a scale");
    material_constituent core MEANING("Inside of a scale that grinding bares, the plate itself where it states none");
    material_constituent hinge MEANING("Bare skin between scales");
    material_anatomy anatomy;
    material_scales scales;
    material_creases wrinkles MEANING("Creases on the face of a scale");
    material_marking marking;
    float keel PARAMETER(
        parameter_unit_meter, 0.0F, 0.02F, "Height of the ridge along the middle of a scale at its rear, rising from its front and lost with the area of scales that shrink on the flank");
    float keel_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of that ridge at its crest, its sides spreading over the scale");
    float slit PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width and depth of the slit along its crest, 0 for none");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the slit loses");
    float organ PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Radius of the sense organ near the rear of a scale, 0 for none");
    packed_float2 organ_place PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of that organ behind the middle of a scale and the farthest beside it, over half its size") USUAL(0.0F, 0.9F);
    float organ_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the scales that carry one");
    float shading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a scale loses toward its rim");
    float rim PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Width of that shade, over half the narrow side of a scale") USUAL(0.1F, 0.5F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of the pigment between scales");
    float flexing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far bending opened the hinges, which a finish pales, cracks and wears at");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as layers of horn scatter it") USUAL(0.0F, 0.6F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    uint32_t seed MEANING("Draw of the animal");
    STAGE
} material_scaled_skin;

#ifdef __METAL_VERSION__

struct Scale_relief {
    Row_element member;
    Dual<2> height;
    Dual<2> face;
    Dual<2> openness;
    Dual<2> seen;
    Dual<2> bare;
    Dual<2> ground;
    float hung;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCALES]

inline auto material_scales::grown(const Skin_place& place, const uint seed) const -> Scale_relief {
    const auto sized = [&](const float2 center, const float own) {
        const auto crowned = [&] {
            const float2 away = (center - float2(place.body.nape, 0.0F)) / float2(crown);
            return pearl * metal::exp(-metal::length_squared(away));
        };
        const float size = spread > 0.0F ? spread * triangular_quantile(own) * M_LOG2E_F * metal::sqrt(6.0F) : 0.0F;
        return metal::exp2(size + (pearl * metal::min(crown.x, crown.y) > 0.0F ? crowned() : 0.0F));
    };
    const Dual<2> pixel = place.pixel;
    const Row_element member = rows.nearest(place, {corner, overlap}, seed, sized);
    const float narrow = metal::min(member.half_extent.x, member.half_extent.y);
    const Dual<2> seen = frequency_clamp(pixel / narrow);
    const float half_width = 0.5F * valley;
    const Dual<2> distance = max(member.edge, 0.0F);
    const Dual<2> inside = smoothstep(0.0F, 0.5F, safe_div(distance, pixel, float(distance.value > 0.0F)));
    const Dual<2> reach = half_width * exp(-M_LN2_F * lap * member.rear * inside);
    const Dual<2> fold = crease_profile(distance, reach, fullness, pixel);
    const Dual<2> face = (1.0F - fold) * inside;
    const float2 leaned = tilt * normal_quantile(member.draw.xy);
    const float2 plate = metal::saturate(1.0F - skin / member.half_extent);
    const Dual<2> bare = skin > 0.0F ? mix(1.0F - plate.x * plate.y, shape_coverage(member.edge - skin), seen) : Dual<2>();
    const float lost = safe_div(depth * depth, half_width * narrow) * (1.0F - frequency_clamp(safe_div(pixel.value, valley, 1.0F)));
    const Dual<2> swell = dome > 0.0F ? dome * (max(1.0F - squared(member.along / member.half_extent.x), 0.0F) * max(1.0F - squared(member.across / member.half_extent.y), 0.0F)) : Dual<2>();
    const float plane = dome * (1.0F - grinding);
    const Dual<2> ground = dome * grinding > 0.0F ? mix(Dual<2>(grinding), shape_coverage(plane - swell), seen) : Dual<2>();
    const Dual<2> top = mix(swell, plane, ground) + member.along * leaned.x + member.across * leaned.y;
    const Dual<2> shingled = overlap > 0.0F ? lift * mix(Dual<2>(0.5F), member.rise, seen) : Dual<2>();
    const float steepness = safe_div(plane, narrow);
    return {
        member,
        (face * top - fold * depth) * seen + shingled + place.at.hidden(lost) + place.at.hidden(2.0F * steepness * steepness, seen.value),
        face,
        max(fold, bare),
        seen,
        bare,
        ground,
        overlap > 0.0F ? hang * seen.value * metal::smoothstep(0.5F, 1.0F, member.rise.value) : 0.0F
    };
}

// --- [SKIN]

inline auto material_scaled_skin::operator()(const Surface_state held) const -> Surface_state {
    const auto scaled = [&] {
        const float pixel = held.stock.footprint();
        const Skin_place skin = anatomy.mapped(held.stock, branch(seed, 0U));
        const Scale_relief scale = scales.grown(skin, branch(seed, 1U));
        const Row_element member = scale.member;
        const auto sensed = [&] {
            const float2 center = member.half_extent * float2(organ_place) * float2(1.0F, 2.0F * member.draw.y - 1.0F);
            return mound<2>(length(member.along - center.x, member.across - center.y), organ, pixel) * -organ;
        };
        const Dual<2> cleft = slit > 0.0F ? mound(member.across, slit, pixel) * (skin.kept() * scale.face) : Dual<2>();
        const auto keeled = [&] {
            const Dual<2> behind = saturate(0.5F + 0.5F * member.along / member.half_extent.x);
            const Dual<2> side = max(1.0F - length(member.across, 0.5F * keel_width) / member.half_extent.y, 0.0F);
            return squared(side) * behind * (keel * skin.kept());
        };
        const Dual<2> ridge = keel > 0.0F ? keeled() : Dual<2>();
        const Dual<2> sense = member.draw.z < organ_share * float(organ > 0.0F) ? sensed() : Dual<2>();
        const Surface_location own = skin_location(member.along + member.draw.x, member.across + member.draw.y, {});
        const Crease_relief lined = wrinkles.formed() ? sample_creases(wrinkles, own) : Crease_relief{};
        const Surface_location middle = skin.at.shifted(-float3(member.along.value, member.across.value, 0.0F));
        const float3 marked = marking.over(float3(plate.solved().color), middle, metal::max3(skin.pixel.value, 2.0F * member.half_extent.x, 2.0F * member.half_extent.y), member.draw.x);
        const float narrow = metal::min(member.half_extent.x, member.half_extent.y);
        const float edged = shading * metal::exp(-metal::max(member.edge.value, 0.0F) / (metal::max(rim, FLT_EPSILON) * narrow));
        const float shade = metal::exp(variety * scale.seen.value * normal_quantile(member.draw.w));
        const float3 tone = tinted(marked, float3(shade)) * ((1.0F - edged) * (1.0F - stain * cleft.value));
        const auto plated = plate.surface(held.surface);
        const auto horn = hazed(with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(plated, float4(tone, 1.0F), float4(tone, plated.subsurface.a)), haze, haze_spread);
        const auto polished = scale.ground.value > 0.0F && core.stated() ? phase_mixed(horn, core.surface(held.surface), scale.ground.value) : horn;
        const Dual<2> relief = scale.height + ((ridge + sense - lined.depth) * scale.face - cleft * slit) * scale.seen;
        const float flexed = metal::max(flexing * scale.openness.value, wrinkles.strain * lined.openness.value * scale.face.value * scale.seen.value);
        const float2 rearward = safe_normalize(metric_relief(held.site, skin.along).slope);
        return held.raised(relief)
            .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent, &Surface_state::displacement>(
                phase_mixed(polished, hinge.surface(held.surface), scale.bare.value),
                max(scale.openness, lined.openness),
                metal::max(held.wear, flexed),
                -member.edge,
                member.element,
                held.constituent + uint(scale.bare.value > 0.5F),
                held.displacement + scale.hung * rearward);
    };
    return scales.laid() ? scaled() : held.with<&Surface_state::surface>(plate.surface(held.surface));
}

#endif
