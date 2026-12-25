#pragma once

#include "../../shading/pigment.h"
#include "../structure/solids.h"
#include "fronts.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_frost_orders = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_frost {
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
    simd_float4 color MEANING("Color of the light a crystal turns back, linear Rec.709, and the share of the light it turns back at its nucleus");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that cover lost by the tips");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of a crystal");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a crystal's faces");
    STAGE
} material_frost;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_frost::operator()(const Surface_state held) const -> Surface_state {
    struct Branch {
        Dual<2> along;
        Dual<2> across;
        Dual<2> ridge;
        float length;
        float pitch;
        uint name;
    };

    const auto sublimed = [&](const float turned) {
        const auto diffusing = [&] {
            const float3 scattering(turned / ((1.0F - turned) * transport_share * held.surface.thickness));
            const material_medium host = medium_in(held.surface);
            const material_medium crystal{float3(host.absorption) + 0.5F * transport_share * scattering * absorption_ratio(color.rgb), scattering, 0.0F, ior, host.dispersion};
            return filled(matte(held.surface, roughness), crystal, held.surface.thickness);
        };
        auto opaque = dielectric_surface(color.rgb, roughness);
        opaque.ior = ior;
        return held.surface.transmission.a > 0.0F && held.surface.thickness > 0.0F ? diffusing() : phase_mixed(held.surface, opaque, turned);
    };
    const auto crystallized = [&] {
        constexpr float densest = 1.0F - 0x1p-10F;
        const Front front = growth(held, hours);
        const float pixel = held.site.footprint();
        const float distance = metal::length(front.offset);
        const float sector = math_tau / stems;
        const float bowed = curl * distance * (2.0F * front.draws.x - 1.0F);
        const float angle_at = metal::precise::atan2(front.offset.y, front.offset.x) + bowed - front.draws.y * math_tau;
        const float stem = metal::rint(angle_at / sector);
        const uint name = pcg(uint3(front.parent, as_type<uint>(int(stem)), 0U)).x;
        const float2 heading = bearing(stem * sector + front.draws.y * math_tau - bowed);
        const auto measured = [&](const float2 axis) { return Dual<2>(metal::dot(front.offset, axis), float2(metal::dot(held.site.dx.xy, axis), metal::dot(held.site.dy.xy, axis))); };
        const auto ridged = [&](const Dual<2> across, const float width, const float level) {
            const Dual<2> fall = across * (1.0F / metal::max(width, FLT_MIN));
            const float seen = metal::saturate(width / metal::max(pixel, FLT_MIN));
            const float height_at = 1.0F - fall.value * fall.value;
            return height_at > 0.0F ? fall.mapped(level * height_at, -2.0F * level * fall.value) * metal::mix(0.4F, 1.0F, seen) : Dual<2>(0.0F);
        };
        const float extent = metal::max(front.depth.value + distance, FLT_MIN);
        const Dual<2> along = measured(heading);
        const Dual<2> across = measured(float2(-heading.y, heading.x));
        const Branch trunk{along, across, ridged(across, 0.5F * breadth * pitch * metal::saturate(1.0F - along.value / extent), 1.0F), extent, pitch, name};
        const Branch grown = fold(Steps<material_frost_orders - 1>(metal::max(orders, 1U) - 1U), trunk, [&](const uint step, const Branch parent) {
            const uint order = step + 1U;
            const float2 lean = bearing(angle);
            const float hand = metal::copysign(1.0F, parent.across.value);
            const Dual<2> beside = parent.across * hand;
            const Dual<2> root = (parent.along - beside * (lean.x / lean.y)) * (1.0F / parent.pitch) + (hand > 0.0F ? 0.0F : 0.5F);
            const float index = metal::floor(root.value);
            const uint key = pcg(uint4(parent.name, as_type<uint>(int(index)), uint(hand > 0.0F), order)).x;
            const float4 draw = unit_draws(pcg(uint4(key, 0U, 0U, 1U)));
            const Dual<2> offset = (root - index - metal::mix(0.35F, 0.65F, draw.x)) * (parent.pitch * lean.y);
            const Dual<2> out = beside * (1.0F / lean.y);
            const float left = metal::max(parent.length - index * parent.pitch, 0.0F);
            const float longest = reach * left * metal::mix(0.35F, 1.0F, draw.y);
            const float width = 0.5F * breadth * parent.pitch * metal::exp2(-0.5F * float(order)) * metal::saturate(1.0F - out.value / metal::max(longest, FLT_MIN));
            const Dual<2> ridge = ridged(offset, width, metal::exp2(-0.7F * float(order)));
            return Branch{out, offset, max(parent.ridge, ridge), longest, ratio * parent.pitch, key};
        });
        const float inside = front.covered.value;
        const float seen = noise_visibility(pixel / pitch);
        const float dusted = metal::saturate(rime * (0.6F + 0.4F * wander(held.site.point, 0.25F * pitch, 0.4F, 1.0F, pixel, branch(growth.seed, 9U)).shift.x));
        const float feathered = metal::mix(0.5F * breadth, metal::smoothstep(0.0F, 0.5F, grown.ridge.value), seen);
        const Dual<2> thin = saturate(along * (1.0F / extent)) * -thinning + 1.0F;
        const float share = inside * (1.0F - (1.0F - dusted) * (1.0F - feathered));
        return held.replaced(sublimed(metal::min(color.a * thin.value, densest)), share, held.constituent).raised(grown.ridge * thin * (height * inside * seen));
    };
    return hours > 0.0F ? crystallized() : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_frost material_frost_window = {.growth = {.spacing = 0.11F, .delay = 1.5F, .speed = 0.03F, .speed_spread = 0.6F, .raggedness = 0.1F, .grain = 0.05F, .seed = 15U, .generations = 1U}, .hours = 12.0F, .stems = 7.0F, .curl = 9.0F, .pitch = 0.0034F, .angle = 0.85F, .reach = 0.42F, .ratio = 0.27F, .breadth = 0.75F, .orders = 3U, .rime = 0.28F, .height = 0.0004F, .color = {0.90F, 0.94F, 0.97F, 0.92F}, .thinning = 0.45F, .ior = 1.3098F, .roughness = 0.55F};

PRESET material_frost material_frost_hoar = {.growth = {.spacing = 0.012F, .delay = 2.0F, .speed = 0.0012F, .speed_spread = 1.0F, .raggedness = 0.15F, .grain = 0.006F, .seed = 16U, .generations = 2U}, .hours = 9.0F, .stems = 6.0F, .pitch = 0.0009F, .angle = 1.0472F, .reach = 0.5F, .ratio = 0.35F, .breadth = 0.6F, .orders = 2U, .rime = 0.15F, .height = 0.0006F, .color = {0.90F, 0.94F, 0.97F, 0.8F}, .thinning = 0.3F, .ior = 1.3098F, .roughness = 0.4F};
