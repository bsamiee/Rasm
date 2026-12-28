#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/control.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define SCALAR(function) metal::function
#else
#define SCALAR(function) __builtin_##function##f
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) value_transfer : uint32_t {
    value_transfer_linear,
    value_transfer_logarithmic MEANING("Equal ratios take equal room. Both ends lie on one side of 0"),
    value_transfer_symmetric MEANING("Straight near 0 and logarithmic beyond, so values of either sign share one scale"),
    value_transfer_power,
    value_transfer_ranked MEANING(
        "Equal numbers of values take equal room. A picture one row high holds values in rising order, each with as many of the data below it as below the next. The ends are shares")
} value_transfer;

typedef struct value_scale {
    float lowest MEANING("Value at share 0. Above the highest, the scale runs backward");
    float highest MEANING("Value at share 1");
    float middle MEANING("Value at share 0.5. Halfway where it does not lie between the ends");
    float period PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Span after which values repeat, 0 for never");
    float strength PARAMETER(parameter_unit_one, 0x1p-126F, INFINITY, "Exponent of a power, or the value below which a symmetric scale stays straight");
    float origin MEANING("Value at the edge between two bands");
    float interval PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rise from one edge of a band to the next, in decades on a logarithmic scale. 0 for no bands");
    float banding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which a value takes the place of its band");
    value_transfer transfer;
} value_scale;

typedef struct value_band {
    float start MEANING("Share at its lower edge");
    float end;
    float share MEANING("Share the whole band stands for. The first and last band take 0 and 1");
} value_band;

typedef struct value_ticks {
    float first MEANING("Number of the first tick between the ends");
    float count;
    float step MEANING("Values from one tick to the next, or decades");
    float divisions PARAMETER(parameter_unit_one, 1.0F, 9.0F, "Ticks in a decade: 1, 3 at 1, 2 and 5, or 9");
    float unit MEANING("Side of 0 a logarithmic scale lies on, or the first value beyond 0 of a symmetric one");
    value_transfer transfer;
} value_ticks;

static_assert(sizeof(value_scale) == 36U && alignof(value_scale) == 4U && __builtin_offsetof(value_scale, transfer) == 32U);
static_assert(sizeof(value_band) == 12U && sizeof(value_ticks) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

static inline float value_scale_side(const value_scale scale) { return scale.lowest + scale.highest < 0.0F ? -1.0F : 1.0F; }

MEANING("Place of a value where the scale is straight")

static inline float value_scale_coordinate(const value_scale scale, const float value) {
    const float side = value_scale_side(scale);
    switch (scale.transfer) {
    case value_transfer_linear:
    case value_transfer_ranked:
        return value;
    case value_transfer_logarithmic:
        return side * SCALAR(log10)(SCALAR(fmax)(side * value, 0.0F));
    case value_transfer_symmetric:
        return SCALAR(asinh)(value / scale.strength);
    case value_transfer_power:
        return SCALAR(copysign)(SCALAR(pow)(SCALAR(fabs)(value), scale.strength), value);
    }
    return value;
}

static inline float value_scale_at_coordinate(const value_scale scale, const float coordinate) {
    const float side = value_scale_side(scale);
    switch (scale.transfer) {
    case value_transfer_linear:
    case value_transfer_ranked:
        return coordinate;
    case value_transfer_logarithmic:
        return side * SCALAR(pow)(10.0F, side * coordinate);
    case value_transfer_symmetric:
        return scale.strength * SCALAR(sinh)(coordinate);
    case value_transfer_power:
        return SCALAR(copysign)(SCALAR(pow)(SCALAR(fabs)(coordinate), 1.0F / scale.strength), coordinate);
    }
    return coordinate;
}

MEANING("Way between two values where the scale is straight, the short way round where they repeat")

static inline float value_scale_rise(const value_scale scale, const float from, const float to) {
    const float rise = SCALAR(fabs)(value_scale_coordinate(scale, to) - value_scale_coordinate(scale, from));
    const float turn = scale.period > 0.0F ? value_scale_coordinate(scale, scale.period) : 0.0F;
    return turn > 0.0F ? SCALAR(fmin)(rise, SCALAR(fabs)(turn - rise)) : rise;
}

static inline float value_scale_fraction(const value_scale scale, const float coordinate) {
    const float low = value_scale_coordinate(scale, scale.lowest);
    const float span = value_scale_coordinate(scale, scale.highest) - low;
    const float beyond = coordinate > low ? 1.0F : coordinate < low ? 0.0F : 0.5F;
    return span > 0.0F || span < 0.0F ? (coordinate - low) / span : beyond;
}

// --- [SHARES]

MEANING("An even scale from one value to another")

static inline value_scale value_scale_between(const float lowest, const float highest) {
    const value_scale scale = {lowest, highest, lowest, 0.0F, 1.0F, lowest, 0.0F, 0.0F, value_transfer_linear};
    return scale;
}

MEANING("Share of a place where the scale is straight, with the middle value at 0.5")

static inline float value_scale_share_at(const value_scale scale, const float coordinate) {
    const float middle = value_scale_fraction(scale, value_scale_coordinate(scale, scale.middle));
    const float place = value_scale_fraction(scale, coordinate);
    const float centered = place < middle ? 0.5F * place / middle : 1.0F - 0.5F * (1.0F - place) / (1.0F - middle);
    return middle > 0.0F && middle < 1.0F ? centered : place;
}

static inline float value_scale_coordinate_at(const value_scale scale, const float share) {
    const float middle = value_scale_fraction(scale, value_scale_coordinate(scale, scale.middle));
    const float centered = share < 0.5F ? 2.0F * share * middle : 1.0F - 2.0F * (1.0F - share) * (1.0F - middle);
    const float place = middle > 0.0F && middle < 1.0F ? centered : share;
    const float low = value_scale_coordinate(scale, scale.lowest);
    return low + place * (value_scale_coordinate(scale, scale.highest) - low);
}

MEANING("Share of a value, below 0 and above 1 beyond the ends")

static inline float value_scale_share(const value_scale scale, const float value) {
    const float first = scale.lowest < scale.highest ? scale.lowest : scale.highest;
    const float held = scale.period > 0.0F ? value - scale.period * SCALAR(floor)((value - first) / scale.period) : value;
    return value_scale_share_at(scale, value_scale_coordinate(scale, held));
}

static inline float value_scale_value(const value_scale scale, const float share) { return value_scale_at_coordinate(scale, value_scale_coordinate_at(scale, share)); }

MEANING("Share on one scale of the value at a share of another, without passing through the value where both bend alike")

static inline float value_scale_share_from(const value_scale scale, const value_scale other, const float share) {
    const float coordinate = value_scale_coordinate_at(other, share);
    const float turned = value_scale_side(scale) * value_scale_side(other);
    const bool bent = scale.strength < other.strength || scale.strength > other.strength || turned < 0.0F;
    const bool alike = scale.period <= 0.0F && scale.transfer == other.transfer && (scale.transfer == value_transfer_linear || !bent);
    return alike ? value_scale_share_at(scale, coordinate) : value_scale_share(scale, value_scale_at_coordinate(other, coordinate));
}

// --- [BANDS]

MEANING("The scale with its range cut into a number of equal bands")

static inline value_scale value_scale_banded(const value_scale scale, const float bands) {
    const float span = value_scale_coordinate(scale, scale.highest) - value_scale_coordinate(scale, scale.lowest);
    const value_scale banded = {scale.lowest, scale.highest, scale.middle, scale.period, scale.strength, scale.lowest, SCALAR(fabs)(span) / bands, 1.0F, scale.transfer};
    return banded;
}

static inline float value_scale_clipped(const float share) { return SCALAR(fmin)(SCALAR(fmax)(share, 0.0F), 1.0F); }

MEANING("Band between two edges, named by the number of the edge below it")

static inline value_band value_scale_band_at(const value_scale scale, const float number) {
    const float origin = value_scale_coordinate(scale, scale.origin);
    const float below = value_scale_clipped(value_scale_share_at(scale, origin + number * scale.interval));
    const float above = value_scale_clipped(value_scale_share_at(scale, origin + (number + 1.0F) * scale.interval));
    const value_band band = {SCALAR(fmin)(below, above), SCALAR(fmax)(below, above), 0.5F * (below + above)};
    return band;
}

static inline value_band value_scale_band(const value_scale scale, const float share) {
    const float rounding = 0x1p-12F;
    const float origin = value_scale_coordinate(scale, scale.origin);
    const float start = (value_scale_coordinate_at(scale, 0.0F) - origin) / scale.interval;
    const float end = (value_scale_coordinate_at(scale, 1.0F) - origin) / scale.interval;
    const float least = SCALAR(floor)(SCALAR(fmin)(start, end) + rounding);
    const float most = SCALAR(ceil)(SCALAR(fmax)(start, end) - rounding) - 1.0F;
    const float place = SCALAR(floor)((value_scale_coordinate_at(scale, share) - origin) / scale.interval);
    const value_band held = value_scale_band_at(scale, SCALAR(fmin)(SCALAR(fmax)(place, least), most));
    const float first = value_scale_band_at(scale, start < end ? least : most).share;
    const float last = value_scale_band_at(scale, start < end ? most : least).share;
    const float repeats = value_scale_coordinate(scale, scale.period) / scale.interval;
    const float around = place - SCALAR(floor)(repeats + 0.5F) * SCALAR(floor)(place / SCALAR(floor)(repeats + 0.5F));
    const float wrapped = value_scale_share_at(scale, origin + (around + 0.5F) * scale.interval);
    const float lower = first < 0.5F ? 0.5F * (held.share - first) / (0.5F - first) : held.share;
    const float upper = last > 0.5F ? 0.5F + 0.5F * (held.share - 0.5F) / (last - 0.5F) : held.share;
    const value_band inside = {held.start, held.end, scale.period > 0.0F ? wrapped - SCALAR(floor)(wrapped) : held.share < 0.5F ? lower : upper};
    const value_band before = {share, 0.0F, -1.0F};
    const value_band after = {1.0F, share, 2.0F};
    return share < 0.0F ? before : share > 1.0F ? after : inside;
}

#ifndef __METAL_VERSION__

// --- [TICKS]

static inline float value_tick_number(const value_ticks ticks, const float value) {
    const float decades = SCALAR(log10)(SCALAR(fabs)(value) / (ticks.transfer == value_transfer_symmetric ? ticks.unit : 1.0F)) / ticks.step;
    const float decade = SCALAR(floor)(decades);
    const float leading = SCALAR(pow)(10.0F, decades - decade);
    const float among_three = leading < 2.0F ? leading - 1.0F : leading < 5.0F ? 1.0F + (leading - 2.0F) / 3.0F : 2.0F + (leading - 5.0F) / 5.0F;
    const float among = ticks.divisions > 3.0F ? leading - 1.0F : ticks.divisions > 1.0F ? among_three : decades - decade;
    const float beyond = SCALAR(fabs)(value) < ticks.unit ? SCALAR(fabs)(value) / ticks.unit : 1.0F + decades;
    switch (ticks.transfer) {
    case value_transfer_logarithmic:
        return decade * ticks.divisions + among;
    case value_transfer_symmetric:
        return SCALAR(copysign)(beyond, value);
    case value_transfer_linear:
    case value_transfer_ranked:
    case value_transfer_power:
        return value / ticks.step;
    }
    return value / ticks.step;
}

MEANING("Value of a tick by its number, counted from the first")

static inline float value_tick(const value_ticks ticks, const float number) {
    const float at = ticks.first + number;
    const float decade = SCALAR(floor)(at / ticks.divisions);
    const float among = at - decade * ticks.divisions;
    const float leading = ticks.divisions > 3.0F ? 1.0F + among : 1.0F + among * among;
    const float beyond = ticks.unit * SCALAR(pow)(10.0F, (SCALAR(fabs)(at) - 1.0F) * ticks.step);
    switch (ticks.transfer) {
    case value_transfer_logarithmic:
        return ticks.unit * leading * SCALAR(pow)(10.0F, decade * ticks.step);
    case value_transfer_symmetric:
        return SCALAR(fabs)(at) < 0.5F ? 0.0F : SCALAR(copysign)(beyond, at);
    case value_transfer_linear:
    case value_transfer_ranked:
    case value_transfer_power:
        return at * ticks.step;
    }
    return at * ticks.step;
}

static inline value_ticks value_ticks_between(const value_ticks spacing, const float lowest, const float highest) {
    const float rounding = 0x1p-10F;
    const float start = value_tick_number(spacing, lowest);
    const float end = value_tick_number(spacing, highest);
    const float first = SCALAR(ceil)(SCALAR(fmin)(start, end) - rounding);
    const value_ticks ticks = {first, SCALAR(fmax)(SCALAR(floor)(SCALAR(fmax)(start, end) + rounding) - first + 1.0F, 0.0F), spacing.step, spacing.divisions, spacing.unit, spacing.transfer};
    return ticks;
}

MEANING("Round values that mark a scale, at most about as many as asked for")

static inline value_ticks value_scale_ticks(const value_scale scale, const float most) {
    const float low = SCALAR(fmin)(scale.lowest, scale.highest);
    const float high = SCALAR(fmax)(scale.lowest, scale.highest);
    const float even = (high - low) / most;
    const float power = SCALAR(pow)(10.0F, SCALAR(floor)(SCALAR(log10)(even)));
    const float ratio = even / power;
    const float round = power * (ratio > 5.001F ? 10.0F : ratio > 2.001F ? 5.0F : ratio > 1.001F ? 2.0F : 1.0F);
    const float alone = low > 0.0F || low < 0.0F ? low : 1.0F;
    const value_ticks straight = {0.0F, 0.0F, even > 0.0F ? round : alone, 1.0F, 1.0F, value_transfer_linear};
    const float side = value_scale_side(scale);
    const float decades = SCALAR(fabs)(value_scale_coordinate(scale, high) - value_scale_coordinate(scale, low));
    const float divisions = 9.0F * decades <= most ? 9.0F : 3.0F * decades <= most ? 3.0F : 1.0F;
    const value_ticks logarithmic = {0.0F, 0.0F, divisions > 1.0F ? 1.0F : SCALAR(ceil)(decades / most), divisions, side, value_transfer_logarithmic};
    const float reach = SCALAR(log10)(1.0F + SCALAR(fmax)(SCALAR(fabs)(low), SCALAR(fabs)(high)) / scale.strength);
    const value_ticks symmetric = {0.0F, 0.0F, SCALAR(ceil)(2.0F * reach / most), 1.0F, scale.strength, value_transfer_symmetric};
    const bool wide = scale.transfer == value_transfer_logarithmic && decades > 0.4F;
    return value_ticks_between(wide ? logarithmic : scale.transfer == value_transfer_symmetric ? symmetric : straight, low, high);
}

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Value_colors {
    value_scale scale;
    metal_table_texture ranks;
    field_response response;

    static auto of(const value_scale scale, const metal_table_texture ranks, const field_response response, const device field_knot* const knots) -> Value_colors {
        return {scale, ranks, {{knots, response.knots.count, 0U}, response.blend, response.measure}};
    }

    auto share(const float value) const -> float { return value_scale_share(scale, scale.transfer == value_transfer_ranked ? ranked(value) : value); }

    auto ranked(const float value) const -> float {
        const uint count = ranks.get_width();
        const uint last = metal::subsat(count, 1U);
        const auto held = [&](const uint index) { return ranks.read(uint2(index, 0U)).r; };
        const uint above = partition_point(0U, count, [&](const uint index) { return held(index) <= value; });
        const uint low = metal::min(metal::max(above, 1U) - 1U, metal::max(last, 1U) - 1U);
        const float2 ends(held(low), held(low + 1U));
        const float place = (float(low) + metal::saturate(safe_div(value - ends.x, ends.y - ends.x, float(value > ends.x)))) / float(last);
        return last == 0U || above == 0U ? -1.0F : value > held(last) ? 2.0F : place;
    }

    auto averaged(const float2 range) const -> float4 {
        const float width = range.y - range.x;
        return response(0.5F * (range.x + range.y), width * width / 12.0F);
    }

    auto within(const float2 range) const -> float4 {
        constexpr float closing = 0x1p-20F;
        const float reach = range.y - range.x;
        const auto banded = [&] {
            const value_band first = value_scale_band(scale, range.x);
            const value_band last = value_scale_band(scale, range.y - closing);
            const float low = metal::min(first.end, range.y);
            const float high = metal::max(last.start, low);
            const auto part = [&](const value_band band, const float2 seen) {
                return seen.y > seen.x ? averaged(metal::mix(seen, float2(band.share), scale.banding)) * (seen.y - seen.x) : float4(0.0F);
            };
            const auto between = [&] { return high > low ? averaged(float2(low, high)) * (high - low) : float4(0.0F); };
            const auto summed = [&] { return (part(first, float2(range.x, low)) + between() + part(last, float2(high, range.y))) / reach; };
            return reach > 0.0F ? summed() : averaged(metal::mix(range, float2(first.share), scale.banding));
        };
        return scale.interval > 0.0F && scale.banding > 0.0F ? banded() : averaged(range);
    }

    auto over(const float share, const float reach) const -> float4 {
        const auto around = [&] {
            const float turn = metal::abs(scale.period / (scale.highest - scale.lowest));
            const float width = metal::min(reach, turn);
            const float base = scale.lowest < scale.highest ? 0.0F : 1.0F - turn;
            const float low = share - 0.5F * width - base;
            const float start = base + low - turn * metal::floor(low / turn);
            const float past = metal::max(start + width - (base + turn), 0.0F);
            const auto seam = [&] { return metal::mix(within(float2(start, base + turn)), within(float2(base, base + past)), past / width); };
            return past > 0.0F ? seam() : within(float2(start, start + width));
        };
        return scale.period > 0.0F ? around() : within(share + 0.5F * float2(-reach, reach));
    }

    auto at(const float value, const float change = 0.0F) const -> float4 {
        const auto straight = [&] {
            const float2 ends(share(value - 0.5F * change), share(value + 0.5F * change));
            return over(0.5F * (ends.x + ends.y), metal::abs(ends.y - ends.x));
        };
        const float turned = scale.period > 0.0F ? metal::abs(change / (scale.highest - scale.lowest)) : 0.0F;
        return change != 0.0F && scale.period <= 0.0F ? straight() : over(share(value), turned);
    }

    auto across(const float value, const float2 slope) const -> float4 {
        const float level = value_scale_coordinate(scale, value);
        const float half_step = 0.5F * (slope.x + slope.y);
        const auto change = [&] { return value_scale_at_coordinate(scale, level + half_step) - value_scale_at_coordinate(scale, level - half_step); };
        return at(value, half_step > 0.0F ? change() : 0.0F);
    }
};

#endif
