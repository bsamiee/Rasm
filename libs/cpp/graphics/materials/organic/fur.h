#pragma once

#include "anatomy.h"
#include "graphics/materials/stage.h"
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
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fur_depth = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_whorl {
    packed_float2 center PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Its middle along the body and across it, from the origin and the spine");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from its middle over which it turns the hair") USUAL(0.01F, 0.1F);
    float winding PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Angle the hair leaves its middle at, 0 straight out, 1.57 around it and 3.14 straight in");
} material_whorl;

ROWS(material_whorl);

typedef struct SUBJECT(pattern) material_hair_lie {
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle of the hair from upright") USUAL(0.6F, 1.4F);
    float fall PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of the hair out of the line of the spine toward the ground, reached at the belly") USUAL(0.0F, 0.9F);
    float flow PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a place the hair runs alike in") USUAL(0.03F, 0.5F);
    float sway PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Standard deviation of its direction between such places") USUAL(0.0F, 0.6F);
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of one lock away from the lie around it") USUAL(0.05F, 0.6F);
    material_whorl_rows whorls MEANING("Places the hair turns about, as at the crown, the shoulder and the flank");
#ifdef __METAL_VERSION__
    auto toward(const struct Coat_frame& body, float2 step, uint field) const -> float2;

    auto turning(const struct Coat_frame& body, float2 heading, float reach, uint field) const -> float;
#endif
} material_hair_lie;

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
    material_hair_lie lie MEANING("How the hair lies over it");
    material_hairs wool MEANING("Undercoat next to the skin");
    material_fiber guard MEANING("Hair of the coat over it");
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of that hair on the back, 0 for an undercoat alone") USUAL(0.005F, 0.1F);
    material_regions lengthening MEANING("Doublings of that length over the body");
    float hairs PARAMETER(parameter_unit_per_square_meter, 0.0F, 1000000000.0F, "Number of those hairs on the skin") USUAL(1000000.0F, 30000000.0F);
    material_tufts locks MEANING("Locks they stand in, each strand of a lock being a bundle of hairs that cling together");
    float clipped PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length clippers leave, 0 for a coat never cut. The hair keeps the colors of its root and loses those of its tip") USUAL(0.001F, 0.03F);
    material_hair_color color MEANING("Colors along a hair");
    material_hair_color underside MEANING("Colors along a hair of the belly, those of the back where none is named");
    material_coat_marking_rows markings MEANING("Markings of the coat, each over the ones before it");
    packed_float3 skin COLOR("Color of the skin, linear Rec.709");
    float skinned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that skin laid over what is beneath, 0 for hair on a hide formed before it");
    float wetness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the space between the hairs that holds water, which draws them into points and lays them flat");
    uint32_t seed SEED("Draw of the coat");
#ifdef __METAL_VERSION__
    auto worn(float left) const -> struct Worn_locks;
#endif
    STAGE
} material_fur;

#ifdef __METAL_VERSION__

struct Worn_locks {
    material_tufts tufts;
    float slope MEANING("Way a hair runs along the skin over the height it climbs");
};

struct Coat_frame {
    float2 point;
    Dual<2> along;
    Dual<2> across;
    Dual<2> belly;
    Dual<2> neck;

    static auto of(const material_anatomy anatomy, const Surface_location at, const uint seed) -> Coat_frame {
        constexpr float finest = 0x1p-20F;
        const float step = metal::max(at.footprint(), finest);
        const Skin_place skin = anatomy.mapped(Surface_location{at.point, float3(step, 0.0F, 0.0F), float3(0.0F, step, 0.0F)}, seed);
        const auto metric = [&](const Dual<2> field) { return field.pulled_back(metal::float2x2(1.0F / step)); };
        return {at.point.xy, metric(skin.along), metric(skin.across), metric(skin.belly), metric(skin.neck)};
    }

    static auto level(const Dual<2> field, const float2 step) -> float { return field.value + metal::dot(step, field.slope + 0.5F * (field.curvature * step)); }

    static auto rise(const Dual<2> field, const float2 step) -> float2 { return field.slope + field.curvature * step; }

    auto place(const float2 step) const -> float2 { return float2(level(along, step), level(across, step)); }

    auto region(const float2 step) const -> float2 { return metal::saturate(float2(level(belly, step), level(neck, step))); }

    auto rooted(const float2 step, const Surface_location at) const -> Surface_location {
        const metal::float2x2 axes(rise(along, step), rise(across, step));
        const auto turned = [&](const float3 way) { return float3(way.xy * axes, way.z); };
        return {float3(place(step), at.point.z), turned(at.dx), turned(at.dy)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIE]

inline auto material_hair_lie::toward(const Coat_frame& body, const float2 step, const uint field) const -> float2 {
    const float2 rearward = safe_normalize(Coat_frame::rise(body.along, step));
    const float2 outward = safe_normalize(Coat_frame::rise(body.across, step));
    const float2 place = body.place(step);
    const float swayed = flow * sway > 0.0F ? sway * gradient_noise(place / flow, field) : 0.0F;
    const float2 combed = bearing(fall * body.region(step).x * metal::sign(place.y) + swayed);
    const float2 turned = fold(Steps<field_rows_limit>(whorls.count), combed, [&](const uint index, const float2 held) {
        const material_whorl own = whorls.first[index];
        const float2 offset = place - float2(own.center);
        const float distance = metal::length(offset);
        const float2 around = rotation(own.winding) * safe_div(offset, float2(distance));
        return own.reach > 0.0F ? metal::mix(around, held, metal::smoothstep(0.5F, 1.0F, distance / own.reach)) : held;
    });
    const float2 way = rearward * turned.x + outward * turned.y;
    return metal::length_squared(way) > FLT_EPSILON ? metal::normalize(way) : rearward;
}

inline auto material_hair_lie::turning(const Coat_frame& body, const float2 heading, const float reach, const uint field) const -> float {
    const float2 upstream = toward(body, -reach * heading, field);
    const float2 place = body.place(0.0F);
    return fold(Steps<field_rows_limit>(whorls.count), metal::distance(heading, upstream), [&](const uint index, const float held) {
        const material_whorl own = whorls.first[index];
        return metal::distance(place, float2(own.center)) < own.reach + reach ? 2.0F : held;
    });
}

// --- [LOCKS]

inline auto material_fur::worn(const float left) const -> Worn_locks {
    constexpr float flattest = 1.45F;
    constexpr float sodden = 1.4F;
    constexpr float clinging = 0.3F;
    constexpr float pressed = 0.6F;
    const float kept = metal::min(left, 1.0F);
    const float wet = wetness * kept;
    const float uneven = metal::max(metal::length(float2(locks.unevenness, locks.height_spread)), 0x1p-6F);
    const float uncut = normal_survival(metal::clamp((1.0F - left) / uneven, -8.0F, 8.0F));
    const float upright = 1.0F / (1.0F + locks.droop * (1.0F - kept));
    const float held = metal::mix(1.0F, clinging, wet);
    return {
        with<&material_tufts::bunched,
            &material_tufts::disorder,
            &material_tufts::unevenness,
            &material_tufts::height_spread,
            &material_tufts::level,
            &material_tufts::droop,
            &material_tufts::crimp,
            &material_tufts::compression>(locks,
            metal::mix(locks.bunched * kept, 1.0F, wet),
            locks.disorder * held,
            locks.unevenness * uncut,
            locks.height_spread * uncut,
            metal::mix(1.0F, locks.level, uncut),
            locks.droop * kept * upright,
            locks.crimp * held,
            metal::mix(locks.compression, metal::max(locks.compression, pressed), wet)),
        metal::tan(metal::min(metal::mix(lie.lean, metal::max(lie.lean, sodden), wet), flattest)) * upright
    };
}

// --- [COAT]

inline auto material_fur::operator()(const Surface_state held) const -> Surface_state {
    constexpr float packed = 0.55F;
    constexpr float uniform = 0.57735027F;
    constexpr float widening = 1.5F;
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const float2 point = at.point.xy;
    const uint lying = branch(seed, 1U);
    const Coat_frame body = Coat_frame::of(anatomy, at, branch(seed, 2U));
    const float2 heading = lie.toward(body, 0.0F, lying);
    const auto grown_length = [&](const float2 step) { return length * metal::exp2(metal::dot(float2(lengthening.belly, lengthening.neck), body.region(step))); };
    const auto cut = [&](const float grown) { return clipped > 0.0F ? metal::min(safe_div(clipped, grown, 1.0F), 8.0F) : 8.0F; };
    const float whole = grown_length(0.0F);
    const Worn_locks coat = worn(cut(whole));
    const float sideways = coat.slope * metal::rsqrt(1.0F + coat.slope * coat.slope);

    const Surface_state bare = held.replaced(dielectric_surface(float3(skin), 0.6F), skinned, held.constituent);
    const auto wooled = [&] {
        const float kept = metal::min(cut(wool.strands.length), 1.0F);
        const material_strands turned = with<&material_strands::orientation>(wool.strands, wool.strands.orientation + anatomy.heading);
        const material_hairs own = with<&material_hairs::strands, &material_hairs::lift, &material_hairs::shorn>(wool, turned, wool.lift * kept, 1.0F - kept * (1.0F - wool.shorn));
        const Surface_state laid = own.brushed(bare, bare.surface.opacity).state;
        return laid.with<&Surface_state::surface>(with<&metal_surface_properties::fuzz_lean>(laid.surface, heading * sideways));
    };
    const Surface_state beneath = wool.fuzz > 0.0F || wool.strands.active() ? wooled() : bare;

    const auto covered = [&] {
        const Lattice_repeat grid = Lattice_repeat::fitted(held.period, float2(locks.pitch));
        const Tuft_yarn bundle{guard.diameter * metal::sqrt(hairs * grid.pitch.x * grid.pitch.y / packed), 1.0F - guard.clumping, guard.diameter};
        const float reach = whole * metal::min(cut(whole), 1.0F);
        const float astray = metal::min(lie.turning(body, heading, reach * sideways, lying) + lie.disorder, 2.0F);
        const Tuft_growth longest{heading * coat.slope, coat.slope * astray / 3.0F, reach, 0.0F, 1.0F};
        const float2 turned(safe_div(metal::sin(lie.disorder), lie.disorder, 1.0F), lie.disorder * uniform * M_SQRT1_2_F);
        const Tuft_growth mean{heading * (coat.slope * turned.x), coat.slope * turned.y, reach, 0.0F, 1.0F};
        const metal::float2x2 texel(at.dx.xy, at.dy.xy);
        const metal::float2x2 inverse = inverted(texel);
        const Tuft_canopy canopy = coat.tufts.canopy(point, texel, grid, mean, reach * metal::rsqrt(1.0F + metal::length_squared(mean.lean)), bundle);
        const float straight = 1.0F - canopy.rounding;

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
                const float area = own.area.field != 0U ? taken(own.area(Surface_location{float3(root, at.point.z), at.dx, at.dy}).value, draw.z) : 1.0F;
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
                const float drop = metal::saturate(1.0F - level);
                const float place = 1.0F - metal::saturate(safe_div(2.0F * drop, straight + metal::sqrt(straight * straight + 4.0F * canopy.rounding * drop)));
                const float own = level < highest ? share : 0.0F;
                return Seen{before.cover + own, before.place + own * place, before.spread + own * place * place, before.height + own * level, before.open + own * strand_sky_view(canopy.above(level))};
            });
            const float inside = safe_div(1.0F, sum.cover);
            const float place = sum.place * inside;
            const float stretch = metal::sqrt(12.0F * metal::max(sum.spread * inside - place * place, 0.0F));
            const float kept = metal::min(cut(whole), 1.0F);
            const float3 shown = dyed(point - heading * (place * reach * sideways), place * kept, stretch * kept, 0U, 0.0F);
            const float flatness = 1.0F - coat.tufts.compression;
            const float fan = metal::length(float3(guard.disorder, lie.disorder * uniform, coat.tufts.disorder / metal::max(coat.slope, 1.0F)));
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
                return with<&Cloth_sample::open>(laid, strand_sky_view(canopy.above(safe_div(found.height, canopy.stand.value))));
            };
            const float weight = found.above * found.cover;
            return weight > 0x1p-8F ? before + shown() * Dual<2>(weight) : before;
        };

        const auto stood = [&](const float2 center, const uint4 key) -> Tuft_growth {
            const float2 step = center - point;
            const float grown = grown_length(step);
            const float turn = lie.disorder * (2.0F * unit_draws(pcg(key + 1U)).x - 1.0F);
            return {rotation(turn) * (lie.toward(body, step, lying) * coat.slope), 0.0F, clipped > 0.0F ? metal::min(grown, clipped) : grown, 0.0F, 1.0F};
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
        const float shelter = beneath.local_visibility * strand_sky_view(canopy.layers) * (1.0F - area.value);
        return seen.bedded(beneath).with<&Surface_state::local_visibility, &Surface_state::pores>(shelter + bare.local_visibility * seen.open, mix(beneath.pores, 1.0F - packed, area));
    };
    const Surface_state furred = metal::min3(length, hairs, float(locks.strands)) > 0.0F && metal::min(locks.pitch.x, locks.pitch.y) > 0.0F ? covered() : beneath;
    return furred.with<&Surface_state::moisture>(max(held.moisture.field(), wetness));
}

#endif
