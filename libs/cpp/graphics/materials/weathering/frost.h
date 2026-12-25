#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "fronts.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_frost_orders = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.2F) material_frost {
    material_fronts growth MEANING("Nuclei and the reach of their crystals, the dose being hours of frost");
    float hours PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Hours of frost, 0 for none");
    float stems PARAMETER(parameter_unit_one, 1.0F, 12.0F, "Stems leaving a nucleus");
    float curl PARAMETER(parameter_unit_per_meter, 0.0F, 200.0F, "Largest curvature of a stem");
    float pitch PARAMETER(parameter_unit_meter, 0.00005F, 0.1F, "Distance between the side branches of a stem");
    float angle PARAMETER(parameter_unit_radian, 0.2F, 1.5708F, "Angle a branch leaves its stem at, 1.0472 along the axes of ice");
    float reach PARAMETER(parameter_unit_one, 0.05F, 2.0F, "Longest branch over the length of the stem beyond it");
    float ratio PARAMETER(parameter_unit_one, 0.05F, 0.9F, "Spacing of each order of branches over the one before");
    float breadth PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Breadth of a branch over the distance to the next");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most of its length a branch falls short of the longest") USUAL(0.3F, 0.8F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a branch from its place, over the distance to the next") USUAL(0.1F, 0.5F);
    float slimming PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Breadth each order of branches keeps") USUAL(0.5F, 0.9F);
    float lowering PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Rise each order of branches keeps") USUAL(0.4F, 0.8F);
    uint32_t orders PARAMETER(parameter_unit_one, 1, material_frost_orders, "Orders of branches, a bare stem at 1");
    float rime PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face between branches under fine rime");
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a stem above the face") USUAL(0.0001F, 0.002F);
    packed_float3 color COLOR("Color of the light a crystal turns back, linear Rec.709");
    float turned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it turns back at its nucleus");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that cover lost by the tips");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of a crystal");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a crystal's faces");
    STAGE
} material_frost;

#ifdef __METAL_VERSION__

#include "../structure/solids.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_frost::operator()(const Surface_state held) const -> Surface_state {
    struct Branch {
        Dual<2> along;
        Dual<2> across;
        Dual<2> ridge;
        float hidden;
        float length;
        float pitch;
        uint name;
    };

    const auto crystallized = [&] {
        const Front front = growth(held, hours);
        const Surface_location at{float3(front.offset, 0.0F), held.site.dx, held.site.dy};
        const float pixel = held.site.footprint();
        const float distance = metal::length(front.offset);
        const float turn = math_tau * front.draws.y - curl * distance * (2.0F * front.draws.x - 1.0F);
        const float stem = metal::rint((metal::precise::atan2(front.offset.y, front.offset.x) - turn) * stems / math_tau);
        const float2 heading = bearing(stem * math_tau / stems + turn);
        const float2 lean = bearing(angle);
        const auto ridged = [&](const Dual<2> across, const float spacing, const float left) {
            const float width = 0.5F * breadth * spacing * metal::saturate(left);
            return metal::abs(across.value) < width ? (1.0F - squared(across * (1.0F / width))) * noise_visibility(pixel / spacing) : Dual<2>(0.0F);
        };
        const auto hidden = [&](const float spacing, const float gap, const float level) {
            const float seen = noise_visibility(pixel / spacing);
            const float steepness = 2.0F * level * pixel / (breadth * spacing);
            return 4.0F / 3.0F * steepness * steepness * breadth * spacing / gap * (1.0F - seen * seen);
        };
        const Dual<2> along = plane_axis(at, heading);
        const Dual<2> across = plane_axis(at, float2(-heading.y, heading.x));
        const float extent = metal::max(front.depth.value + distance, pixel);
        const Branch trunk{along, across, ridged(across, pitch, 1.0F - along.value / extent), hidden(pitch, pitch, 1.0F), extent, pitch, pcg(uint3(front.parent, as_type<uint>(int(stem)), 0U)).x};
        const Branch grown = fold(Steps<material_frost_orders - 1>(metal::max(orders, 1U) - 1U), trunk, [&](const uint step, const Branch parent) {
            const float2 lesser = metal::powr(float2(slimming, lowering), float(step + 1U));
            const float hand = metal::copysign(1.0F, parent.across.value);
            const Dual<2> beside = parent.across * hand;
            const Dual<2> root = (parent.along - beside * (lean.x / lean.y)) * (1.0F / parent.pitch) + 0.25F * (1.0F - hand);
            const float index = metal::floor(root.value);
            const uint4 words = pcg(uint4(parent.name, as_type<uint>(int(index)), uint(hand > 0.0F), step));
            const float2 draw = unit_draws(words).yz;
            const Dual<2> offset = (root - index - (0.5F + disorder * (draw.x - 0.5F))) * (parent.pitch * lean.y);
            const Dual<2> out = beside * (1.0F / lean.y);
            const float longest = reach * metal::max(parent.length - index * parent.pitch, 0.0F) * (1.0F - variety * draw.y);
            const Dual<2> ridge = ridged(offset, lesser.x * parent.pitch, 1.0F - out.value / metal::max(longest, FLT_MIN)) * lesser.y;
            return Branch{out, offset, max(parent.ridge, ridge), parent.hidden + hidden(lesser.x * parent.pitch, parent.pitch, lesser.y), longest, ratio * parent.pitch, words.x};
        });
        const float inside = front.covered.value;
        const float dusted = metal::saturate(rime * uneven(held.site.point, 0.25F * pitch, brownian, brownian, pixel, branch(growth.seed, 9U)));
        const float feathered = metal::mix(0.5F * breadth, metal::smoothstep(0.0F, 0.5F, grown.ridge.value), noise_visibility(pixel / pitch));
        const Dual<2> thin = saturate(along * (1.0F / extent)) * -thinning + 1.0F;
        const float stopped = turned * thin.value;
        const material_medium host = medium_in(held.surface);
        const float body = held.surface.thickness * held.surface.transmission.a;
        const auto seen_through = [&] {
            return filled(matte(held.surface, roughness),
                turning(float3(color), stopped, held.surface.thickness, {host.absorption, host.scattering, host.asymmetry, ior, host.dispersion}),
                held.surface.thickness);
        };
        const auto crystal = body > 0.0F ? seen_through() : phase_mixed(held.surface, with<&metal_surface_properties::ior>(dielectric_surface(float3(color), roughness), ior), stopped);
        return held.replaced(crystal, inside * (1.0F - (1.0F - dusted) * (1.0F - feathered)), held.constituent)
            .raised((grown.ridge + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, grown.hidden)) * thin * (height * inside));
    };
    return metal::min3(hours, growth.sites.spacing, growth.sites.speed) > 0.0F ? crystallized() : held;
}

#endif
