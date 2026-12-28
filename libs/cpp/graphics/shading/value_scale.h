#pragma once

#include "data/parameters/parameter.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/control.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shading_value_transfer : uint32_t {
    shading_value_transfer_linear,
    shading_value_transfer_logarithmic MEANING("Equal ratios take equal room. Both ends lie on one side of 0"),
    shading_value_transfer_symmetric MEANING("Straight near 0 and logarithmic beyond, so values of either sign share one scale"),
    shading_value_transfer_power,
    shading_value_transfer_ranked
    MEANING("Equal numbers of values take equal room. A picture one row high holds values in rising order, each with as many of the data below it as below the next. The ends are shares")
} shading_value_transfer;

typedef struct shading_value_scale {
    float lowest MEANING("Value at share 0. Above the highest, the scale runs backward");
    float highest MEANING("Value at share 1");
    float middle MEANING("Value at share 0.5. Halfway where it does not lie between the ends");
    float period PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Span after which values repeat, 0 for never");
    float strength PARAMETER(parameter_unit_one, 0x1p-126F, INFINITY, "Exponent of a power, or the value below which a symmetric scale stays straight");
    float origin MEANING("Value at the edge between two bands");
    float interval PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rise from one edge of a band to the next, in decades on a logarithmic scale. 0 for no bands");
    float banding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which a value takes the place of its band");
    shading_value_transfer transfer;
} shading_value_scale;

typedef struct shading_value_band {
    float start MEANING("Share at its lower edge");
    float end;
    float share MEANING("Share the whole band stands for. The first and last band take 0 and 1");
} shading_value_band;

typedef struct shading_value_ticks {
    float first MEANING("Number of the first tick between the ends");
    float count;
    float step MEANING("Values from one tick to the next, or decades");
    float divisions PARAMETER(parameter_unit_one, 1.0F, 9.0F, "Ticks in a decade: 1, 3 at 1, 2 and 5, or 9");
    float unit MEANING("Side of 0 a logarithmic scale lies on, or the first value beyond 0 of a symmetric one");
    shading_value_transfer transfer;
} shading_value_ticks;

static_assert(sizeof(shading_value_scale) == 36U && alignof(shading_value_scale) == 4U && __builtin_offsetof(shading_value_scale, transfer) == 32U);
static_assert(sizeof(shading_value_band) == 12U && sizeof(shading_value_ticks) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

static inline float shading_value_scale_side(const shading_value_scale scale) { return scale.lowest + scale.highest < 0.0F ? -1.0F : 1.0F; }

MEANING("Place of a value where the scale is straight") MEMBER(shading_value_scale, coordinate(self:of:)) static inline float shading_value_scale_coordinate(
    const shading_value_scale scale, const float value) {
    const float side = shading_value_scale_side(scale);
    switch (scale.transfer) {
    case shading_value_transfer_linear:
    case shading_value_transfer_ranked:
        return value;
    case shading_value_transfer_logarithmic:
        return side * SCALAR(log10)(SCALAR(fmax)(side * value, 0.0F));
    case shading_value_transfer_symmetric:
        return SCALAR(asinh)(value / scale.strength);
    case shading_value_transfer_power:
        return SCALAR(copysign)(SCALAR(pow)(SCALAR(fabs)(value), scale.strength), value);
    }
    return value;
}

static inline float shading_value_scale_at_coordinate(const shading_value_scale scale, const float coordinate) {
    const float side = shading_value_scale_side(scale);
    switch (scale.transfer) {
    case shading_value_transfer_linear:
    case shading_value_transfer_ranked:
        return coordinate;
    case shading_value_transfer_logarithmic:
        return side * SCALAR(pow)(10.0F, side * coordinate);
    case shading_value_transfer_symmetric:
        return scale.strength * SCALAR(sinh)(coordinate);
    case shading_value_transfer_power:
        return SCALAR(copysign)(SCALAR(pow)(SCALAR(fabs)(coordinate), 1.0F / scale.strength), coordinate);
    }
    return coordinate;
}

static inline float shading_value_scale_delta(const shading_value_scale scale, const float from, const float to) {
    const float delta = shading_value_scale_coordinate(scale, to) - shading_value_scale_coordinate(scale, from);
    const float turn = scale.period > 0.0F ? shading_value_scale_coordinate(scale, scale.period) : 0.0F;
    return turn > 0.0F ? delta - turn * SCALAR(round)(delta / turn) : delta;
}

MEANING("Way between two values where the scale is straight, the short way round where they repeat") static inline float shading_value_scale_rise(
    const shading_value_scale scale, const float from, const float to) {
    return SCALAR(fabs)(shading_value_scale_delta(scale, from, to));
}

static inline float shading_value_scale_fraction(const shading_value_scale scale, const float coordinate) {
    const float low = shading_value_scale_coordinate(scale, scale.lowest);
    const float span = shading_value_scale_coordinate(scale, scale.highest) - low;
    const float beyond = coordinate > low ? 1.0F : coordinate < low ? 0.0F : 0.5F;
    return span > 0.0F || span < 0.0F ? (coordinate - low) / span : beyond;
}

// --- [SHARES]

MEANING("An even scale from one value to another") MEMBER(shading_value_scale, init(from:to:)) static inline shading_value_scale shading_value_scale_between(const float lowest, const float highest) {
    const shading_value_scale scale = {lowest, highest, lowest, 0.0F, 1.0F, lowest, 0.0F, 0.0F, shading_value_transfer_linear};
    return scale;
}

MEANING("Share of a place where the scale is straight, with the middle value at 0.5") static inline float shading_value_scale_share_at(const shading_value_scale scale, const float coordinate) {
    const float middle = shading_value_scale_fraction(scale, shading_value_scale_coordinate(scale, scale.middle));
    const float place = shading_value_scale_fraction(scale, coordinate);
    return middle > 0.0F && middle < 1.0F ? (place < middle ? 0.5F * place / middle : 1.0F - 0.5F * (1.0F - place) / (1.0F - middle)) : place;
}

static inline float shading_value_scale_coordinate_at(const shading_value_scale scale, const float share) {
    const float middle = shading_value_scale_fraction(scale, shading_value_scale_coordinate(scale, scale.middle));
    const float centered = share < 0.5F ? 2.0F * share * middle : 1.0F - 2.0F * (1.0F - share) * (1.0F - middle);
    const float place = middle > 0.0F && middle < 1.0F ? centered : share;
    const float low = shading_value_scale_coordinate(scale, scale.lowest);
    return low + place * (shading_value_scale_coordinate(scale, scale.highest) - low);
}

MEANING("Share of a value, below 0 and above 1 beyond the ends") MEMBER(shading_value_scale, share(self:of:)) static inline float shading_value_scale_share(
    const shading_value_scale scale, const float value) {
    const float first = scale.lowest < scale.highest ? scale.lowest : scale.highest;
    const float held = scale.period > 0.0F ? value - scale.period * SCALAR(floor)((value - first) / scale.period) : value;
    return shading_value_scale_share_at(scale, shading_value_scale_coordinate(scale, held));
}

MEMBER(shading_value_scale, value(self:at:)) static inline float shading_value_scale_value(const shading_value_scale scale, const float share) {
    return shading_value_scale_at_coordinate(scale, shading_value_scale_coordinate_at(scale, share));
}

MEANING("Share on one scale of the value at a share of another, without passing through the value where both bend alike") static inline float shading_value_scale_share_from(
    const shading_value_scale scale, const shading_value_scale other, const float share) {
    const float coordinate = shading_value_scale_coordinate_at(other, share);
    const float turned = shading_value_scale_side(scale) * shading_value_scale_side(other);
    const bool bent = scale.strength < other.strength || scale.strength > other.strength || turned < 0.0F;
    const bool alike = scale.period <= 0.0F && scale.transfer == other.transfer && (scale.transfer == shading_value_transfer_linear || !bent);
    return alike ? shading_value_scale_share_at(scale, coordinate) : shading_value_scale_share(scale, shading_value_scale_at_coordinate(other, coordinate));
}

// --- [BANDS]

MEANING("The scale with its range cut into a number of equal bands") MEMBER(shading_value_scale, banded(self:into:)) static inline shading_value_scale shading_value_scale_banded(
    const shading_value_scale scale, const float bands) {
    const float span = shading_value_scale_coordinate(scale, scale.highest) - shading_value_scale_coordinate(scale, scale.lowest);
    const shading_value_scale banded = {scale.lowest, scale.highest, scale.middle, scale.period, scale.strength, scale.lowest, bands > 0.0F ? SCALAR(fabs)(span) / bands : 0.0F, 1.0F, scale.transfer};
    return banded;
}

MEANING("A share held between 0 and 1") static inline float shading_value_scale_clipped(const float share) { return SCALAR(fmin)(SCALAR(fmax)(share, 0.0F), 1.0F); }

MEANING("Band between two edges, named by the number of the edge below it") static inline shading_value_band shading_value_scale_band_at(const shading_value_scale scale, const float number) {
    const float origin = shading_value_scale_coordinate(scale, scale.origin);
    const float below = shading_value_scale_clipped(shading_value_scale_share_at(scale, origin + number * scale.interval));
    const float above = shading_value_scale_clipped(shading_value_scale_share_at(scale, origin + (number + 1.0F) * scale.interval));
    const shading_value_band band = {SCALAR(fmin)(below, above), SCALAR(fmax)(below, above), 0.5F * (below + above)};
    return band;
}

static inline shading_value_band shading_value_scale_band(const shading_value_scale scale, const float share) {
    const float rounding = 0x1p-12F;
    const float origin = shading_value_scale_coordinate(scale, scale.origin);
    const float start = (shading_value_scale_coordinate_at(scale, 0.0F) - origin) / scale.interval;
    const float end = (shading_value_scale_coordinate_at(scale, 1.0F) - origin) / scale.interval;
    const float least = SCALAR(floor)(SCALAR(fmin)(start, end) + rounding);
    const float most = SCALAR(ceil)(SCALAR(fmax)(start, end) - rounding) - 1.0F;
    const float place = SCALAR(floor)((shading_value_scale_coordinate_at(scale, share) - origin) / scale.interval);
    const shading_value_band held = shading_value_scale_band_at(scale, SCALAR(fmin)(SCALAR(fmax)(place, least), most));
    const float first = shading_value_scale_band_at(scale, start < end ? least : most).share;
    const float last = shading_value_scale_band_at(scale, start < end ? most : least).share;
    const float repeats = scale.period > 0.0F ? SCALAR(fmax)(SCALAR(floor)(shading_value_scale_coordinate(scale, scale.period) / scale.interval + 0.5F), 1.0F) : 1.0F;
    const float around = place - repeats * SCALAR(floor)(place / repeats);
    const float wrapped = shading_value_scale_share_at(scale, origin + (around + 0.5F) * scale.interval);
    const float lower = first < 0.5F ? 0.5F * (held.share - first) / (0.5F - first) : held.share;
    const float upper = last > 0.5F ? 0.5F + 0.5F * (held.share - 0.5F) / (last - 0.5F) : held.share;
    const shading_value_band inside = {held.start, held.end, scale.period > 0.0F ? wrapped - SCALAR(floor)(wrapped) : held.share < 0.5F ? lower : upper};
    const shading_value_band before = {share, 0.0F, -1.0F};
    const shading_value_band after = {1.0F, share, 2.0F};
    return share < 0.0F ? before : share > 1.0F ? after : inside;
}

#ifndef __METAL_VERSION__

// --- [TICKS]

static inline float shading_value_tick_number(const shading_value_ticks ticks, const float value) {
    const float decades = SCALAR(log10)(SCALAR(fabs)(value) / (ticks.transfer == shading_value_transfer_symmetric ? ticks.unit : 1.0F)) / ticks.step;
    const float decade = SCALAR(floor)(decades);
    const float leading = SCALAR(pow)(10.0F, decades - decade);
    const float among_three = leading < 2.0F ? leading - 1.0F : leading < 5.0F ? 1.0F + (leading - 2.0F) / 3.0F : 2.0F + (leading - 5.0F) / 5.0F;
    const float among = ticks.divisions > 3.0F ? leading - 1.0F : ticks.divisions > 1.0F ? among_three : decades - decade;
    const float beyond = SCALAR(fabs)(value) < ticks.unit ? SCALAR(fabs)(value) / ticks.unit : 1.0F + decades;
    switch (ticks.transfer) {
    case shading_value_transfer_logarithmic:
        return decade * ticks.divisions + among;
    case shading_value_transfer_symmetric:
        return SCALAR(copysign)(beyond, value);
    case shading_value_transfer_linear:
    case shading_value_transfer_ranked:
    case shading_value_transfer_power:
        return value / ticks.step;
    }
    return value / ticks.step;
}

MEANING("Value of a tick by its number, counted from the first") MEMBER(shading_value_ticks, value(self:at:)) static inline float shading_value_tick(
    const shading_value_ticks ticks, const float number) {
    const float at = ticks.first + number;
    const float decade = SCALAR(floor)(at / ticks.divisions);
    const float among = at - decade * ticks.divisions;
    const float leading = ticks.divisions > 3.0F ? 1.0F + among : 1.0F + among * among;
    const float beyond = ticks.unit * SCALAR(pow)(10.0F, (SCALAR(fabs)(at) - 1.0F) * ticks.step);
    switch (ticks.transfer) {
    case shading_value_transfer_logarithmic:
        return ticks.unit * leading * SCALAR(pow)(10.0F, decade * ticks.step);
    case shading_value_transfer_symmetric:
        return SCALAR(fabs)(at) < 0.5F ? 0.0F : SCALAR(copysign)(beyond, at);
    case shading_value_transfer_linear:
    case shading_value_transfer_ranked:
    case shading_value_transfer_power:
        return at * ticks.step;
    }
    return at * ticks.step;
}

MEANING("Round values that mark a scale, at most about as many as asked for") MEMBER(shading_value_scale, ticks(self:atMost:)) static inline shading_value_ticks shading_value_scale_ticks(
    const shading_value_scale scale, const float requested) {
    const float most = SCALAR(fmax)(requested, 1.0F);
    const float low = SCALAR(fmin)(scale.lowest, scale.highest);
    const float high = SCALAR(fmax)(scale.lowest, scale.highest);
    const float even = (high - low) / most;
    const float power = even > 0.0F ? SCALAR(pow)(10.0F, SCALAR(floor)(SCALAR(log10)(even))) : 1.0F;
    const float ratio = even / power;
    const float round = power * (ratio > 5.001F ? 10.0F : ratio > 2.001F ? 5.0F : ratio > 1.001F ? 2.0F : 1.0F);
    const float alone = low > 0.0F || low < 0.0F ? low : 1.0F;
    const shading_value_ticks straight = {0.0F, 0.0F, even > 0.0F ? round : alone, 1.0F, 1.0F, shading_value_transfer_linear};
    const float side = shading_value_scale_side(scale);
    const float decades = SCALAR(fabs)(shading_value_scale_coordinate(scale, high) - shading_value_scale_coordinate(scale, low));
    const float divisions = 9.0F * decades <= most ? 9.0F : 3.0F * decades <= most ? 3.0F : 1.0F;
    const shading_value_ticks logarithmic = {0.0F, 0.0F, divisions > 1.0F ? 1.0F : SCALAR(ceil)(decades / most), divisions, side, shading_value_transfer_logarithmic};
    const float reach = SCALAR(log10)(1.0F + SCALAR(fmax)(SCALAR(fabs)(low), SCALAR(fabs)(high)) / scale.strength);
    const shading_value_ticks symmetric = {0.0F, 0.0F, SCALAR(fmax)(SCALAR(ceil)(2.0F * reach / most), 1.0F), 1.0F, scale.strength, shading_value_transfer_symmetric};
    const bool wide = scale.transfer == shading_value_transfer_logarithmic && decades > 0.4F;
    const shading_value_ticks spacing = wide ? logarithmic : scale.transfer == shading_value_transfer_symmetric ? symmetric : straight;
    const float rounding = 0x1p-10F;
    const float start = shading_value_tick_number(spacing, low);
    const float end = shading_value_tick_number(spacing, high);
    const float first = SCALAR(ceil)(SCALAR(fmin)(start, end) - rounding);
    const float count = SCALAR(fmax)(SCALAR(floor)(SCALAR(fmax)(start, end) + rounding) - first + 1.0F, 0.0F);
    const shading_value_ticks ticks = {first, requested > 0.0F ? count : 0.0F, spacing.step, spacing.divisions, spacing.unit, spacing.transfer};
    return ticks;
}

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Value_colors {
    shading_value_scale scale;
    shading_texture_table ranks;
    field_response response;

    static auto of(const shading_value_scale scale, const shading_texture_table ranks, const field_response response, const device field_knot* const knots) -> Value_colors {
        return {scale, ranks, {{knots, response.knots.count, 0U}, response.blend, response.measure}};
    }

    auto share(const float value) const -> float { return shading_value_scale_share(scale, scale.transfer == shading_value_transfer_ranked ? ranked(value) : value); }

    auto ranked(const float value) const -> float {
        const uint count = ranks.get_width();
        const uint last = metal::subsat(count, 1U);
        const auto held = [&](const uint index) { return ranks.read(uint2(index, 0U)).r; };
        const uint above = partition_point(0U, count, [&](const uint index) { return held(index) <= value; });
        const auto between = [&] {
            const uint low = metal::min(above, last) - 1U;
            const float2 ends(held(low), held(low + 1U));
            return (float(low) + metal::saturate(safe_div(value - ends.x, ends.y - ends.x, float(value >= ends.y)))) / float(last);
        };
        return above == 0U ? -1.0F : value > held(last) ? 2.0F : last == 0U ? 0.5F : between();
    }

    auto averaged(const float2 range) const -> float4 {
        const float width = range.y - range.x;
        return response(0.5F * (range.x + range.y), width * width / 12.0F);
    }

    auto within(const float2 range) const -> float4 {
        constexpr float closing = 0x1p-20F;
        const float reach = range.y - range.x;
        const auto banded = [&] {
            const shading_value_band first = shading_value_scale_band(scale, range.x);
            const shading_value_band last = shading_value_scale_band(scale, range.y - closing);
            const float low = metal::min(first.end, range.y);
            const float high = metal::max(last.start, low);
            const auto part = [&](const shading_value_band band, const float2 seen) {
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
        return scale.period > 0.0F && metal::abs(scale.highest - scale.lowest) > 0.0F ? around() : within(share + 0.5F * float2(-reach, reach));
    }

    auto at(const float value, const float change = 0.0F) const -> float4 {
        const auto straight = [&] {
            const float2 ends(share(value - 0.5F * change), share(value + 0.5F * change));
            return over(0.5F * (ends.x + ends.y), metal::abs(ends.y - ends.x));
        };
        const float turned = scale.period > 0.0F ? metal::abs(safe_div(change, scale.highest - scale.lowest)) : 0.0F;
        return change != 0.0F && scale.period <= 0.0F ? straight() : over(share(value), turned);
    }

    auto across(const float value, const float2 slope) const -> float4 {
        const float level = shading_value_scale_coordinate(scale, value);
        const float half_step = 0.5F * (slope.x + slope.y);
        const auto change = [&] { return shading_value_scale_at_coordinate(scale, level + half_step) - shading_value_scale_at_coordinate(scale, level - half_step); };
        return at(value, half_step > 0.0F ? change() : 0.0F);
    }
};

#endif
