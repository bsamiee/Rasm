#pragma once

#include "../../shading/pigment.h"
#include "../structure/solids.h"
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
    uint32_t orders PARAMETER(parameter_unit_one, 1, material_frost_orders, "Orders of branches, a bare stem at 1");
    float rime PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face between branches under fine rime");
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a stem above the face") USUAL(0.0001F, 0.002F);
    simd_float4 color COLOR("Color of the light a crystal turns back, linear Rec.709, and the share of the light it turns back at its nucleus");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that cover lost by the tips");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of a crystal");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a crystal's faces");
    STAGE
} material_frost;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sublimed(const material_frost frost, const metal_surface_properties host, const float turned) -> metal_surface_properties {
    const auto diffusing = [&] {
        const material_medium body = medium_in(host);
        const float3 scattering(turned / ((1.0F - turned) * transport_share * host.thickness));
        const float3 absorption = float3(body.absorption) + 0.5F * transport_share * scattering * absorption_ratio(frost.color.rgb);
        return filled(matte(host, frost.roughness), {absorption, scattering, 0.0F, frost.ior, body.dispersion}, host.thickness);
    };
    auto opaque = dielectric_surface(frost.color.rgb, frost.roughness);
    opaque.ior = frost.ior;
    return host.transmission.a > 0.0F && host.thickness > 0.0F ? diffusing() : phase_mixed(host, opaque, turned);
}

inline auto material_frost::operator()(const Surface_state held) const -> Surface_state {
    struct Branch {
        Dual<2> along;
        Dual<2> across;
        Dual<2> ridge;
        float length;
        float pitch;
        uint name;
    };

    constexpr float densest = 1.0F - 0x1p-10F;
    constexpr float2 shortening(0.35F, 1.0F);
    constexpr float2 jitter(0.35F, 0.65F);
    constexpr float2 lessening(0.7F, 0.6F);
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
            const Dual<2> fall = across * (1.0F / metal::max(0.5F * breadth * spacing * metal::saturate(left), FLT_MIN));
            return max(1.0F - fall * fall, 0.0F) * noise_visibility(pixel / spacing);
        };
        const Dual<2> along = plane_axis(at, heading);
        const Dual<2> across = plane_axis(at, float2(-heading.y, heading.x));
        const float extent = metal::max(front.depth.value + distance, FLT_MIN);
        const Branch trunk{along, across, ridged(across, pitch, 1.0F - along.value / extent), extent, pitch, pcg(uint3(front.parent, as_type<uint>(int(stem)), 0U)).x};
        const Branch grown = fold(Steps<material_frost_orders - 1>(metal::max(orders, 1U) - 1U), trunk, [&](const uint step, const Branch parent) {
            const float2 lesser = metal::powr(lessening, float(step + 1U));
            const float hand = metal::copysign(1.0F, parent.across.value);
            const Dual<2> beside = parent.across * hand;
            const Dual<2> root = (parent.along - beside * (lean.x / lean.y)) * (1.0F / parent.pitch) + 0.25F * (1.0F - hand);
            const float index = metal::floor(root.value);
            const uint4 words = pcg(uint4(parent.name, as_type<uint>(int(index)), uint(hand > 0.0F), step));
            const float2 draw = unit_draws(words).yz;
            const Dual<2> offset = (root - index - metal::mix(jitter.x, jitter.y, draw.x)) * (parent.pitch * lean.y);
            const Dual<2> out = beside * (1.0F / lean.y);
            const float longest = reach * metal::max(parent.length - index * parent.pitch, 0.0F) * metal::mix(shortening.x, shortening.y, draw.y);
            const Dual<2> ridge = ridged(offset, lesser.x * parent.pitch, 1.0F - out.value / metal::max(longest, FLT_MIN)) * lesser.y;
            return Branch{out, offset, max(parent.ridge, ridge), longest, ratio * parent.pitch, words.x};
        });
        const float inside = front.covered.value;
        const float dusted = metal::saturate(rime * uneven(held.site.point, 0.25F * pitch, 0.4F, 0.4F, pixel, branch(growth.seed, 9U)));
        const float feathered = metal::mix(0.5F * breadth, metal::smoothstep(0.0F, 0.5F, grown.ridge.value), noise_visibility(pixel / pitch));
        const Dual<2> thin = saturate(along * (1.0F / extent)) * -thinning + 1.0F;
        return held.replaced(sublimed(*this, held.surface, metal::min(color.a * thin.value, densest)), inside * (1.0F - (1.0F - dusted) * (1.0F - feathered)), held.constituent)
            .raised(grown.ridge * thin * (height * inside));
    };
    return hours > 0.0F ? crystallized() : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_frost material_frost_window = {.growth = {.spacing = 0.11F, .delay = 1.5F, .speed = 0.03F, .speed_spread = 0.6F, .raggedness = 0.1F, .grain = 0.05F, .seed = 15U, .generations = 1U}, .hours = 12.0F, .stems = 7.0F, .curl = 9.0F, .pitch = 0.0034F, .angle = 0.85F, .reach = 0.42F, .ratio = 0.27F, .breadth = 0.75F, .orders = 3U, .rime = 0.17F, .height = 0.0004F, .color = {0.90F, 0.94F, 0.97F, 0.92F}, .thinning = 0.45F, .ior = 1.3098F, .roughness = 0.55F};

PRESET material_frost material_frost_hoar = {.growth = {.spacing = 0.012F, .delay = 2.0F, .speed = 0.0012F, .speed_spread = 1.0F, .raggedness = 0.15F, .grain = 0.006F, .seed = 16U, .generations = 2U}, .hours = 9.0F, .stems = 6.0F, .pitch = 0.0009F, .angle = 1.0472F, .reach = 0.5F, .ratio = 0.35F, .breadth = 0.6F, .orders = 2U, .rime = 0.09F, .height = 0.0006F, .color = {0.90F, 0.94F, 0.97F, 0.8F}, .thinning = 0.3F, .ior = 1.3098F, .roughness = 0.4F};
