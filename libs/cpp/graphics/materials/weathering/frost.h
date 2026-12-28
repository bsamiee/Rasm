#pragma once

#include "fronts.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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

#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_frost::operator()(const Surface_state held) const -> Surface_state {
    struct Branch {
        Dual<2> along;
        Dual<2> across;
        Dual<2> ridge;
        Dual<2> hidden;
        Dual<2> length;
        float pitch;
        uint name;
    };

    const auto crystallized = [&] {
        const Front front = growth(held, hours);
        const float pixel = held.site.footprint();
        const Dual<2> distance = length(front.offset);
        const Dual<2> turn = math_tau * front.draws.y - curl * distance * (2.0F * front.draws.x - 1.0F);
        const float stem = distance.value > 0.0F ? metal::rint((metal::precise::atan2(front.offset[1].value, front.offset[0].value) - turn.value) * stems / math_tau) : 0.0F;
        const float2 heading = bearing(stem * math_tau / stems + turn.value);
        const Dual<2> cosine = turn.mapped(heading.x, -heading.y, -heading.x);
        const Dual<2> sine = turn.mapped(heading.y, heading.x, -heading.y);
        const Dual<2> along = front.offset[0] * cosine + front.offset[1] * sine;
        const Dual<2> across = front.offset[1] * cosine - front.offset[0] * sine;
        const Dual<2> extent = max(front.depth + distance, pixel);
        const Dual<2> taper = extent.value > 0.0F ? saturate(along / extent) : Dual<2>(1.0F);
        const float2 lean = bearing(angle);
        const auto ridged = [&](const Dual<2> offset, const float spacing, const Dual<2> left) {
            const Dual<2> width = left * (0.5F * breadth * spacing);
            const Dual<2> radius = length(gradient(offset)) * 0.5F;
            const auto integrated = [&] {
                const Dual<2> middle = (max(offset - radius, -width) + min(offset + radius, width)) * 0.5F;
                const Dual<2> span = min(min(width, radius), (width + radius - abs(offset)) * 0.5F);
                const Dual<2> share = radius.value > 0.0F ? span / radius : Dual<2>(1.0F);
                const Dual<2> section = 1.0F - (squared(middle) + squared(span) * (1.0F / 3.0F)) / squared(width);
                return max(section, 0.0F) * share * frequency_clamp(pixel / spacing);
            };
            return width.value > 0.0F && metal::abs(offset.value) < width.value + radius.value ? integrated() : Dual<2>();
        };
        const auto unresolved = [&](const Dual<2> offset, const float spacing, const float gap, const float level) {
            return hidden(offset, (16.0F / 3.0F) * level * level / (breadth * spacing * gap), frequency_clamp(pixel / spacing));
        };
        const Branch trunk{along, across, ridged(across, pitch, 1.0F - taper), unresolved(across, pitch, pitch, 1.0F), extent, pitch, branch(front.parent, as_type<uint>(int(stem)))};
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
            const Dual<2> longest = max(parent.length - index * parent.pitch, 0.0F) * (reach * (1.0F - variety * draw.y));
            const float spacing = lesser.x * parent.pitch;
            const Dual<2> left = out.value < longest.value ? 1.0F - out / longest : Dual<2>();
            const Dual<2> ridge = ridged(offset, spacing, left) * lesser.y;
            return Branch{out, offset, max(parent.ridge, ridge), parent.hidden + unresolved(offset, spacing, parent.pitch, lesser.y), longest, ratio * parent.pitch, words.x};
        });
        const float dusted = metal::saturate(rime * uneven(held.site.point, 0.25F * pitch, brownian, brownian, pixel, branch(growth.seed, 9U)));
        const float feathered = metal::mix(0.5F * breadth, metal::smoothstep(0.0F, 0.5F, grown.ridge.value), frequency_clamp(pixel / pitch));
        const Dual<2> thin = 1.0F - taper * thinning;
        const float stopped = turned * thin.value;
        const material_constituent host = material_constituent::of(held.surface);
        const float body = held.surface.thickness * held.surface.transmission.a;
        const auto seen_through = [&] {
            constexpr float densest = 1.0F - 0x1p-10F;
            const float returned = metal::min(stopped, densest);
            const float returning = returned / ((1.0F - returned) * held.surface.thickness);
            const auto rimed = host.attenuating(float3(host.absorption) + 0.5F * returning * kubelka_munk_ratio(float3(color)), float3(returning / shading::two_stream_scattering), 0.0F);
            return with<&material_constituent::ior>(rimed, ior).filling(with<&metal_surface_properties::roughness>(held.surface, roughness), held.surface.thickness);
        };
        const auto crystal = body > 0.0F ? seen_through() : phase_mixed(held.surface, with<&metal_surface_properties::ior>(dielectric_surface(float3(color), roughness), ior), stopped);
        return held.replaced(crystal, front.covered * (1.0F - (1.0F - dusted) * (1.0F - feathered)), held.constituent).raised((grown.ridge + grown.hidden) * thin * (height * front.covered));
    };
    return metal::min3(hours, growth.sites.spacing, growth.sites.speed) > 0.0F ? crystallized() : held;
}

#endif
