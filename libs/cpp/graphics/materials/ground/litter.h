#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_litter_kinds = 4 };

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
    uint32_t blades PARAMETER(parameter_unit_one, 1, 32, "Pieces that spring from one foot, 1 for loose ones");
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

#include "../../shading/gradient_noise.h"
#include "../../shading/strewing.h"
#include "../aggregates/packing.h"
#include "../structure/relief.h"

struct Litter_piece {
    Dual<2> rise = -INFINITY;
    Dual<2> cover = 0.0F;
    Dual<2> beside = 0.0F;
    float vein = 0.0F;
    uint name = 0U;
};

struct Litter_heap {
    Litter_piece top;
    Litter_piece under;

    auto with(const Litter_piece laid) const -> Litter_heap {
        return laid.cover.value <= 0.0F ? *this : laid.rise.value > top.rise.value ? Litter_heap{laid, top} : laid.rise.value > under.rise.value ? Litter_heap{top, laid} : *this;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_litter::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint beside_blades = 3U;
    constexpr float filled = 0.7F;
    constexpr float finest = 0x1p-10F;
    constexpr float swept_forward = 0.8F;
    constexpr float pale = 0.35F;
    constexpr float shaded = 0.3F;
    constexpr float straying = 0.35F;
    constexpr float fullest = 8.0F;
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const bool sprung = blades > 1U;
    const bool clumped = clumping * clump > 0.0F;
    const Dual<2> laid_on = held.height * draping;
    const Dual<2> strayed = mottle > 0.0F ? ruggedness(at, mottle, brownian, branch(seed, 4U)) : Dual<2>();

    const auto piece = [&](const Dual_vector<2, 2> stem, const float extent, const uint name) -> Litter_piece {
        const float4 draw = unit_draws(pcg(uint4(name, seed, 1U, 0U)));
        const float half_width = 0.5F * width * extent;
        const float far = metal::max(metal::abs(stem[1].value) - half_width - bow * extent, metal::max(-stem[0].value, stem[0].value - extent));
        const auto outlined = [&] {
            const Dual<2> run = min(max(stem[0] * (1.0F / extent), finest), 1.0F - finest);
            const Dual<2> across = stem[1] - run * run * (bow * extent * (2.0F * draw.x - 1.0F));
            const float2 ends = slimness * float2(1.0F, (1.0F - widest) / widest);
            const Dual<2> fullness = powr(run * (1.0F / widest), ends.x) * powr((1.0F - run) * (1.0F / (1.0F - widest)), ends.y);
            const Dual<2> beside = across * (1.0F / half_width);
            const Dual<2> edge = max(abs(across) - fullness * half_width, max(-stem[0], stem[0] - extent));
            const auto formed = [&] {
                constexpr float wrinkling = 0.2F;
                constexpr float domed = 0.3F;
                const float hollow = metal::copysign(cup * half_width, cup * (draw.w - domed));
                const auto ribbed = [&](const Dual<2> distance, const float half_span) { return coverage(abs(distance) - half_span, half_span); };
                const Dual<2> order = (run - abs(beside) * (swept_forward * width)) * veins;
                const Dual<2> nearest = (order - metal::rint(order.value)) * safe_div(extent, veins);
                const float fine = noise_visibility(2.0F * safe_div(pixel * veins, extent));
                const Dual<2> net = rib > 0.0F ? max(ribbed(across, rib * half_width), veins > 0.0F ? ribbed(nearest, 0.5F * rib * half_width) * fine : Dual<2>()) : Dual<2>();
                const Dual<2> bent = run * (2.0F - run) * (lift * extent * draw.y) + (beside * beside * 2.0F + strayed * wrinkling) * hollow;
                return Litter_piece{bent + pile * draw.z + laid_on - net * crease, coverage(edge) * metal::min(1.0F, 2.0F * half_width * fullness.value / pixel), beside, net.value, name};
            };
            return edge.value < pixel ? formed() : Litter_piece{};
        };
        return far < pixel ? outlined() : Litter_piece{};
    };

    const auto gathered = [&](const float2 place) {
        return clumping / noise_deviation * (gradient_noise(float3(place / clump, 0.0F), branch(seed, 2U)) + 0.5F * gradient_noise(float3(3.0F * place / clump, 1.0F), branch(seed, 3U)));
    };

    const auto grown = [&](const Litter_heap heap, const Strewn<2> plant) {
        const uint4 words = pcg(plant.words + 1U);
        const float4 draw = unit_draws(words);
        const float2 center = at.point.xy - plant.local.value() * plant.radius;
        const bool standing = !clumped || normal_quantile(draw.x) < gathered(center);
        const auto loose = [&] {
            return heap.with(piece(rotation(-direction - disorder * (2.0F * draw.y - 1.0F)) * plant.local * plant.radius + float2(plant.radius, 0.0F), 2.0F * plant.radius, words.w));
        };
        const auto rooted = [&] {
            const auto local = rotation(-direction) * plant.local;
            const float first = metal::rint(turn(local[0], local[1]).value * float(blades) - 0.5F);
            return fold(Steps<beside_blades>(), heap, [&](const uint index, const Litter_heap so) {
                const int order = int(first) + int(index) - 1;
                const uint4 own = pcg(uint4(words.w, uint(order + int(blades)) % blades, 3U, 0U));
                const float4 chance = unit_draws(own);
                const float angle = math_tau * (float(order) + chance.x) / float(blades);
                return metal::abs(angle) <= disorder + math_tau / float(blades)
                           ? so.with(
                                 piece(rotation(-angle) * local * plant.radius + float2(0.0F, straying * plant.radius * (chance.z - 0.5F)), plant.radius * metal::mix(least, 1.0F, chance.y), own.w))
                           : so;
            });
        };
        return !standing ? heap : sprung ? rooted() : loose();
    };

    const auto matter = [&](const float draw) {
        struct Lot {
            float total;
            uint index;
        };

        return kinds[fold(Steps<material_litter_kinds>(),
                         Lot{0.0F, 0U},
                         [&](const uint index, const Lot so) {
                             const float total = so.total + kinds[index].share;
                             return Lot{total, metal::fract(draw * float(1U << (4U * index))) * total < kinds[index].share ? index : so.index};
                         })
                         .index]
            .body;
    };

    const auto strewn_over = [&] {
        const float size = sprung ? 2.0F * length : length;
        const float portion = filled * width * (sprung ? 0.25F * float(blades) * metal::mix(least * least, 1.0F, 0.5F) : 1.0F) * M_2_PI_F * 2.0F;
        const float crowd = safe_div(share, portion) * (clumped ? 2.0F : 1.0F);
        const Strewing law{.share = crowd, .size = size, .least = sprung ? 1.0F : least, .ratio = 1.0F, .levels = Steps<4U>(metal::ceil(crowd / fullest)).count, .stray = 0.5F * bow};
        const Litter_heap heap = strewn<2>(law, at, seed, Litter_heap{}, grown, [](const Litter_heap so, const Litter_heap drawn, const Strewn_level) { return so.with(drawn.under).with(drawn.top); });
        const float seen = noise_visibility(safe_div(pixel, length * width));

        const auto covered = [&](const Surface_state ground, const Litter_piece laid) {
            const auto painted = [&] {
                const float4 draw = unit_draws(pcg(uint4(laid.name, seed, 5U, 0U)));
                const float withered = metal::smoothstep(0.0F, 1.0F, metal::saturate(2.0F * turning * draw.w + 0.5F * turning * (strayed.value + 2.0F * laid.beside.value * laid.beside.value - 1.0F)));
                const material_constituent tissue = mingled(matter(draw.x), matter(draw.y), withered);
                const metal_surface_properties plain = retoned(surfaced(tissue), lognormal(variety, normal_quantile(draw.z)));
                const float cover = laid.cover.value * coverage(ground.height - laid.rise).value * seen;
                return ground.replaced(recolored(plain, metal::mix(plain.base.rgb, metal::sqrt(plain.base.rgb), pale * laid.vein)), cover, 1U)
                    .raised((laid.rise - ground.height) * cover)
                    .with<&Surface_state::element>(cover > 0.5F ? laid.name : ground.element);
            };
            return laid.cover.value > 0.0F ? painted() : ground;
        };

        const auto distant = [&] {
            struct Sum {
                float3 color;
                float roughness;
                float weight;
            };

            const float hiding = (1.0F - metal::exp(-share * (clumped ? 2.0F * normal_survival(-gathered(at.point.xy)) : 1.0F))) * (1.0F - seen);
            const Sum all = fold(Steps<material_litter_kinds>(), Sum{float3(0.0F), 0.0F, 0.0F}, [&](const uint index, const Sum so) {
                const material_constituent body = kinds[index].body;
                return Sum{so.color + float3(body.color) * kinds[index].share, so.roughness + body.roughness * kinds[index].share, so.weight + kinds[index].share};
            });
            const float open = 1.0F - shaded * metal::saturate(lift);
            const auto mean = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
                recolored(held.surface, safe_div(all.color, float3(all.weight)) * open), safe_div(all.roughness, all.weight), 1.0F);
            const float steepness = (lift * lift + 16.0F / 3.0F * cup * cup) / 3.0F;
            return held.replaced(mean, hiding, 1U).raised(Dual<2>(0.5F * pile * hiding) + at.hidden(steepness * hiding));
        };
        return covered(covered(seen < 1.0F ? distant() : held, heap.under), heap.top);
    };
    return share * length > 0.0F ? strewn_over() : held;
}

#endif
