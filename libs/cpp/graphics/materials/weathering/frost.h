#pragma once

#include "data/parameters/parameter.h"
#include "deposits.h"
#include "fronts.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_frost_orders = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.2F) SUBJECT(age) material_frost {
    material_fronts growth MEANING("Nuclei and the reach of their crystals, the dose being hours of frost");
    float hours PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Hours of frost, 0 for none");
    float stems PARAMETER(parameter_unit_one, 1.0F, 12.0F, "Stems leaving a nucleus or one grain of a line");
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
    material_nucleation_sites fog MEANING("Grains of fog freezing in the space between crystals, none at zero spacing");
    float margin PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Width of the strip kept clear of fog around each crystal, over its diameter. Narrower in damper air") USUAL(0.0F, 3.0F);
    float grain_height PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of a grain of frozen fog at its crown");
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
    float draining PARAMETER(parameter_unit_meter,
        0.0F,
        1.0F,
        "Distance into a piece from which a mortar weaker than it draws the water out, the more the weaker it is. Beside mortar as strong the water stays and leaves through the piece")
        USUAL(0.01F, 0.1F);
    float face PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How readily an open face scales against such an edge, 1 for alike") USUAL(0.1F, 1.0F);
    float breadth PARAMETER(parameter_unit_meter, 0.0005F, 1.0F, "Width of the largest scales") USUAL(0.005F, 0.08F);
    float least PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Width of the smallest over that of the largest");
    float thickness PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Thickness of a scale over its width") USUAL(0.05F, 0.25F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the outline of a scale strays, over its radius") USUAL(0.1F, 0.5F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the fresh break");
    float softening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its hardness the ground under a scale lost to fine cracks") USUAL(0.0F, 0.6F);
    float crumbs PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what broke off that lies loose on the break until water takes it") USUAL(0.0F, 0.1F);
    uint32_t seed SEED("Draw of the scales");
    MARKS
} material_frost_damage;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CRYSTALS]

[[gnu::always_inline]] inline auto material_frost::operator()(const Surface_state held) const -> Surface_state {
    constexpr float densest = 1.0F - 0x1p-10F;
    constexpr float hours_a_year = 8766.0F;
    constexpr float thinnest = 1.0e-6F;

    struct Branch {
        Dual<2> along;
        Dual<2> across;
        Dual<2> ridge;
        Dual<2> hidden;
        Dual<2> length;
        float pitch;
        uint name;
    };

    const auto crystallized = [&]() __attribute__((always_inline)) {
        const Front front = growth(held, hours);
        const float pixel = held.site.footprint();
        const auto radial = [&]() __attribute__((always_inline)) -> Branch {
            const Dual<2> distance = length(front.offset);
            const Dual<2> turn = math_tau * front.draws.y - curl * distance * (2.0F * front.draws.x - 1.0F);
            const float count = metal::max(metal::rint(stems), 1.0F);
            const float stem = distance.value > 0.0F ? metal::rint((metal::precise::atan2(front.offset[1].value, front.offset[0].value) - turn.value) * count / math_tau) : 0.0F;
            const float2 heading = bearing(stem * math_tau / count + turn.value);
            const Dual<2> cosine = turn.mapped(heading.x, -heading.y, -heading.x);
            const Dual<2> sine = turn.mapped(heading.y, heading.x, -heading.y);
            const Dual<2> along = front.offset[0] * cosine + front.offset[1] * sine;
            const Dual<2> across = front.offset[1] * cosine - front.offset[0] * sine;
            return {.along = along, .across = across, .length = max(front.depth + distance, pixel), .pitch = pitch, .name = branch(front.parent, uint(wrapped_index(int(stem), int(count))))};
        };
        const auto comb = [&]() __attribute__((always_inline)) -> Branch {
            const bool measured = growth.line.distance.stated();
            const Dual<2> path = measured ? growth.line.distance(held.site).without_unresolved_variance() : hours - front.age;
            const float2 slope = metric_relief(held.site, path).slope;
            const float rate = metal::length(slope);
            const float2 outward = safe_div(slope, float2(rate), float2(1.0F, 0.0F));
            const metal::float3x3 frame = surface_axes(held.site);
            const float3 normal = frame * float3(outward, 0.0F);
            const float3 tangent = frame * float3(-outward.y, outward.x, 0.0F);
            const float speed = safe_div(1.0F, rate, growth.sites.speed);
            const Dual<2> distance = max(path, 0.0F) * (measured ? 1.0F : speed);
            const int axis = highest_lane(metal::abs(tangent));
            const float foot = held.site.point[axis] - distance.value * normal[axis];
            const float gap = metal::max(2.0F * pitch, safe_div(growth.grain > 0.0F ? growth.grain : growth.sites.sizes.most, stems));
            const float row = metal::rint(foot / gap);
            const uint name = branch(growth.seed, as_type<uint>(int(row)));
            const float2 draw = unit_draws(name, uint(axis)).xy - 0.5F;
            const Dual<2> bend = distance * distance * (curl * draw.x);
            const float start = gap * disorder * draw.y;
            const float space = gap * (0.5F - disorder * metal::abs(draw.y));
            const Dual<2> across = held.site.along(tangent).mapped(foot - row * gap, tangent[axis]) - start - safe_div(bend * space, space + abs(bend));
            const Dual<2> left = measured ? front.depth : front.age * speed;
            return {.along = distance, .across = across, .length = max(distance + left, pixel), .pitch = pitch, .name = name};
        };
        const Branch stem = front.from_line ? comb() : radial();
        const Dual<2> taper = saturate(safe_div(stem.along, stem.length, Dual<2>(1.0F)));
        const float2 lean = bearing(angle);
        const auto ridged = [&](const Dual<2> offset, const float spacing, const Dual<2> left) __attribute__((always_inline)) {
            const Dual<2> width = left * (0.5F * breadth * spacing);
            return width.value > 0.0F ? crowned(2.0F)(offset / width).without_unresolved_variance() * frequency_clamp(pixel / spacing) : Dual<2>();
        };
        const auto unresolved = [&](const Dual<2> offset, const float spacing, const float gap, const float level) {
            return unresolved_slopes(offset, (16.0F / 3.0F) * level * level / (breadth * spacing * gap), frequency_clamp(pixel / spacing));
        };
        const Branch trunk = with<&Branch::ridge, &Branch::hidden>(stem, ridged(stem.across, pitch, 1.0F - taper), unresolved(stem.across, pitch, pitch, 1.0F));
        const Branch grown = fold(Steps<material_frost_orders - 1>(metal::max(orders, 1U) - 1U), trunk, [&](const uint step, const Branch& parent) __attribute__((always_inline)) {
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
        const auto frozen = [&]() __attribute__((always_inline)) {
            const Front grains = growth.within(fog, 10U)(held, hours);
            const float spread = 1.0F + 2.0F * margin;
            const Dual<2> outside = shape_coverage(front.depth + max(front.depth + front.radius, 0.0F) * (2.0F * margin));
            const float seen = front.size > 0.0F ? frequency_clamp(pixel / front.size) : 1.0F;
            const Dual<2> room = mix(powr(saturate(1.0F - front.covered), spread * spread), outside, seen);
            const Dual<2> inward = saturate(grains.depth / max(grains.depth + grains.radius, FLT_EPSILON));
            const Dual<2> crown = inward * (2.0F - inward);
            const Dual<2> share = min(room, 1.0F - front.covered) * grains.covered;
            return Dual_vector<2, 2>{{{share, share * crown * grain_height}}};
        };
        const auto mist = metal::min3(fog.sizes.most, fog.speed, grain_height) > 0.0F ? frozen() : Dual_vector<2, 2>{};
        const Dual<2> branches = front.covered * (1.0F - (1.0F - dusted) * (1.0F - feathered));
        const Dual<2> total = branches + mist[0];
        const float fraction = safe_div(mist[0].value, total.value);
        const float thickness = metal::mix(height, grain_height, fraction);
        const float returned = thickness * matter.scattering;
        const material_tone tone = matter.tone({thickness, front.age.value / hours_a_year, {}, 0.0F});
        const float3 color(tone.color);
        const float stopped = metal::min(returned / (1.0F + returned) * metal::mix(thin.value, 1.0F, fraction), densest);
        const float returning = stopped / (1.0F - stopped);
        const auto iced = with<&shading_surface_properties::ior, &shading_surface_properties::roughness>(held.surface, matter.ior, tone.roughness);
        const auto seen_through = [&]() __attribute__((always_inline)) {
            return suspended(iced, Clear_matter::of(iced), float3(returning / graphics::shading::two_stream_scattering), 0.5F * returning * kubelka_munk_ratio(color));
        };
        const auto sheeted = [&]() __attribute__((always_inline)) {
            return graphics::shading::lit_through(iced, laid_over(graphics::shading::layer_light(Pigment::from(color, returning)), graphics::shading::sheet_light(held.surface)));
        };
        const auto solid = [&]() __attribute__((always_inline)) { return shade_deposit(held.surface, matter, {safe_div(returning, matter.scattering), front.age.value / hours_a_year, {}, 0.0F}); };
        const auto crystal = held.surface.thickness * held.surface.transmission.a > 0.0F ? seen_through() : held.surface.thin_wall > 0.0F ? sheeted() : solid();
        const Dual<2> rise = ((grown.ridge + grown.hidden) * thin * height + thinnest) * front.covered + mist[1];
        const Dual<2> cover = total * (1.0F - held.surroundings.bared(rise.value));
        return held.strewn(max(rise - held.surroundings.worn, 0.0F), crystal, cover, matter.porosity);
    };
    return hours > 0.0F && growth.active() ? crystallized() : held;
}

// --- [DAMAGE]

[[gnu::always_inline]] inline auto material_frost_damage::lost(const Surface_state held) const -> Surface_loss {
    constexpr float most_scales = 4.0F;
    const float scaled = metal::min(M_LN2_F * frosts * metal::min(years, held.age) / endurance, most_scales);
    const bool pointed = held.unit.own.element != 0U && held.edge.value < 0.0F;
    const float mortar = held.gap_depth != 0.0F ? 0.0F : held.unit.mortar();
    const float drained = pointed ? metal::saturate(1.0F - mortar) * bordering(held, -held.edge, draining).value : 0.0F;
    const float soaked = metal::saturate(safe_div(held.moisture.value * (1.0F - drained) - critical, 1.0F - critical));
    const float inward = metal::max(metal::min(-held.edge.value, held.boundary_distance), 0.0F);
    const float cornered = metal::max(bordering(held, inward, arris).value, held.opened().value);
    const float open = soaked * metal::saturate(1.0F - held.hardness.value) * metal::mix(face, 1.0F, cornered);
    const auto burst = [&]() __attribute__((always_inline)) -> Surface_loss {
        struct Scaled {
            Dual<2> depth;
            float coverage;
        };

        const Dual<2> split = raggedness > 0.0F ? raggedness * rough(held.stock, breadth, brownian, branch(seed, 1U)) : Dual<2>();
        const Dual<2> grit = raggedness > 0.0F ? raggedness * rough(held.stock, breadth * thickness, brownian, branch(seed, 2U)) : Dual<2>();
        const auto broken = [&](const Scaled before, const Boolean_element<2>& scale) {
            const Dual<2> across = dot(scale.local, bearing(math_tau * scale.draw.y));
            const Dual<2> inside = 1.0F + split - length(scale.local);
            const Dual<2> ramp = saturate(inside / (thickness + 0.5F * saturate(0.5F + 0.5F * across)));
            const float loosened = metal::saturate(2.0F * open - scale.draw.z);
            const Dual<2> fracture = 1.0F - 0.5F * across + grit;
            const Dual<2> depth = ramp * max(fracture, 0.0F) * (2.0F * thickness * scale.radius * loosened);
            return Scaled{before.depth + depth, metal::max(before.coverage, shape_coverage(-inside).value * float(loosened > 0.0F))};
        };
        const Scaled found = boolean_fold<2>(Boolean_model{.share = scaled, .size = breadth, .least = least, .stray = raggedness},
            held.stock,
            seed,
            Scaled{},
            broken,
            [&](const Scaled& before, const Scaled drawn, const Boolean_level sieve) -> Scaled {
                const float touched = metal::saturate(2.0F * open);
                const float lift = metal::saturate(2.0F * open - 1.0F);
                const float mean = 0.5F * touched * touched + lift * (1.0F - 0.5F * lift);
                const float hidden = with<&Boolean_level::share>(sieve, touched * sieve.share).covered().value;
                return {
                    before.depth + drawn.depth * sieve.seen + 2.0F * thickness * sieve.radius * mean * sieve.share * (1.0F - sieve.seen),
                    before.coverage + (1.0F - before.coverage) * (drawn.coverage * sieve.seen + hidden)
                };
            });
        return {found.depth, found.coverage};
    };
    return metal::min(scaled, open) > 0.0F ? burst() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_frost_damage::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    const float bared = metal::saturate(safe_div(taken.here().value, 0.25F * thickness * least * breadth));
    const Dual<2> left = max(taken.depth.without_unresolved_variance() * crumbs - held.surroundings.worn, 0.0F);
    const auto broken = with<&shading_surface_properties::roughness, &shading_surface_properties::diffuse_roughness>(
        held.surface, metal::mix(held.surface.roughness, metal::max(roughness, held.surface.roughness), bared), metal::mix(held.surface.diffuse_roughness, 1.0F, bared));
    return held.with<&Surface_state::surface, &Surface_state::hardness, &Surface_state::deposit>(broken, held.hardness * (1.0F - softening * bared), held.deposit * (1.0F - bared))
        .strewn(left, broken);
}

#endif
