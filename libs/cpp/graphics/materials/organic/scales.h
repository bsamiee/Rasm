#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "marking.h"
#include "skin.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_scales {
    material_rows rows;
    float valley PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the fold between scales at half its depth, 0 for none") USUAL(0.0003F, 0.003F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of that fold") USUAL(0.0001F, 0.002F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Section of a scale, a cushion below 1 and a flat plate with steep sides above it") USUAL(0.8F, 3.0F);
    float corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a scale draws back from its corners, leaving pockets of skin, and how round its shoulders are there");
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
    auto sized(const material_anatomy& body, const float2 center, const float own) const -> float;
#endif
} material_scales;

typedef struct ROLE(substance, 0.3F) SUBJECT(pattern) material_scaled_skin {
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
    uint32_t seed SEED("Draw of the animal");
    STAGE
} material_scaled_skin;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_scales::sized(const material_anatomy& body, const float2 center, const float own) const -> float {
    const float2 away = safe_div(center - float2(body.nape, 0.0F), float2(crown), float2(INFINITY));
    return metal::exp2(spread * triangular_quantile(own) * M_LOG2E_F * metal::sqrt(6.0F) + pearl * metal::exp(-metal::length_squared(away)));
}

inline auto material_scaled_skin::operator()(const Surface_state held) const -> Surface_state {
    const auto scaled = [&] {
        const Skin_place skin = anatomy.mapped(held.stock, branch(seed, 0U));
        const Row_element member =
            scales.rows.nearest(skin, {scales.corner, scales.overlap}, branch(seed, 1U), [&](const float2 center, const float own) { return scales.sized(anatomy, center, own); });
        const Dual<2> pixel = skin.pixel;
        const float2 half_extent = member.half_extent;
        const float narrow = metal::min(half_extent.x, half_extent.y);
        const Dual<2> seen = frequency_clamp(pixel / narrow);

        const float half_width = 0.5F * scales.valley;
        const Dual<2> distance = max(member.edge, 0.0F);
        const Dual<2> inside = smoothstep(0.0F, 0.5F, safe_div(distance, pixel, float(distance.value > 0.0F)));
        const Dual<2> valley = crease_profile(distance, half_width * exp(-M_LN2_F * scales.lap * member.rear * inside), scales.fullness, pixel);
        const Dual<2> face = (1.0F - valley) * inside * seen;
        const float2 plated = metal::saturate(1.0F - scales.skin / half_extent);
        const Dual<2> bare = scales.skin > 0.0F ? mix(1.0F - plated.x * plated.y, shape_coverage(member.edge - scales.skin), seen) : Dual<2>();
        const Dual<2> openness = max(valley, bare);

        const Dual<2> along = member.along / half_extent.x;
        const Dual<2> across = member.across / half_extent.y;
        const Dual<2> swell = scales.dome * (max(1.0F - squared(along), 0.0F) * max(1.0F - squared(across), 0.0F));
        const float plane = scales.dome * (1.0F - scales.grinding);
        const Dual<2> ground = scales.dome * scales.grinding > 0.0F ? mix(Dual<2>(scales.grinding), shape_coverage(plane - swell), seen) : Dual<2>();
        const float2 leaned = scales.tilt * normal_quantile(member.draw.xy);
        const auto sensed = [&] {
            const float2 center = half_extent * float2(organ_place) * float2(1.0F, 2.0F * member.draw.y - 1.0F);
            return mound<2>(length(member.along - center.x, member.across - center.y), organ, pixel) * organ;
        };
        const auto keeled = [&] { return squared(max(1.0F - length(across, Dual<2>(0.5F * keel_width / half_extent.y)), 0.0F)) * saturate(0.5F + 0.5F * along) * (keel * skin.kept()); };
        const Dual<2> cleft = slit > 0.0F ? mound(member.across, slit, pixel) * (skin.kept() * face) : Dual<2>();
        const Crease_relief lined =
            wrinkles.formed() ? sample_creases(wrinkles, with<&Skin_place::at>(skin, skin_location(member.along + member.draw.x, member.across + member.draw.y, {}))) : Crease_relief{};
        const Dual<2> top = mix(swell, plane, ground) + member.along * leaned.x + member.across * leaned.y + (keel > 0.0F ? keeled() : Dual<2>())
                            - (member.draw.z < organ_share * float(organ > 0.0F) ? sensed() : Dual<2>()) - lined.depth;
        const Dual<2> laid = scales.overlap > 0.0F ? scales.lift * mix(Dual<2>(0.5F), member.rise, seen) : Dual<2>();
        const float steep = safe_div(plane, narrow);
        const Dual<2> hidden_slope = held.stock.hidden(safe_div(scales.depth * scales.depth, half_width * narrow) * (1.0F - frequency_clamp(safe_div(pixel.value, scales.valley, 1.0F))))
                                     + held.stock.hidden(2.0F * steep * steep, seen.value);

        const Surface_location middle = skin.at.shifted(-float3(member.along.value, member.across.value, 0.0F));
        const float3 marked = marking.over(float3(plate.solved().color), middle, metal::max3(pixel.value, 2.0F * half_extent.x, 2.0F * half_extent.y), member.draw.x);
        const float edged = shading * metal::exp(-distance.value / (metal::max(rim, FLT_EPSILON) * narrow));
        const float3 tone = tinted(marked, float3(metal::exp(variety * seen.value * normal_quantile(member.draw.w)))) * ((1.0F - edged) * (1.0F - stain * cleft.value));
        const auto substance = plate.surface(held.surface);
        const auto horn = hazed(with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(substance, float4(tone, 1.0F), float4(tone, substance.subsurface.a)), haze, haze_spread);
        const auto polished = ground.value > 0.0F && core.stated() ? phase_mixed(horn, core.surface(held.surface), ground.value) : horn;
        const float hung = scales.overlap > 0.0F ? scales.hang * seen.value * metal::smoothstep(0.5F, 1.0F, member.rise.value) : 0.0F;
        return held.raised(face * top - valley * seen * scales.depth - cleft * slit + laid + hidden_slope)
            .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent, &Surface_state::displacement>(
                phase_mixed(polished, hinge.surface(held.surface), bare.value),
                max(openness, lined.openness),
                metal::max3(held.wear, flexing * openness.value, wrinkles.strain * lined.openness.value * face.value),
                -member.edge,
                member.element,
                held.constituent + uint(bare.value > 0.5F),
                held.displacement + hung * safe_normalize(metric_relief(held.site, skin.along).slope));
    };
    return scales.rows.laid() ? scaled() : held.with<&Surface_state::surface>(plate.surface(held.surface));
}

#endif
