#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/organic/leaf.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_litter_kinds = 4, material_litter_blades = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_litter_kind {
    material_constituent body;
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces made of it, against those of the other kinds");
} material_litter_kind;

typedef struct ROLE(wear, 0.5F) material_litter {
    material_litter_kind kinds MEANING("Matter of the pieces, as green, yellow and brown leaves")[material_litter_kinds];
    float share PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Area the pieces would take side by side over that of the ground, those that overlap leaving some of it bare") USUAL(0.05F, 4.0F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Length of the longest piece") USUAL(0.005F, 0.3F);
    float least PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Length of the shortest over that of the longest") USUAL(0.3F, 0.8F);
    float width PARAMETER(parameter_unit_one, 0.005F, 1.0F, "Greatest width of a piece over its length") USUAL(0.02F, 0.7F);
    float widest PARAMETER(parameter_unit_one, 0.05F, 0.95F, "Place of that width over the length") USUAL(0.2F, 0.6F);
    float slimness PARAMETER(parameter_unit_one, 0.05F, 4.0F, "Blunt ends near 0, round ones below 1, drawn-out ones above") USUAL(0.1F, 1.5F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest sideways bend over the length") USUAL(0.0F, 0.4F);
    float lift PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Largest height of a tip above its foot, over the length") USUAL(0.02F, 1.0F);
    float cup PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Height of the margins above the rib over the width, -0.5 for a round stick") USUAL(-0.5F, 0.3F);
    float pile PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Height of the heap the pieces lie in") USUAL(0.001F, 0.03F);
    float draping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief beneath that a piece follows");
    uint32_t blades PARAMETER(parameter_unit_one, 1, material_litter_blades, "Pieces that spring from one foot, 1 for loose ones");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the pieces point in");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a piece from it");
    float clumping PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Sharpness of the places the pieces gather in, 0 spreading them evenly") USUAL(0.0F, 3.0F);
    float clump PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between those places, 0 for none") USUAL(0.1F, 2.0F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between pieces") USUAL(0.05F, 0.4F);
    float turning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of a piece that turned to a second kind, from its margins inward");
    float mottle PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Size of a place that turned") USUAL(0.002F, 0.03F);
    float rib PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of the rib over that of the piece") USUAL(0.0F, 0.1F);
    float veins PARAMETER(parameter_unit_one, 0.0F, 60.0F, "Side veins on each half of a piece") USUAL(5.0F, 14.0F);
    float crease PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of rib and veins") USUAL(0.0001F, 0.001F);
    uint32_t seed MEANING("Draw of the pieces");
    STAGE
} material_litter;

#ifdef __METAL_VERSION__

struct Litter_piece {
    Dual<2> rise;
    Dual<2> cover;
    float4 finish;
    float4 parts;
    uint name;
    uint kind;
    float support = 1.0F;

    [[gnu::always_inline]] auto mixed(const Litter_piece& other, const Dual<2> area, const Dual<2> shown) const -> Litter_piece {
        const Dual<2> share = shown / area;
        const Dual<2> part = with<&Dual<2>::variance>(share, share.value * (1.0F - share.value));
        const float before = support * (1.0F - share.value);
        const float after = other.support * share.value;
        const bool over = after > before;
        return {
            mix(rise, other.rise, part),
            area,
            metal::mix(finish, other.finish, share.value),
            metal::mix(parts, other.parts, share.value),
            over ? other.name : name,
            over ? other.kind : kind,
            metal::max(before, after)
        };
    }

    [[gnu::always_inline]] auto joined(const Litter_piece& other) const -> Litter_piece {
        const auto overlap = [&]() __attribute__((always_inline)) {
            const Dual<2> area = cover + other.cover * (1.0F - cover);
            const Dual<2> hidden = cover * coverage(other.rise - rise);
            return mixed(other, area, other.cover * (1.0F - hidden));
        };
        return other.cover.value <= FLT_EPSILON ? *this : cover.value > FLT_EPSILON ? overlap() : other;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_litter::operator()(const Surface_state substrate) const -> Surface_state {
    const Blade_profile profile{widest, slimness};
    const float4 weights = lanes_of<material_litter_kinds, float>([&](const int index) { return kinds[index].share; });
    const float4 roughness = lanes_of<material_litter_kinds, float>([&](const int index) { return kinds[index].body.roughness; });
    const auto palette = collected(
        [&](const uint index) {
            const auto body = kinds[index].body;
            return float4(metal::log(metal::max(float3(body.color), FLT_MIN)), body.relief);
        },
        metal::make_integer_sequence<uint, material_litter_kinds>{});
    const auto polished = [](const float3 color, const float rough) { return float4(color, rough * rough * (rough * rough)); };
    const float4 cumulative = lanes_of<material_litter_kinds, float>(
        [&](const int lane) { return unrolled<0, material_litter_kinds>(0.0F, [&](const int index, const float total) { return index <= lane ? total + weights[index] : total; }); });
    const float population = cumulative.w;
    const auto kind = [&](const float rank) { return uint(metal::dot(float3(cumulative.xyz <= metal::min(rank, 1.0F - FLT_EPSILON) * population), float3(1.0F))); };
    const Surface_location at = substrate.stock;
    const float pixel = at.footprint();
    const bool sprung = blades > 1U;
    const bool clumped = clumping * clump > 0.0F;
    const Dual<2> ground = substrate.height * (1.0F - draping);
    const Dual<2> strayed = turning * mottle > 0.0F ? ruggedness(at, mottle, metal::exp2(-brownian), branch(seed, 4U)) : Dual<2>();
    const metal::float2x2 screen(at.dx.xy, at.dy.xy);

    const auto piece = [&](const Litter_piece heap, const float2 offset, const float angle, const float extent, const uint name) __attribute__((always_inline)) -> Litter_piece {
        const auto axes = rotation(angle);
        const float2 point = offset * axes + float2(sprung ? 0.0F : 0.5F * extent, 0.0F);
        const float half_width = 0.5F * width * extent;
        const float far = metal::max(metal::abs(point.y) - half_width - bow * extent, metal::max(-point.x, point.x - extent));
        const auto outlined = [&]() __attribute__((always_inline)) {
            const float4 draw = unit_draws(pcg(uint4(name, seed, 1U, 0U)));
            const Blade_shape blade = profile({point.x, axes[0] * screen}, {point.y, axes[1] * screen}, extent, bow * extent * (2.0F * draw.x - 1.0F));
            const Dual<2> area = blade.area(half_width);
            const auto formed = [&]() __attribute__((always_inline)) {
                const Dual<2> net = rib > 0.0F ? blade.ribbing(rib * half_width, veins, 2.0F * (1.0F - widest), pixel) : Dual<2>();
                const float tip = lift * extent * draw.y;
                const Dual<2> across = squared(blade.beside / half_width);
                const Dual<2> bent = tip * blade.run * (2.0F - blade.run) + across * (2.0F * cup * half_width);
                const float4 shade = unit_draws(pcg(uint4(name, seed, 5U, 0U)));
                const Dual<2> fade = saturate(turning * (2.0F * shade.w + 0.5F * (strayed - 1.0F) + across));
                const Dual<2> withered = fade * (fade * (3.0F - 2.0F * fade));
                const uint first = kind(shade.x);
                const uint last = kind(shade.y);
                const Dual<2> rise = bent + pile * draw.z - net * crease + mix(Dual<2>(palette[first].w), Dual<2>(palette[last].w), withered);
                const Dual<2> cover = area * coverage(ground - rise);
                const auto shown = [&]() __attribute__((always_inline)) {
                    const uint4 indices = lanes_of<material_litter_kinds, uint>([](const int index) { return uint(index); });
                    const float4 parts = metal::mix(float4(indices == first), float4(indices == last), withered.value);
                    const float standard = metal::sqrt(-2.0F * metal::log(shade.z)) * metal::cospi(2.0F * draw.w);
                    const float3 tissue = metal::mix(palette[first].xyz, palette[last].xyz, withered.value);
                    const float3 tone = metal::saturate(metal::exp(tissue + variety * (standard - 0.5F * variety)));
                    const float4 finish = polished(metal::mix(tone, metal::sqrt(tone), net.value), metal::dot(roughness, parts));
                    return heap.joined({rise, cover, finish, parts, name, 1U + (withered.value > 0.5F ? last : first)});
                };
                return cover.value > FLT_EPSILON ? shown() : heap;
            };
            return area.value > FLT_EPSILON ? formed() : heap;
        };
        return far < pixel ? outlined() : heap;
    };

    const auto gathered = [&](const float2 place) {
        const float4 broad = gradient_noise<float4>(float3(place / clump, 0.0F), branch(seed, 2U));
        const float4 narrow = gradient_noise<float4>(float3(3.0F * place / clump, 1.0F), branch(seed, 3U));
        return Dual<2>(broad.w + 0.5F * narrow.w, (broad.xy + 1.5F * narrow.xy) * screen / clump) * (clumping / noise_deviation);
    };

    const auto accumulate_litter = [&](const Litter_piece heap, const Boolean_element<2> plant, const bool rooted_at_base) __attribute__((always_inline)) {
        const uint4 words = pcg(plant.words + 1U);
        const float4 draw = unit_draws(words);
        const float2 offset = plant.local.value() * plant.radius;
        const bool standing = !clumped || normal_quantile(draw.x) < gathered(at.point.xy - offset).value;
        const auto loose = [&] { return piece(heap, offset, direction + disorder * (2.0F * draw.y - 1.0F), 2.0F * plant.radius, words.w); };
        const auto rooted = [&] {
            struct Fan {
                Litter_piece top;
                uint mask;
            };
            const uint count = Steps<material_litter_blades>(blades).count;
            const float step = 2.0F * disorder / float(blades);
            const float distance = metal::length(offset);
            const auto reached = [&] {
                const float side = (bow + 0.5F * width) * plant.radius + pixel;
                const float arc = distance * distance > side * side + pixel * pixel ? metal::asin(side / distance) : metal::acos(-pixel / distance);
                const float2 local = offset * rotation(direction);
                const float3 axis = metal::precise::atan2(local.y, local.x) + disorder + float3(-math_tau, 0.0F, math_tau);
                const auto before = [&](const float3 limits) {
                    const uint3 ends = uint3(metal::clamp(limits, 0.0F, float(count)));
                    return metal::select(uint3(0U), uint3(~0U) >> (uint(material_litter_blades) - metal::max(ends, 1U)), ends > 0U);
                };
                const uint3 spans = before(metal::floor((axis + arc) / step) + 1.0F) & ~before(metal::ceil((axis - arc) / step) - 1.0F);
                return spans.x | spans.y | spans.z;
            };
            const uint active = step > FLT_EPSILON && distance > pixel ? reached() : ~0U >> (uint(material_litter_blades) - count);
            const auto next = [&](const uint, const Fan so) -> Fan {
                const uint index = metal::ctz(so.mask);
                const uint4 own = pcg(uint4(words.w, index, 3U, 0U));
                const float4 chance = unit_draws(own);
                const float angle = direction - disorder + step * (float(index) + chance.x);
                return {piece(so.top, offset, angle, plant.radius * metal::mix(least, 1.0F, chance.y), own.w), so.mask & (so.mask - 1U)};
            };
            return fold(Steps<material_litter_blades>(metal::popcount(active)), Fan{heap, active}, next).top;
        };
        return !standing ? heap : rooted_at_base ? rooted() : loose();
    };

    const auto strewn_over = [&] {
        const float mean_square = (1.0F + least + least * least) / 3.0F;
        const float size = sprung ? 2.0F * length : length;
        const float portion = profile.mean_width() * width * (sprung ? float(blades) * mean_square : 4.0F) * M_1_PI_F;
        const float crowd = safe_div(share, portion) * (clumped ? 2.0F : 1.0F);
        const float mean_area = sprung ? 1.0F : mean_square;
        const float reach = sprung ? metal::length(float2(1.0F, bow + 0.5F * width)) : metal::max(metal::length(float2(1.0F, width)), 2.0F * bow + width);
        const uint visits = sprung ? boolean_layer_visits : boolean_visits;
        const uint side = 1U + Steps<boolean_visits>(metal::ceil((reach + M_SQRT2_F * width * (sprung ? 0.5F : 1.0F)) / Boolean_model::cell_width)).count;
        const uint cells = side * side;
        const uint levels = metal::max(1U, metal::min(Steps<Boolean_model::most_levels>(metal::ceil(crowd / mean_area)).count, visits / (2U * cells + 2U)));
        const uint members = metal::min(boolean_members, (visits / levels - 2U) / cells);
        const float resolved = metal::min(crowd, float(members * levels) * Boolean_model::disc * mean_area);
        const float seen = frequency_clamp(pixel / (length * width));
        const auto laid = [&](const Litter_piece top) {
            const auto channels = unrolled<0, material_litter_kinds>(metal::float2x4(0.0F), [&](const int index, const metal::float2x4 sum) {
                const auto body = kinds[index].body;
                return sum + metal::float2x4(float4(body.free_path, body.scattering), float4(body.ior, body.metalness, body.relief, body.hardness)) * top.parts[index];
            });
            const material_constituent matter{top.finish.rgb, channels[0].xyz, channels[0].w, metal::sqrt(metal::sqrt(top.finish.w)), channels[1].x, channels[1].y, channels[1].z, channels[1].w};
            const Surface_state leaf = substrate.raised(top.rise - ground).with<&Surface_state::surface>(matter.surface());
            const Surface_state face = covered(substrate, leaf, top.cover);
            const float ground_area = (1.0F - top.cover.value) * substrate.surface.opacity;
            const float piece_area = top.cover.value * top.support * leaf.surface.opacity;
            const uint element = substrate.element != 0U && top.name != 0U ? branch(substrate.element, top.name) : top.name;
            return piece_area > ground_area ? face.with<&Surface_state::element, &Surface_state::constituent>(element, top.kind) : face;
        };
        const auto individual = [&] {
            const Boolean_model law{.share = resolved, .size = size, .least = sprung ? 1.0F : least, .ratio = 1.0F, .levels = levels, .stray = reach - 1.0F};
            const auto merge = [](const Litter_piece so, const Litter_piece drawn, const Boolean_level) { return so.joined(drawn); };
            const auto rooted = [&](const Litter_piece heap, const Boolean_element<2> plant) { return accumulate_litter(heap, plant, true); };
            const auto loose = [&](const Litter_piece heap, const Boolean_element<2> plant) { return accumulate_litter(heap, plant, false); };
            return sprung ? boolean_fold<2, boolean_layer_visits>(law, at, seed, Litter_piece{}, rooted, merge) : boolean_fold<2>(law, at, seed, Litter_piece{}, loose, merge);
        };
        const auto distant = [&](const float amount) {
            const float4 parts = weights / population;
            const float4 finish =
                unrolled<0, material_litter_kinds>(float4(0.0F), [&](const int index, const float4 sum) { return sum + polished(float3(kinds[index].body.color), roughness[index]) * parts[index]; });
            const auto clustered = [&] {
                const Dual<2> density = gathered(at.point.xy);
                const float rate = M_SQRT1_2_F * M_2_SQRTPI_F * metal::exp(-0.5F * density.value * density.value);
                return density.mapped(2.0F * normal_survival(-density.value), rate, -density.value * rate);
            };
            const Dual<2> count = clumped ? clustered() * amount : Dual<2>(amount);
            const float open = metal::exp(-count.value);
            const Dual<2> hiding = count.mapped(shading::removed_share(count.value, open), open, -open);
            const float steepness = (lift * lift + 16.0F * cup * cup) / 3.0F;
            const float mean_length = length * (1.0F + least) * (1.0F + least * least) / (4.0F * mean_square);
            const float height =
                0.5F * pile + mean_length * (lift + width * cup) / 3.0F + metal::dot(parts, lanes_of<material_litter_kinds, float>([&](const int index) { return kinds[index].body.relief; }));
            return Litter_piece{height + at.hidden(steepness), hiding, finish, parts, 0U, 0U};
        };
        const Litter_piece pieces = seen > 0.0F ? individual() : Litter_piece{};
        const Litter_piece drawn = resolved < crowd && seen > 0.0F ? distant(share * (1.0F - resolved / crowd)).joined(pieces) : pieces;
        const auto integrated = [&] {
            const Litter_piece mean = distant(share);
            const Dual<2> area = mix(mean.cover, drawn.cover, seen);
            return area.value > 0.0F ? mean.mixed(drawn, area, drawn.cover * seen) : Litter_piece{};
        };
        const Litter_piece heap = seen < 1.0F ? integrated() : drawn;
        return heap.cover.value > 0.0F ? laid(heap) : substrate;
    };
    return share * length * width * population > 0.0F ? strewn_over() : substrate;
}

#endif
