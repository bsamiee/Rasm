#pragma once

#include "anatomy.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/nap.h"
#include "graphics/materials/structure/tufts.h"
#include "graphics/materials/textiles/fibers.h"
#include "graphics/materials/textiles/hairs.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "marking.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/textiles/cloth.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fur_depth = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) material_coat_marking {
    material_marking_pattern pattern MEANING("Where the marked hairs grow, by their roots");
    material_guide area PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hairs there that take the marking, every one where it follows no field");
    material_hair_color marked MEANING("Colors along a marked hair");
    material_hair_color middle MEANING("Colors along a hair inside the border of a mark, the coat's own where none is named");
    material_hair_color rim MEANING("Colors along a hair beside a mark, the coat's own where none is named");
} material_coat_marking;

ROWS(material_coat_marking);

typedef struct ROLE(substance, 0.15F) SUBJECT(form) material_fur {
    material_anatomy anatomy MEANING("Body the hair grew on");
    material_nap nap MEANING("How the hair of the coat lies over it, and its length on the back, 0 for an undercoat alone");
    float fall PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of the hair out of the line of the spine toward the ground, reached at the belly") USUAL(0.0F, 0.9F);
    material_hairs wool MEANING("Undercoat next to the skin");
    material_fiber guard MEANING("Hair of the coat over it");
    material_regions lengthening MEANING("Doublings of that length over the body");
    float hairs PARAMETER(parameter_unit_per_square_meter, 0.0F, 1000000000.0F, "Number of those hairs on the skin") USUAL(1000000.0F, 30000000.0F);
    material_tufts locks MEANING("Locks they stand in, each strand of a lock being a bundle of hairs that cling together");
    float clipped PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length clippers leave, 0 for a coat never cut. The hair keeps the colors of its root and loses those of its tip") USUAL(0.001F, 0.03F);
    material_hair_color color MEANING("Colors along a hair");
    material_hair_color underside MEANING("Colors along a hair of the belly, those of the back where none is named");
    material_coat_marking_rows markings MEANING("Markings of the coat, each over the ones before it");
    packed_float3 skin COLOR("Color of the skin, linear Rec.709");
    float skinned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that skin laid over what is beneath, 0 for hair on a hide formed before it");
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the space between the hairs that holds water, which draws them into points and lays them flat");
    uint32_t seed SEED("Draw of the coat");
#ifdef __METAL_VERSION__
    [[gnu::always_inline]] auto worn(float left) const -> struct Worn_coat;
#endif
    STAGE
} material_fur;

#ifdef __METAL_VERSION__

struct Worn_coat {
    material_tufts tufts;
    material_nap nap;
};

struct Coat_frame {
    float2 point;
    Dual<2> along;
    Dual<2> across;
    Dual<2> belly;
    Dual<2> neck;
    metal::float2x2 sides MEANING("Sides of a tile along the body and across it, 0 where the body widens or bends");

    static auto of(const material_anatomy anatomy, const Surface_location at, const uint seed) -> Coat_frame {
        constexpr float finest = 0x1p-20F;
        const float step = metal::max(at.footprint(), finest);
        const Skin_place skin = anatomy.mapped(Surface_location{.point = at.point, .dx = float3(step, 0.0F, 0.0F), .dy = float3(0.0F, step, 0.0F), .sides = at.sides}, seed);
        const auto metric = [&](const Dual<2> field) { return field.pulled_back(metal::float2x2(1.0F / step)); };
        return {at.point.xy, metric(skin.along), metric(skin.across), metric(skin.belly), metric(skin.neck), metal::float2x2(skin.at.sides[0].xy, skin.at.sides[1].xy)};
    }

    static auto level(const Dual<2> field, const float2 step) -> float { return field.value + metal::dot(step, field.slope + 0.5F * (field.curvature * step)); }

    static auto rise(const Dual<2> field, const float2 step) -> float2 { return field.slope + field.curvature * step; }

    auto place(const float2 step) const -> float2 { return float2(level(along, step), level(across, step)); }

    auto region(const float2 step) const -> float2 { return metal::saturate(float2(level(belly, step), level(neck, step))); }

    auto ground(const float2 step, const float fall) const -> Nap_ground {
        const float2 here = place(step);
        const metal::float2x2 axes(safe_normalize(rise(along, step)), safe_normalize(rise(across, step)));
        return {here, sides, axes, fall * region(step).x * metal::sign(here.y)};
    }

    auto rooted(const float2 step, const Surface_location at) const -> Surface_location {
        const metal::float2x2 axes(rise(along, step), rise(across, step));
        const auto turned = [&](const float3 way) { return float3(way.xy * axes, way.z); };
        return {float3(place(step), at.point.z), turned(at.dx), turned(at.dy), metal::float3x3(0.0F), metal::float2x3(float3(sides[0], 0.0F), float3(sides[1], 0.0F))};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CARE]

inline auto material_fur::worn(const float left) const -> Worn_coat {
    const float kept = metal::min(left, 1.0F);
    const material_nap laid = nap.wetted(wet * kept);
    const float slope = metal::tan(metal::min(laid.lean, material_nap::flattest)) / (1.0F + locks.droop * (1.0F - kept));
    return {locks.shorn(left).wetted(wet * kept), with<&material_nap::lean>(laid, metal::atan(slope))};
}

// --- [COAT]

inline auto material_fur::operator()(const Surface_state held) const -> Surface_state {
    constexpr float packed = 0.55F;
    constexpr float uniform = 0.57735027F;
    constexpr float widening = 1.5F;
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const float2 point = at.point.xy;
    const Coat_frame body = Coat_frame::of(anatomy, at, branch(seed, 2U));
    const auto grown_length = [&](const float2 step) { return nap.length * metal::exp2(metal::dot(float2(lengthening.belly, lengthening.neck), body.region(step))); };
    const auto cut = [&](const float grown) { return clipped > 0.0F ? metal::min(safe_div(clipped, grown, 1.0F), 8.0F) : 8.0F; };
    const float whole = grown_length(0.0F);
    const Worn_coat coat = worn(cut(whole));
    const auto lying = [&](const float2 step) { return coat.nap.lying(at.shifted(float3(step, 0.0F)), body.ground(step, fall)); };
    const Nap_lie lie = lying(0.0F);

    const Surface_state bare = held.replaced(dielectric_surface(float3(skin), 0.6F), skinned, held.constituent);
    const auto wooled = [&] {
        const float kept = metal::min(cut(wool.strands.length), 1.0F);
        const material_strands turned = with<&material_strands::orientation>(wool.strands, wool.strands.orientation + anatomy.heading);
        const material_hairs own = with<&material_hairs::strands, &material_hairs::lift, &material_hairs::shorn>(wool, turned, wool.lift * kept, 1.0F - kept * (1.0F - wool.shorn));
        const Surface_state laid = own.brushed(bare, bare.surface.opacity).state;
        return laid.with<&Surface_state::surface>(lie.combed(laid.surface, at));
    };
    const Surface_state beneath = wool.fuzz > 0.0F || wool.strands.active() ? wooled() : bare;

    const auto covered = [&] {
        const Lattice_repeat grid = Lattice_repeat::fitted(held.period, float2(locks.pitch));
        const Tuft_yarn bundle{guard.diameter * metal::sqrt(hairs * grid.pitch.x * grid.pitch.y / packed), 1.0F - guard.clumping, guard.diameter};
        const float reach = whole * metal::min(cut(whole), 1.0F);
        const float slope = metal::length(lie.lean);
        const Tuft_growth longest{lie.lean, nap.disorder + coat.nap.astray(lie, body.ground(0.0F, fall), reach, lying) / 3.0F, reach, coat.tufts.looped, nap.cover};
        const float astray = metal::length(float2(nap.disorder, slope * nap.turning * uniform * M_SQRT1_2_F));
        const Tuft_growth mean{lie.lean * safe_div(metal::sin(nap.turning), nap.turning, 1.0F), astray, reach, coat.tufts.looped, nap.cover};
        const metal::float2x2 texel(at.dx.xy, at.dy.xy);
        const metal::float2x2 inverse = inverted(texel);
        const Tuft_canopy canopy = coat.tufts.canopy(point, texel, grid, mean, reach * metal::rsqrt(1.0F + metal::length_squared(mean.lean)) * metal::mix(coat.tufts.trodden, 1.0F, nap.cover), bundle);

        const auto dyed = [&](const float2 root, const float place, const float stretch, const uint hair, const float seen) -> float3 {
            const float2 step = root - point;
            const float4 draw = unit_draws(hair, 2U, 0U, 1U);
            const auto taken = [&](const float share, const float own) { return metal::mix(share, float(own < share), seen); };
            const auto colored = [&](const material_hair_color own, const float3 other) { return own.sections.count > 0U ? own(place, stretch, hair, seen) : other; };
            const float3 back = color(place, stretch, hair, seen);
            const float3 bodied = metal::mix(back, colored(underside, back), taken(body.region(step).x, draw.x));
            return fold(Steps<field_rows_limit>(markings.count), bodied, [&](const uint index, const float3 before) {
                const material_coat_marking own = markings.first[index];
                const Marking_shares found = own.pattern.shares(body.rooted(step, at), pixel, metal::mix(0.5F, draw.y, seen));
                const float area = own.area.field != 0U ? taken(own.area(at.shifted(float3(step, 0.0F))).value, draw.z) : 1.0F;
                const float3 within = metal::mix(before, colored(own.middle, before), found.within * area);
                const float3 beside = metal::mix(within, colored(own.rim, before), found.beside * area);
                return metal::mix(beside, colored(own.marked, before), found.marked * area);
            });
        };

        const auto thatched = [&](const float highest) -> Cloth_sample {
            struct Seen {
                float cover;
                float place;
                float spread;
                float height;
                float open;
            };

            const Seen sum = canopy.descended(Seen{}, [&](const Seen before, const float share, const float level) {
                const float place = 1.0F - canopy.below(metal::saturate(1.0F - level));
                const float own = level < highest ? share : 0.0F;
                return Seen{
                    before.cover + own, before.place + own * place, before.spread + own * place * place, before.height + own * level, before.open + own * (1.0F - nap.lost(canopy.above(level)))
                };
            });
            const float inside = safe_div(1.0F, sum.cover);
            const float place = sum.place * inside;
            const float stretch = metal::sqrt(12.0F * metal::max(sum.spread * inside - place * place, 0.0F));
            const float kept = metal::min(cut(whole), 1.0F);
            const float3 shown = dyed(point - lie.leaning() * (place * reach), place * kept, stretch * kept, 0U, 0.0F);
            const float flatness = 1.0F - coat.tufts.compression;
            const float2 heading = slope > 0.0F ? lie.lean / slope : float2(1.0F, 0.0F);
            const float fan = metal::length(float3(guard.disorder, nap.turning * uniform, metal::length(float2(coat.tufts.disorder, nap.disorder)) / metal::max(slope, 1.0F)));
            const Dual<2> stand = canopy.stand * (sum.height * inside) + hidden(Dual<2>(0.0F, float2(-heading.y, heading.x)), 4.0F / 3.0F * flatness * flatness) + hidden(float3(canopy.hidden, 0.0F));
            const Cloth_sample laid = Cloth_sample::lying(
                with<&material_fiber::disorder>(guard, fan), shown, float3(heading * canopy.lay.x, canopy.lay.y), float3(0.0F, 0.0F, 1.0F), stand, 0.5F * guard.roundness * guard.roundness, 0U);
            return with<&Cloth_sample::open>(laid, sum.open * inside);
        };
        const Dual<2> thatch = canopy.ground * canopy.covered();

        const auto combed = [&](const Cloth_sample before, const Found_strand found) -> Cloth_sample {
            const auto shown = [&] {
                const Strand_course<Dual<2>> course = found.course;
                const uint bundled = found.strand.key;
                const float flatness = found.strand.flatness;
                const Dual<2> broad = course.radius * metal::rsqrt(flatness);
                const float rounded = frequency_clamp(pixel / broad.value);
                const Strand_texture finish = guard(course.across.pulled_back(texel), course.along.pulled_back(texel), 2.0F * broad.pulled_back(texel), bundled);
                const Dual<2> fibers = (finish.rise.field() + hidden(finish.spread)).pulled_back(inverse);
                const Dual<2> dome = max(1.0F - squared(course.across / broad), 0.0F) * broad * (rounded * flatness);
                const Dual<2> height = course.lift + dome + hidden(course.across, 4.0F / 3.0F * flatness * flatness, rounded) + fibers;

                const float told = frequency_clamp(pixel / guard.diameter);
                const uint hair = told > 0.0F ? pcg(uint3(bundled, as_type<uint>(int(metal::floor(course.across.value / guard.diameter))), 3U)).x : bundled;
                const float seen = metal::mix(metal::rsqrt(metal::max(2.0F * broad.value / guard.diameter, 1.0F)), 1.0F, told);
                const float kept = metal::min(cut(grown_length(found.foot - point)), 1.0F);
                const float3 tint = dyed(found.foot, metal::saturate(course.place.value) * kept, widening * kept * pixel * metal::length(course.place.slope), hair, seen);
                const float2 way = course.heading + finish.drift * float2(-course.heading.y, course.heading.x);
                const Cloth_sample laid = Cloth_sample::lying(guard,
                    tint * metal::exp(finish.tone),
                    metal::normalize(float3(way * course.lay.x, course.lay.y)),
                    slope_normal(height.slope),
                    height,
                    0.5F * guard.roundness * guard.roundness,
                    found.tuft.key.x);
                return with<&Cloth_sample::open>(laid, 1.0F - nap.lost(canopy.above(safe_div(found.height, canopy.stand.value))));
            };
            const float weight = found.above * found.cover;
            return weight > 0x1p-8F ? before + shown() * Dual<2>(weight) : before;
        };

        const auto stood = [&](const float2 center, const uint4 key) -> Tuft_growth {
            const float2 step = center - point;
            const float grown = grown_length(step);
            return {coat.nap.rooted(at.shifted(float3(step, 0.0F)), body.ground(step, fall), key), 0.0F, clipped > 0.0F ? metal::min(grown, clipped) : grown, coat.tufts.looped, nap.cover};
        };
        const Tuft_search search = coat.tufts.around(point, grid, longest, bundle, pixel, branch(seed, 3U));
        const float resolution = frequency_clamp(pixel / metal::min(grid.pitch.x, grid.pitch.y)) * (1.0F - metal::smoothstep(1.0F, 1.25F, search.breadth));
        const auto parted = [&]() -> Cloth_sample {
            const Tuft_layers<material_fur_depth> layers = search.highest<material_fur_depth>(point, stood);
            const Cloth_sample front = search.descended(point, stood, layers, Cloth_sample{}, combed);
            const float deeper = (1.0F - front.cover) * (1.0F - layers.passed);
            return deeper > 0x1p-8F ? front + thatched(safe_div(layers.beneath, canopy.stand.value)) * Dual<2>(deeper) : front;
        };
        const Cloth_sample near = resolution > 0.0F ? parted() * Dual<2>(resolution) : Cloth_sample{};
        const Cloth_sample seen = resolution < 1.0F ? near + thatched(FLT_MAX) * (thatch * (1.0F - resolution)) : near;

        const Dual<2> area = seen.area().pulled_back(texel);
        const float shelter = beneath.local_visibility * (1.0F - nap.lost(canopy.layers)) * (1.0F - area.value);
        return seen.bedded(beneath).with<&Surface_state::local_visibility, &Surface_state::pores>(shelter + bare.local_visibility * seen.open, mix(beneath.pores, 1.0F - packed, area));
    };
    const Surface_state furred = metal::min3(nap.length, hairs, float(locks.strands)) > 0.0F && metal::min(locks.pitch.x, locks.pitch.y) > 0.0F ? covered() : beneath;
    return furred.with<&Surface_state::moisture>(max(held.moisture.field(), wet));
}

#endif
