#pragma once

#include "deposits.h"
#include "fronts.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_frost_orders = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.2F) SUBJECT(age) material_frost {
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
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its cover lost by the tips");
    material_deposit matter MEANING("Its ice, which hides the more of the face the higher a stem rises at its nucleus");
    STAGE
} material_frost;

typedef struct ROLE(wear, 0.2F) SUBJECT(age) material_frost_damage {
    float frosts PARAMETER(parameter_unit_one, 0.0F, 366.0F, "Days a year that freeze and thaw it while wet") USUAL(0.0F, 100.0F);
    float years PARAMETER(parameter_unit_year, 0.0F, 10000.0F, "Time it stood in them, a face opened later having had less") USUAL(0.0F, 300.0F);
    float endurance PARAMETER(parameter_unit_one, 1.0F, 100000.0F, "Frosts after which half of a soaked face with no hardness has scaled once") USUAL(5.0F, 200.0F);
    float critical PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fill of the pores past which ice has no room to grow in, 0.917 by the volume of ice and lower where water moves slowly")
        USUAL(0.7F, 0.95F);
    float arris PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from an edge or a joint over which frost enters from two sides") USUAL(0.002F, 0.03F);
    float face PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How readily an open face scales against such an edge, 1 for alike") USUAL(0.1F, 1.0F);
    float breadth PARAMETER(parameter_unit_meter, 0.0005F, 1.0F, "Width of the largest scales") USUAL(0.005F, 0.08F);
    float least PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Width of the smallest over that of the largest");
    float thickness PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Thickness of a scale over its width") USUAL(0.05F, 0.25F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the outline of a scale strays, over its radius") USUAL(0.1F, 0.5F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the fresh break");
    float softening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its hardness the ground under a scale lost to fine cracks") USUAL(0.0F, 0.6F);
    float crumbs PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what broke off that lies loose on the break until water takes it") USUAL(0.0F, 0.1F);
    uint32_t seed SEED("Draw of the scales");
    WEAR
} material_frost_damage;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CRYSTALS]

inline auto material_frost::operator()(const Surface_state held) const -> Surface_state {
    constexpr float densest = 1.0F - 0x1p-10F;
    constexpr float hours_a_year = 8766.0F;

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
        const float dusted = metal::saturate(rime * uneven(held.site, 0.25F * pitch, 0.5F, branch(growth.seed, 9U)).value);
        const float feathered = metal::mix(0.5F * breadth, metal::smoothstep(0.0F, 0.5F, grown.ridge.value), frequency_clamp(pixel / pitch));
        const Dual<2> thin = 1.0F - taper * thinning;
        const float returned = height * matter.scattering;
        const material_tone tone = matter.tone({height, front.age.value / hours_a_year, {}, 0.0F});
        const float3 color(tone.color);
        const float stopped = metal::min(returned / (1.0F + returned) * thin.value, densest);
        const float returning = stopped / (1.0F - stopped);
        const auto iced = with<&metal_surface_properties::ior, &metal_surface_properties::roughness>(held.surface, matter.ior, tone.roughness);
        const auto seen_through = [&] {
            const material_constituent host = material_constituent::of(held.surface);
            const float back = returning / held.surface.thickness;
            const auto rimed = host.attenuating(float3(host.absorption) + 0.5F * back * kubelka_munk_ratio(color), float3(back / shading::two_stream_scattering), 0.0F);
            return with<&material_constituent::ior>(rimed, matter.ior).filling(iced, held.surface.thickness);
        };
        const auto sheeted = [&] { return shading::lit_through(iced, laid_over(shading::layer_light(Pigment::from(color, returning)), shading::sheet_light(held.surface))); };
        const auto solid = [&] {
            const auto ice = with<&metal_surface_properties::ior, &metal_surface_properties::opacity, &metal_surface_properties::fuzz>(
                dielectric_surface(color, tone.roughness), matter.ior, held.surface.opacity, float4(color, matter.fuzz));
            return phase_mixed(held.surface, ice, stopped);
        };
        const auto crystal = held.surface.thickness * held.surface.transmission.a > 0.0F ? seen_through() : held.surface.thin_wall > 0.0F ? sheeted() : solid();
        return held.replaced(crystal, front.covered * (1.0F - (1.0F - dusted) * (1.0F - feathered)), held.constituent, matter.porosity)
            .raised((grown.ridge + grown.hidden) * thin * (height * front.covered));
    };
    return metal::min3(hours, growth.sites.spacing, growth.sites.speed) > 0.0F ? crystallized() : held;
}

// --- [DAMAGE]

[[gnu::always_inline]] inline auto material_frost_damage::lost(const Surface_state held) const -> Dual<2> {
    constexpr float most_scales = 4.0F;
    const float scaled = metal::min(M_LN2_F * frosts * metal::min(years, held.age) / endurance, most_scales);
    const float soaked = metal::saturate(safe_div(held.moisture.value - critical, 1.0F - critical));
    const float inward = metal::max(metal::min(-held.edge.value, held.boundary_distance), 0.0F);
    const float cornered = metal::exp(-safe_div(inward, arris, INFINITY));
    const float open = soaked * metal::saturate(1.0F - held.hardness.value) * metal::mix(face, 1.0F, cornered);
    const auto burst = [&] {
        const Dual<2> stray = raggedness > 0.0F ? raggedness * rough(held.stock, breadth, brownian, branch(seed, 1U)) : Dual<2>();
        const auto broken = [&](const Dual<2> depth, const Boolean_element<2> scale) {
            const Dual<2> inside = (1.0F + stray - length(scale.local)) * scale.radius;
            return scale.draw.z < open ? depth + max(min(inside, 2.0F * thickness * scale.radius), 0.0F) : depth;
        };
        return boolean_fold<2>(Boolean_model{.share = scaled, .size = breadth, .least = least, .stray = raggedness},
            held.stock,
            seed,
            Dual<2>(),
            broken,
            [&](const Dual<2> before, const Dual<2> drawn, const Boolean_level sieve) {
                return before + drawn * sieve.seen + 2.0F * thickness * sieve.radius * open * sieve.share * (1.0F - sieve.seen);
            });
    };
    return metal::min(scaled, open) > 0.0F ? burst() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_frost_damage::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const float bared = metal::saturate(safe_div(taken.value, 0.25F * thickness * least * breadth));
    const Dual<2> left = max(taken.without_unresolved_variance() * crumbs - held.surroundings.worn, 0.0F);
    const auto broken = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
        held.surface, metal::mix(held.surface.roughness, metal::max(roughness, held.surface.roughness), bared), metal::mix(held.surface.diffuse_roughness, 1.0F, bared));
    return held.with<&Surface_state::surface, &Surface_state::hardness, &Surface_state::deposit>(broken, held.hardness * (1.0F - softening * bared), held.deposit * (1.0F - bared))
        .strewn(left, broken);
}

#endif
