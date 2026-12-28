#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_dust {
    packed_float3 color COLOR("Color of the dust, linear Rec.709");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of an open level face it hides");
    packed_float3 up PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction away from the pull of gravity, out of the face for a floor and along it for a wall");
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Dust clings everywhere alike at 0 and lies on what faces up into open sky at 1");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Extra dust a hollow or a corner keeps, as the logarithm of its load");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the hollows that keep it") USUAL(0.001F, 0.05F);
    float grain PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Breadth of the coarsest specks") USUAL(0.0001F, 0.001F);
    float specks PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dust gathered in specks, the rest too fine to tell apart");
    float clouding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Spread of the logarithm of the dust between places");
    float cloud PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Size of a dusty place");
    material_strands lint;
    uint32_t seed MEANING("Draw of the dust");
    STAGE
} material_dust;

typedef struct ROLE(wear, 0.1F) material_fingerprints {
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.001F, 0.1F, "Width and length of a print") USUAL(0.014F, 0.022F);
    float ridge PARAMETER(parameter_unit_meter, 0.0001F, 0.005F, "Distance between ridges") USUAL(0.0004F, 0.0006F);
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places touched");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that carry a print");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fingers point in");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn from that direction");
    float slide PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ridges smeared by a sliding finger");
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance of a loop's core from the middle of a print, over half its size") USUAL(0.05F, 0.2F);
    float stem PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Longest straight ridge inside a loop") USUAL(0.002F, 0.008F);
    float slant PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Lean of a loop's legs toward the side it opens to");
    float arch PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Bow of the ridges under the loop, over the width of a print");
    float arched PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place along the print up to which those ridges run, over half its length");
    float looped PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place from which the loop alone runs");
    float margin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which contact fades at the outline");
    float strain PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Deviation of a ridge from its line where skin stretches") USUAL(0.0F, 0.0005F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the pressure across a print and between prints");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the grease");
    packed_float3 color COLOR("Color of the grease, linear Rec.709");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it stops");
    uint32_t seed MEANING("Draw of the hands");
    STAGE
} material_fingerprints;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DUST]

inline auto material_dust::operator()(const Surface_state held) const -> Surface_state {
    const float pixel = held.site.footprint();
    const auto [slope, convexity] = held.shape(reach);
    const float facing = metal::saturate(metal::dot(slope_normal(slope), safe_normalize(float3(up))));
    const float fallen = metal::mix(1.0F, facing * held.surroundings.visibility.value * held.local_visibility, settling);
    const float kept = gathering * metal::saturate(metal::max(-convexity.y, 0.0F) * reach + metal::exp(safe_div(metal::min(held.edge.value, 0.0F), reach, -INFINITY)));
    const float load = -metal::log(metal::max(1.0F - hiding, FLT_EPSILON)) * fallen * metal::exp(kept) * uneven(held.site.point, cloud, brownian, clouding, pixel, branch(seed, 1U))
                       + safe_div(held.surroundings.loose.value, grain);
    const auto speck = [&](const float clear, const Boolean_element<2> place) {
        const auto lying = rotation(math_tau * place.draw.z) * place.local;
        return clear * (1.0F - coverage(length(lying[0], lying[1] * (1.0F + place.draw.y)) - 1.0F).value);
    };
    const float bare = boolean_fold<2>(Boolean_model{.share = specks * load / M_LN2_F, .size = grain, .least = 0.0F},
        held.site,
        branch(seed, 2U),
        1.0F,
        speck,
        [](const float clear, const float drawn_clear, const Boolean_level sieve) { return clear * metal::mix(metal::exp(-M_LN2_F * sieve.share), drawn_clear, sieve.seen); });
    const Strand_contact hairs = lint.drawn<material_strand_candidates, Strand_contact>(straight_guide(held.site, 0.0F));
    const float open = metal::exp(-load * (1.0F - specks)) * bare * hairs.clear;
    return held.replaced(with<&metal_surface_properties::diffuse_roughness>(dielectric_surface(float3(color), 1.0F), 1.0F), 1.0F - open, held.constituent)
        .raised(hairs.height + hidden(hairs.spread) + held.surroundings.loose)
        .with<&Surface_state::deposit>(metal::max(held.deposit, 1.0F - open));
}

// --- [FINGERPRINTS]

inline auto material_fingerprints::operator()(const Surface_state held) const -> Surface_state {
    const float2 half_size = 0.5F * float2(extent);
    const float pixel = held.site.footprint();
    const float4 skin = wander(held.site.point, extent.x, brownian, 1.0F, pixel, branch(seed, 1U)).standard();
    const float shown = noise_visibility(2.0F * pixel / ridge) * (1.0F - slide * normal_survival(skin.z));
    const auto touched = [&](const float over, const Boolean_element<2> place) {
        const auto finger = rotation(-direction - disorder * (2.0F * place.draw.x - 1.0F)) * place.local;
        const float2 at = place.radius * float2(finger[1].value, finger[0].value) + strain * skin.xy;
        const float2 spot = at / half_size;
        const float hand = metal::copysign(1.0F, place.draw.y - 0.5F);
        const float2 hung = at - core * half_size * float2(hand, 1.0F);
        const float straight = 0.5F * stem * place.draw.z;
        const float loops = metal::length(float2(hung.x + hand * metal::tan(slant) * metal::max(-hung.y, 0.0F), metal::max(metal::abs(hung.y + straight) - straight, 0.0F)));
        const float arches = half_size.y - half_size.x * (spot.y + arch * spot.x * spot.x);
        const float phase = metal::mix(arches, loops, smootherstep(arched, looped, spot.y)) / ridge;
        const float pressure = metal::saturate(1.0F - unevenness * (2.0F * place.draw.w - skin.w)) * smootherstep(0.0F, margin, 1.0F - metal::length(spot));
        return metal::max(over, pressure * metal::saturate(0.5F + shown * (metal::cos(math_tau * phase) + unevenness * skin.z)));
    };
    const auto pressed = boolean_fold<2>(Boolean_model{.size = metal::max(extent.x, extent.y) + 2.0F * farthest_deviation * strain, .spacing = share > 0.0F ? spacing * metal::rsqrt(share) : 0.0F},
        held.site,
        seed,
        0.0F,
        touched,
        [&](const float over, const float drawn, const Boolean_level sieve) { return metal::max(over, drawn * sieve.seen + 0.5F * (1.0F - unevenness) * sieve.covered().value); });
    const auto grease = with<&metal_surface_properties::roughness>(held.surface, metal::max(roughness, held.surface.roughness));
    return held.replaced(grease, pressed, held.constituent).replaced(beneath(grease, float3(color)), hiding * pressed, held.constituent);
}

#endif
