#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_mark_halvings = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_clustering {
    material_guide rich MEANING("Content at the middle of each body or mark over the stated one, by the value of a field. A field with no answer stated is read as a share up to 1, and no field at "
                                "all leaves the content even");
    packed_float3 reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between crowded places along x, y and z, 0 along an axis nothing changes on") USUAL(0.005F, 1.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Fall of the logarithm of their number from a crowded place to an average one, 0 for an even spread") USUAL(0.0F, 2.5F);
    float likeness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of a piece's lean, size and kind with those around it");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto ceiling() const -> float;

    auto accepted(const Surface_location& middle, const float breadth, const uint seed) const -> float;

    auto crowd(const Surface_location& at, const uint seed) const -> struct Crowd;

    auto alike(const float own, const Surface_location& middle, const uint seed) const -> float;

private:
    auto wave(const Surface_location& at, const uint seed) const -> Dual<2> { return undulation(at, metal::select(float3(reach), float3(INFINITY), float3(reach) == 0.0F), seed); }

    auto crowds() const -> bool { return contrast > 0.0F && metal::any(float3(reach) > 0.0F); }

    auto richest() const -> float {
        const field_knot_rows knots = rich.response.knots;
        return fold(Steps<field_rows_limit>(knots.count), float(knots.count == 0U), [&](const uint index, const float held) { return metal::max(held, float4(knots.first[index].value).x); });
    }

    static auto fallen(const float fall, const float standard, const float deviation) -> float {
        return metal::exp(fall * (standard - 1.0F + 0.5F * fall * deviation * deviation)) * normal_survival(fall * deviation - (1.0F - standard) / deviation);
    }

    auto average() const -> float { return crowds() ? normal_survival(1.0F) + fallen(contrast, 0.0F, 1.0F) : 1.0F; }
#endif
} material_clustering;

static_assert(sizeof(material_clustering) == 96U && alignof(material_clustering) == 8U);

#ifdef __METAL_VERSION__

struct Even_content {
    auto operator()(const Surface_location) const -> Dual<2> { return 1.0F; }
};

struct Crowd {
    Dual<2> content MEANING("Mean content over the pixel, over the stated one");
    float crowded MEANING("Share of the pixel in crowded places") = 0.0F;
    float2 levels MEANING("Content in those places and in the rest") = 1.0F;
    float spread MEANING("Variance of the content in the rest over the square of its mean") = 0.0F;

    auto enriched(const Dual<2> share) const -> Crowd {
        const float varied = safe_div(share.variance, share.value * share.value);
        return {content * share.without_unresolved_variance(), crowded, levels * share.value, spread + varied + spread * varied};
    }

    template <typename T>
    auto missed(const T wanted, const float evenness = 0.0F) const {
        struct Chance {
            T none MEANING("Share of the pixel nothing covers where the stated content would lay this many over each other");
            T rate MEANING("Its fall as the logarithm of the content rises");
        };

        constexpr float even = 1.0e-3F;
        const auto chance = [&](const T laid, const float varied) -> Chance {
            const T reached = 1.0F + 2.0F * (1.0F - evenness) * metal::sqrt(laid * M_1_PI_F);
            const T uneven = evenness > 0.0F ? varied - 1.0F / (reached * reached) : T(varied);
            const T widened = metal::max(1.0F + laid * uneven, 0.0F);
            const auto independent = metal::abs(uneven) < even;
            const T none = metal::select(metal::powr(widened, -1.0F / uneven), metal::exp(-laid), independent);
            const auto staggered = [&] {
                const T change = (reached - 1.0F) / (reached * reached * reached);
                const T sensitivity = safe_div(widened * metal::log(metal::max(widened, FLT_MIN)) - (widened - 1.0F), uneven * uneven);
                return metal::max(laid - change * sensitivity, 0.0F);
            };
            const T rate = evenness > 0.0F ? staggered() : laid;
            return {none, metal::select(safe_div(rate * none, widened), laid * none, independent)};
        };
        const Chance rest = chance(wanted * levels.y, spread);
        const Chance full = chance(wanted * levels.x, 0.0F);
        return Chance{metal::mix(rest.none, full.none, crowded), metal::mix(rest.rate, full.rate, crowded)};
    }
};

#endif

typedef struct SUBJECT(pattern) material_loss_sizes {
    float least PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Least extent of a failure, in the same measure as the largest") USUAL(0.0001F, 0.01F);
    float most PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Largest extent of failure, 0 for none") USUAL(0.01F, 1.0F);
    float exponent PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Doublings of the number for every halving of the size, 2 giving the same area at each scale") USUAL(0.8F, 1.8F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between crowded places, independent of the size of each failure") USUAL(0.05F, 2.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Logarithmic fall from a crowded place to an ordinary one") USUAL(0.3F, 1.5F);
    float bare PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of sound ground which resists attack, before an earlier loss opens it") USUAL(0.0F, 0.7F);
#ifdef __METAL_VERSION__
    auto count() const -> uint { return 1U + uint(metal::clamp(metal::floor(metal::log2(metal::max(1.0F, safe_div(most, least)))), 0.0F, float(Boolean_model::most_levels - 1U))); }

    auto fraction(const uint grade) const -> float { return metal::exp2((exponent - 2.0F) * float(grade)); }

    static auto origin(const Surface_state& held) -> uint { return branch(branch(held.object.object, held.object.instance), held.unit.own.element); }

    static auto weakness(const Surface_location& at, const Surface_state& held) -> Dual<2> { return rough(at, 1.0F, brownian, branch(origin(held), 2U)); }

    auto distribution() const -> material_clustering { return {.reach = packed_float3(float3(reach)), .contrast = contrast}; }

    auto rate(const Surface_state& held) const -> Dual<2> {
        const auto gathered = [&] {
            const Dual<2> weak = weakness(held.site, held) + surface_weakness(held, max(held.opened(), held.oxide));
            const Dual<2> open = patches(weak, 1.0F - bare, 0.5F);
            return open * distribution().crowd(held.site, branch(origin(held), 3U)).content * uneven(weak, brownian);
        };
        return reach * contrast > 0.0F || bare > 0.0F ? gathered() : Dual<2>(1.0F);
    }

    MEANING("Area at each octave falls as size to the power two minus the number exponent. Its square root sets the amplitude") auto field(
        const Surface_location& at, const uint seed, const float scale = 1.0F) const -> Dual<2> {
        return most > 0.0F ? rough(at, scale * most, 1.0F - 0.5F * exponent, seed, scale * least) : Dual<2>();
    }

    auto loading(const Surface_state& held, const uint seed) const -> float { return rate(held).value * uneven(field(held.site, seed), contrast).value; }

    auto level(const Surface_state& held, const Surface_location& at, const uint seed, const float hurst) const -> Dual<2> {
        const Dual<2> outline = rough(at, most, hurst, branch(seed, 1U), least);
        return (field(at, origin(held)) + outline) * M_SQRT1_2_F + log(max(rate(held), FLT_EPSILON));
    }

    template <uint Visits, typename State, typename Paint, typename Merge>
    [[gnu::always_inline]] auto scattered(
        const Surface_state& held, const Surface_location& at, const float spacing, const float stray, const uint seed, const thread State& empty, const Paint& paint, const Merge& merged) const
        -> State {
        return by_reference([&]() __attribute__((always_inline)) -> State {
            const auto clusters = distribution();
            const float density = clusters.ceiling();
            const uint levels = count();
            const uint crowd_seed = branch(origin(held), 3U);
            const Boolean_model law{
                .size = 2.0F * most,
                .least = metal::max(0.5F, safe_div(least, most) * metal::exp2(float(levels - 1U))),
                .falloff = metal::exp2(exponent),
                .levels = levels,
                .spacing = spacing * metal::rsqrt(density),
                .stray = stray
            };
            const auto placed = [&](const State& before, const Boolean_element<2>& body) __attribute__((always_inline)) {
                const float2 offset = body.local.value() * body.radius;
                const Surface_location middle = at.shifted(float3(-offset, 0.0F)).widened(0.0F);
                const float open = bare > 0.0F ? patches(weakness(middle, held), 1.0F - bare, 0.5F).value : 1.0F;
                const float accepted = clusters.accepted(middle, 2.0F * body.radius, crowd_seed) * open;
                return body.draw.x < accepted ? paint(before, with<&Boolean_element<2>::draw>(body, float4(body.draw.x / accepted, body.draw.yzw))) : before;
            };
            const auto combined = [&](const State& before, const State& after, const Boolean_level level) __attribute__((always_inline)) {
                const float share = level.seen < 1.0F ? level.share * rate(held).value / density : level.share;
                return merged(before, after, with<&Boolean_level::share>(level, share));
            };
            return boolean_fold<2, Visits>(law, at, seed, empty, placed, combined);
        });
    }
#endif
} material_loss_sizes;

typedef struct SUBJECT(pattern) material_tears {
    material_loss_sizes sizes MEANING("Distances between tears across their direction");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of ordinary ground torn away");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of the torn border");
    float border PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width over which the tear thins out");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the tears");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Length over width, alike every way up to 1");
    uint32_t seed SEED("Draw of the torn edges");
#ifdef __METAL_VERSION__
    auto level(const Surface_state& held, const Surface_location& at, const uint piece = 0U) const -> Dual<2> {
        return sizes.level(held, lay_axes(direction, stretch) * at, branch(seed, piece), hurst);
    }

    auto outline(const Dual<2> level, const float scale = 1.0F) const -> Dual<2> { return (level + normal_quantile(metal::min(share, 1.0F - FLT_EPSILON))) * (-0.25F * scale * sizes.most); }

    auto covered(const Dual<2> level) const -> Dual<2> { return patches(level, share, change_across(border, sizes.most, hurst)); }
#endif
} material_tears;

typedef struct ROLE(finish, 0.2F) SUBJECT(pattern) material_marks {
    material_clustering clustering;
    float share PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Area under all of them over the area struck, past 1 where they land on each other and 0 for none") USUAL(0.01F, 4.0F);
    float size PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Length of the largest") USUAL(0.0001F, 0.1F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shortest of one grade over its longest");
    float abundance PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Area under the next grade, half as long, over that of this one");
    float depth PARAMETER(
        parameter_unit_one, -1.0F, 20.0F, "Depth over the width, as a pin goes far past 1, below 0 for a lump, a blister or a raised grain. Deeper than its body is thick, a mark goes through it")
        USUAL(-0.15F, 0.15F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that depth that differs from one to the next");
    float easing PARAMETER(parameter_unit_one, 0.55F, 4.0F, "Section of one: near 0.55 a ball's with an upright rim, 1 a bowl's, 2 a dish that eases into the face") USUAL(0.6F, 2.0F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 7.0F, "Halvings of the width against the length, 0 for a round one, as angular grit and a cross peen strike and a melt runs") USUAL(0.0F, 1.5F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction a long one lies in, from the lay of what made them where something did");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a long one turns from that direction, every one being equal at a quarter turn");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the outline over half the width, 0 for a smooth one") USUAL(0.0F, 0.35F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of that outline, 1 for smooth bays and 0.4 for a frayed one") USUAL(0.4F, 1.0F);
    float grading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half the width over which one fades out at its border, 0 for a sharp one") USUAL(0.0F, 0.6F);
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height over which the ridge between two that overlap rounds off") USUAL(0.000001F, 0.00005F);
    float nesting PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the depth of longer ones that shorter ones inside them add to, 0 where the deepest alone shows and 1 for shot that strikes the floor of each");
    float evenness PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "0 where they fall at random, as hail does. Above it one lands in each place of a staggered grid, anywhere in it near 0 as by hand, in its middle at 1")
        USUAL(0.0F, 0.2F);
    uint32_t halvings PARAMETER(parameter_unit_one, 0, material_mark_halvings, "Halvings from the longest grade to the shortest");
    uint32_t seed SEED("Draw of the marks");
    STAGE
#ifdef __METAL_VERSION__
    auto active() const -> bool { return share * size > 0.0F; }

    template <typename Rich = Even_content>
    auto landed(const Surface_location at, const float lay = 0.0F, const Rich rich = {}, const float richest = 1.0F, const float through = INFINITY, const float beyond = 0.0F) const
        -> struct Impression;
#endif
} material_marks;

ROWS(material_marks);

static_assert(sizeof(material_marks) == 168U && alignof(material_marks) == 8U);

typedef struct ROLE(finish, 0.05F) SUBJECT(pattern) material_spots {
    material_marks marks MEANING("Where they lie, how large and how ragged they are, and how far one sinks or stands. A stage lays them over the whole work, joints and all, and a clay, a glaze or a "
                                 "bark over each piece");
    packed_float3 color COLOR("Color of the palest, linear Rec.709");
    packed_float3 dark COLOR("Color of the darkest, linear Rec.709");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a spot that reflects as metal in the color of the palest");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground a spot hides, 0 leaving its relief alone");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the solid ground a spot opens to liquids, a pit as deep as it goes");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of the film over the body a spot needs before it forms, 0 for none");
    float penetration PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth a spot goes below the face, which later wear takes with it, 0 for one that goes through the body") USUAL(0.000001F, 0.005F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a spot");
#ifdef __METAL_VERSION__
    auto settled(const Surface_state& held, const Dual<2> kept = 1.0F, const Dual<2> amplitude = 1.0F, const Dual<2> laid = INFINITY) const -> Surface_state;
#endif
    STAGE
} material_spots;

#ifdef __METAL_VERSION__

struct Impression {
    Dual<2> rise MEANING("Height over the untouched face, averaged over the pressed part and the rest") = 0.0F;
    Dual<2> pressed MEANING("Share of the area pressed") = 0.0F;
    Dual<2> wall MEANING("Meters to the wall of the nearest mark, below 0 inside it") = INFINITY;
    float depth MEANING("Meters the wall around this place reaches down") = 0.0F;
    uint name MEANING("Draw of the mark this place lies in, 0 outside all of them") = 0U;
    float tone MEANING("Draw of its color from 0 to 1 of each mark here, times the share it presses") = 0.0F;

    MEANING("With a share of what is still bare pressed too, and the tone that share brings") [[gnu::always_inline]] auto shown(const Dual<2>& share, const float brought) const -> Impression {
        return with<&Impression::pressed, &Impression::tone>(*this, pressed + share * (1.0F - pressed), tone + brought * (1.0F - pressed.value));
    }

    [[gnu::always_inline]] auto bounded(const Dual<2>& edge, const float deep, const uint mark) const -> Impression {
        const bool inside = mark != 0U;
        const bool nearer = inside || metal::abs(edge.value) < metal::abs(wall.value);
        return with<&Impression::wall, &Impression::depth, &Impression::name>(*this, select(wall, edge, nearer), inside ? deep : depth, inside ? mark : name);
    }

    [[gnu::always_inline]] auto joined(const Impression& next, const float ridge = 0.0F) const -> Impression {
        const float first = pressed.value;
        const float second = next.pressed.value;
        const float side = rise.value > 0.0F && next.rise.value > 0.0F ? 1.0F : -1.0F;
        const Dual<2> common = resolved_maximum(side * second * rise, side * first * next.rise, ridge * first * second, 0.0F) * side;
        const Dual<2> apart = rise * (1.0F - second) + next.rise * (1.0F - first);
        const bool later = side * first * next.rise.value > side * second * rise.value;
        const float covered = later ? second : first;
        const Dual<2> hidden = unresolved_slopes(select(next.rise, rise, later), covered * (1.0F - covered));
        return with<&Impression::rise>(shown(next.pressed, next.tone), apart + common + hidden).bounded(next.wall, next.depth, next.name);
    }

    [[gnu::always_inline]] auto marked(const Surface_state& held) const -> Surface_state {
        const Dual<2> edge = metal::isfinite(wall.value) ? max(held.edge, -abs(wall)) : held.edge;
        const bool parted = name != 0U && depth > 0.0F && 2.0F * depth >= held.pieces.within.depth;
        return held.with<&Surface_state::edge, &Surface_state::pieces>(edge, parted ? held.pieces.parted(name, depth) : held.pieces);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLUSTERING]

inline auto material_clustering::ceiling() const -> float {
    const float peak = richest();
    return peak > 0.0F ? peak / average() : 1.0F;
}

inline auto material_clustering::accepted(const Surface_location& middle, const float breadth, const uint seed) const -> float {
    const auto crowded = [&] { return metal::exp(contrast * metal::min(wave(middle, seed).value - 1.0F, 0.0F)); };
    const float share = rich.stated() ? metal::saturate(safe_div(rich.mean(middle.point, metal::float2x2(breadth)), richest())) : 1.0F;
    return crowds() ? share * crowded() : share;
}

inline auto material_clustering::crowd(const Surface_location& at, const uint seed) const -> Crowd {
    const auto gathered = [&]() -> Crowd {
        constexpr float sharpest = 0.05F;
        const Dual<2> found = wave(at, seed);
        const float standard = found.value;
        const float deviation = metal::max(metal::sqrt(found.variance), sharpest);
        const float crowded = normal_survival((1.0F - standard) / deviation);
        const float open = 1.0F - crowded;
        const float sparse = fallen(contrast, standard, deviation);
        const float scale = 1.0F / average();
        const float square = safe_div(open * fallen(2.0F * contrast, standard, deviation), sparse * sparse, 1.0F);
        const Dual<2> content(scale * (crowded + sparse), found.slope * (scale * contrast * sparse));
        return {content, crowded, scale * float2(1.0F, safe_div(sparse, open)), metal::max(square - 1.0F, 0.0F)};
    };
    const Crowd around = crowds() ? gathered() : Crowd{1.0F};
    return rich.stated() ? around.enriched(min(max(rich(at), 0.0F), richest())) : around;
}

inline auto material_clustering::alike(const float own, const Surface_location& middle, const uint seed) const -> float {
    const auto shared = [&] { return normal_survival(-(likeness * wave(middle.widened(0.0F), seed).value + metal::sqrt(1.0F - likeness * likeness) * normal_quantile(own))); };
    return likeness > 0.0F && metal::any(float3(reach) > 0.0F) ? shared() : own;
}

// --- [MARKS]

template <typename Rich>
[[gnu::always_inline]] inline auto material_marks::landed(const Surface_location at, const float lay, const Rich rich, const float richest, const float through, const float beyond) const
    -> Impression {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Impression {
        constexpr float4 levels(0.00482078F, 0.10890626F, 0.44888730F, 0.86595709F);
        constexpr float4 weights(0.02415220F, 0.21521408F, 0.43693107F, 0.32370264F);
        constexpr float faintest = 1.0e-6F;
        constexpr float window = 0.75F;
        constexpr float narrowest = 0.05F;
        constexpr float smallest = 0.05F;
        constexpr uint visits = (uint(material_mark_halvings) + 1U) * boolean_layer_visits;

        enum Stream : uint { outline = 63U, crowd, lean };

        const auto pressed = [&]() __attribute__((always_inline)) {
            const uint crowds = branch(seed, crowd);
            const uint leans = branch(seed, lean);
            const float narrowing = metal::exp2(stretch);
            const float shortened = turn > 0.0F ? 1.0F : narrowing;
            const float slender = narrowing / shortened;
            const metal::float3x3 frame = shortened > 1.0F ? lay_axes(lay + direction, shortened) : metal::float3x3(1.0F);
            const Surface_location place = frame * at;
            const float longest = size / shortened;

            const float stray = metal::min(2.0F * raggedness, 1.0F);
            const auto ragged = [&] { return max(min(rough(place, longest, hurst, branch(seed, outline)) * raggedness, stray), smallest - 1.0F) + 1.0F; };
            const Dual<2> closeness = raggedness > 0.0F ? (1.0F + raggedness * raggedness) / squared(ragged()) : Dual<2>(1.0F);

            const float ceiling = clustering.ceiling() * richest;
            const Crowd around = clustering.crowd(at, crowds).enriched(rich(at));
            const Boolean_model law{
                .share = share * slender * ceiling,
                .size = longest,
                .least = least,
                .falloff = abundance,
                .levels = metal::min(halvings, uint(material_mark_halvings)) + 1U,
                .stray = (1.0F + stray) * metal::sqrt(1.0F + grading) - 1.0F + safe_div(2.0F * beyond, longest * least * metal::exp2(-float(halvings))),
                .staggered = evenness > 0.0F,
                .scatter = 1.0F - evenness,
                .overlaid = true,
                .kept = around.content.value / ceiling
            };
            const auto [area, volume] = law.moments();
            const float typical = metal::sqrt(area / slender);
            const float steep = metal::max(2.0F * metal::abs(depth) / slender, faintest);
            const float varied = 1.0F - spread + spread * spread / 3.0F;
            const float mean = volume / area * (1.0F - 0.5F * spread);
            const float square = (4.0F * volume + least * least * least * least) / (5.0F * area) * varied;
            const float2 depths = 0.5F * steep * (mean + metal::sqrt(metal::fdim(square, mean * mean)) * float2(-1.0F, 1.0F));
            const float shallow = 2.0F * (2.0F * easing - 1.0F) * (easing + 1.0F) / (3.0F * (3.0F * easing - 1.0F));

            const float flatness = 1.0F / (narrowing * narrowing);
            const float order = (1.0F - flatness) * sinc(2.0F * M_1_PI_F * turn);
            const float2 heading = bearing(lay + direction);
            const float power = 2.0F * depth * depth * easing;
            const Dual<2> slanted =
                unresolved_slopes(plane_axis(at, heading), power * (1.0F + flatness - order)) + unresolved_slopes(plane_axis(at, float2(-heading.y, heading.x)), power * (1.0F + flatness + order));

            const auto one = [&](const Impression& before, const Boolean_element<2> mark) __attribute__((always_inline)) -> Impression {
                const float3 away = float3(mark.local.value() * -mark.radius, 0.0F) * float3(shortened * shortened, 1.0F, 1.0F);
                const Surface_location middle = at.shifted(away * frame).widened(0.0F);
                const auto lying = [&] {
                    const float drawn = clustering.alike(mark.draw.w, middle, leans);
                    const auto local = rotation(-(lay + direction) - turn * (2.0F * drawn - 1.0F)) * mark.local;
                    return squared(local[0]) + squared(local[1]) * (slender * slender);
                };
                const Dual<2> even = slender > 1.0F ? lying() : length_squared(mark.local);
                const Dual<2> apart = raggedness > 0.0F ? even * closeness : even;
                const float fine = (even.curvature[0][0] + even.curvature[1][1]) / 24.0F;
                const float blunted = fine / (fine + narrowest);
                const float kept = 1.0F / (1.0F + blunted * (easing + 2.0F) * fine);
                const Dual<2> inside = 1.0F - apart * kept;
                const float own = 1.0F - spread * mark.draw.y;
                const float full_depth = steep * mark.radius * own;
                const float open = 1.0F - metal::powr(metal::saturate(through / metal::max(full_depth, FLT_MIN)), 1.0F / easing);
                const auto sunk = [&]() __attribute__((always_inline)) {
                    const float sharp = 1.0F - blunted;
                    const auto pixel = placed(Dual_vector<2, 2>{}, metal::float2x2(metal::sqrt(sharp)));
                    const Dual<2> sunken = (1.0F - pixel.averaged(crowned(easing, true), inside - sharp * fine * kept)) * (full_depth * kept);
                    const Dual<2> covered = shape_coverage(-inside, 2.0F * grading) * kept;
                    const Dual<2> hollow = sunken + slanted * (own * metal::sqrt((1.0F - kept * kept) * covered.value / (2.0F * easing - 1.0F)));
                    return before.joined({.rise = hollow, .pressed = covered, .tone = covered.value * mark.draw.x}, ridge);
                };
                const auto accepted = [&] { return clustering.accepted(middle, 2.0F * mark.radius, crowds) * rich(middle).value / richest; };
                const bool touched = inside.value > -(window * metal::length(inside.slope) + grading);
                const bool lands = (touched || open > 0.0F) && mark.draw.z < accepted();
                const Impression met = lands && touched ? by_reference(sunk) : before;
                return lands && open > 0.0F ? with<&Impression::wall>(met, min(before.wall, (sqrt(max(apart, faintest)) - metal::sqrt(open)) * (mark.radius / slender))) : met;
            };
            const auto settled = [&](const Impression& before, const Impression& drawn, const Boolean_level level) __attribute__((always_inline)) -> Impression {
                const Dual<2> under = before.rise * nesting;
                const Impression near = with<&Impression::rise, &Impression::wall>(
                    before.shown(drawn.pressed, drawn.tone), resolved_maximum(before.rise, under + drawn.rise, ridge, under.value), min(before.wall, drawn.wall));
                const auto faded = [&]() __attribute__((always_inline)) -> Impression {
                    const float2 deep = depths * level.size;
                    const float count = level.laid(1.0F / slender) / ceiling;
                    const auto bare = [&](const auto below) {
                        const decltype(below) inverse = 1.0F / easing;
                        return 1.0F - 0.5F * (metal::powr(metal::min(below / deep.x, 1.0F), inverse) + metal::powr(metal::min(below / deep.y, 1.0F), inverse));
                    };
                    const auto deeper = [&](const float floor) {
                        const float left = metal::fdim(deep.y, floor);
                        const float4 below = deep.y - left + left * levels;
                        const auto met = around.missed(count * bare(below), evenness);
                        const metal::float4x4 terms(float4(1.0F), below, metal::powr(below / deep.y, float4(1.0F - 1.0F / easing)), float4(0.0F));
                        return left * float4((weights * (1.0F - met.none) * terms).xy, (weights * met.rate * terms).xz);
                    };
                    const float ground = before.pressed.value;
                    const float floor = safe_div((1.0F - nesting) * before.rise.value, ground);
                    const float4 over = deeper(floor);
                    const float4 further = floor == 0.0F || ground == 1.0F ? over : metal::mix(deeper(0.0F), over, ground);
                    const float2 covered = 1.0F - around.missed(count * bare(floor * float2(1.0F, shallow)), evenness).none;
                    const auto any = around.missed(count, evenness);
                    const auto followed = [&](const float value, const float rate) { return around.content.mapped(value, safe_div(rate, around.content.value)); };
                    const float covariance = before.rise.value * (nesting * over.x - further.x);
                    const float added = 2.0F * (further.y + covariance) - further.x * further.x;
                    const float scatter = before.rise.variance + metal::max(added, 0.0F);
                    const Dual<2> earlier(0.0F, float2(0.0F), metal::float2x2(0.0F), scatter, before.rise.slope_covariance * (1.0F - covered.y * (1.0F - nesting * nesting)));
                    const Dual<2> known = before.rise.without_unresolved_variance().mapped(before.rise.value, 1.0F - covered.x) + followed(further.x, further.z);
                    const Dual<2> lost = earlier + slanted * metal::sqrt(4.0F * varied * further.w / (deep.x + deep.y));
                    const Impression far = before.shown(followed(1.0F - any.none, any.rate), 0.5F * (1.0F - any.none));
                    const float unseen = 1.0F - level.seen;
                    const float grain = level.size * typical;
                    const float population = grain_population(place, grain);
                    const float variance = metal::fdim(scatter, before.rise.variance) * level.hidden() * (1.0F - evenness) / population;
                    const Dual<2> mean_depth = near.rise * level.seen + known * unseen;
                    const auto varied_depth = [&] {
                        const Dual<2> draw = grain_deviation(place, grain, 0.0F, 0.0F, branch(seed, as_type<uint>(level.size))) * metal::sqrt(population);
                        return mean_depth * uneven(draw, lognormal_deviation(safe_div(metal::sqrt(variance), mean_depth.value)));
                    };
                    return with<&Impression::rise, &Impression::pressed, &Impression::tone>(near,
                        (variance > 0.0F ? varied_depth() : mean_depth) + lost * metal::sqrt(level.hidden()),
                        near.pressed * level.seen + far.pressed * unseen,
                        metal::mix(far.tone, near.tone, level.seen));
                };
                return level.seen < 1.0F ? faded() : near;
            };
            const Impression all = boolean_fold<2, visits>(law, place, seed, Impression{}, one, settled);
            return with<&Impression::rise>(all, depth > 0.0F ? -all.rise : all.rise);
        };
        return active() && richest > 0.0F ? pressed() : Impression{};
    });
}

[[gnu::always_inline]] static inline auto pierced(const Surface_state& held, const Impression marks, const Local_loss taken = {}) -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const float thickness = held.surface.thickness;
        const auto opened = [&]() __attribute__((always_inline)) {
            const float share = safe_div(1.0F, marks.pressed.value);
            const Dual<2> deep = marks.rise * -share;
            const float scatter = (marks.rise.variance + marks.rise.value * marks.rise.value) * share - deep.value * deep.value + resolved_variance(deep.slope);
            const float gone = marks.pressed.value * normal_survival((thickness - deep.value) * metal::rsqrt(metal::max(scatter, FLT_MIN)));
            return held.with<&Surface_state::surface, &Surface_state::edge>(
                with<&shading_surface_properties::opacity>(held.surface, held.surface.opacity * (1.0F - taken.over(gone))), max(held.edge, -marks.wall));
        };
        return thickness > 0.0F ? opened() : held;
    });
}

[[gnu::always_inline]] inline auto material_marks::operator()(const Surface_state held) const -> Surface_state {
    const auto struck = [&]() __attribute__((always_inline)) {
        const float thickness = held.surface.thickness;
        const bool deeper = thickness > 0.0F && depth * size > thickness;
        const Impression marks = landed(held.site, 0.0F, Even_content{}, 1.0F, deeper ? thickness : INFINITY, deeper ? 0.5F * size : 0.0F);
        const Dual<2> rise = thickness > 0.0F ? max(marks.rise, -thickness) : marks.rise;
        const Dual<2> sunk = min(rise, 0.0F);
        const float2 extent = metal::exp2(-stretch) * size * float2(metal::max(depth, 0.0F), 1.0F);
        const Dual<2> loose = held.surroundings.loose;
        return pierced(held, marks)
            .with<&Surface_state::recess, &Surface_state::recess_extent, &Surface_state::surroundings>(held.recess - sunk,
                extent.x > held.recess_extent.x ? extent : held.recess_extent,
                with<&Surface_surroundings::loose>(held.surroundings, extent.x > 0.0F && loose.value > extent.x ? max(loose + sunk, 0.0F) : loose))
            .raised(rise);
    };
    return held.ice.value >= 0.0F ? struck() : held;
}

[[gnu::always_inline]] static inline auto landed(const material_marks_rows causes, const Surface_location at, const float lay = 0.0F) -> Impression {
    return fold(Steps<field_rows_limit>(causes.count), Impression{}, [&](const uint index, const Impression& before) __attribute__((always_inline)) {
        const material_marks cause = causes.first[index];
        return before.joined(cause.landed(at, lay), cause.ridge);
    });
}

// --- [SPOTS]

MEANING("Opened to liquids over a share of the solid face, by pits as deep as the mean over the texel says") [[gnu::always_inline]] static inline auto hollowed(
    const Surface_state& held, const Dual<2> share, const Dual<2> sunk) -> Surface_state {
    const Dual<2> left = 1.0F - share;
    const Dual<2> open = held.opened();
    return held.with<&Surface_state::pores, &Surface_state::pore_depth, &Surface_state::pore_light>(
        mix(held.pores, 1.0F, share), safe_div(held.pore_depth * open * left + sunk, mix(open, 1.0F, share)), held.pore_light * left);
}

[[gnu::always_inline]] inline auto material_spots::settled(const Surface_state& held, const Dual<2> kept, const Dual<2> amplitude, const Dual<2> laid) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const Dual<2> left = penetration > 0.0F ? kept * (1.0F - held.surroundings.pierced(penetration)) : kept;
        const Dual<2> retained = film > 0.0F ? left * smoothstep(0.5F * film, film, laid) : left;
        const auto spotted = [&]() __attribute__((always_inline)) {
            const Impression found = marks.landed(held.stock);
            const Dual<2> area = found.pressed * retained;
            const Dual<2> rise = found.rise * retained * amplitude;
            const float hidden = area.value * opacity;
            const float3 tint = metal::mix(float3(dark), float3(color), safe_div(found.tone, found.pressed.value));
            const auto spot = with<&shading_surface_properties::base, &shading_surface_properties::conductor, &shading_surface_properties::edge, &shading_surface_properties::roughness>(
                held.surface, float4(tint, 1.0F), float4(tint, metalness), float3(1.0F), roughness);
            return hollowed(held, area * opening, max(-rise, 0.0F) * opening)
                .with<&Surface_state::surface, &Surface_state::recess>(hidden > 0.0F ? phase_mixed(held.surface, spot, hidden) : held.surface, held.recess - min(rise, 0.0F))
                .raised(rise);
        };
        return marks.active() && retained.value > 0.0F ? spotted() : held;
    });
}

[[gnu::always_inline]] inline auto material_spots::operator()(const Surface_state held) const -> Surface_state {
    return settled(held.with<&Surface_state::stock>(held.site), 1.0F, 1.0F, held.coat - held.height).with<&Surface_state::stock>(held.stock);
}

#endif
