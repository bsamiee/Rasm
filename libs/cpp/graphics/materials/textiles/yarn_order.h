#pragma once

#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) material_yarn_dye {
    packed_float3 color COLOR("Color it gives a mass of the yarn, linear Rec.709");
} material_yarn_dye;

ROWS(material_yarn_dye);

typedef struct SUBJECT(pattern) material_yarn_run {
    uint32_t count PARAMETER(parameter_unit_one, 0, 65535, "Yarns in the run, 0 for empty dents as wide as the pitch");
    uint32_t yarn ENTRY("creel", "Yarn the run is wound from, 0 the usual one");
    uint32_t dye ENTRY("dyes", "Dye of the run, 0 the yarn's own color");
    uint32_t fade PARAMETER(parameter_unit_one, 0, 65535, "Yarns over which it gives way to the next run thread by thread, 0 for a clean edge");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from one yarn of the run to the next, 0 for the usual one of that yarn") USUAL(0.0F, 0.003F);
} material_yarn_run;

ROWS(material_yarn_run);

typedef struct SUBJECT(pattern) material_yarn_order {
    material_yarn_run_rows runs MEANING("Runs of yarn side by side, none for one yarn throughout");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where the order turns back at its ends, as a tartan does");
    uint32_t reserved;
} material_yarn_order;

#ifdef __METAL_VERSION__

#include "graphics/shading/random/hash.h"

struct Order_extent {
    float yarns;
    float length;
};

struct Wound_yarn {
    float number;
    float center;
    float pitch;
    float place;
    float count;
    float side;
    uint yarn;
    uint dye;
};

struct Even_pitch {
    auto operator()(const material_yarn_run) const -> float { return 1.0F; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SEQUENCES]

template <typename State, typename Measure, typename Step>
static inline auto sequence_fold(const uint count, const bool mirrored, const float2 ends, const State start, const Measure measure, const Step step) -> State {
    struct Passed {
        State state;
        float before;
    };

    const Steps<field_rows_limit> items(count);
    const float sides = mirrored ? 2.0F : 1.0F;
    const float period = sides * fold(items, 0.0F, [&](const uint index, const float sum) { return sum + measure(index); });
    const float2 turns = metal::floor(ends / period);
    const float2 inside = ends - period * turns;
    return fold(items, Passed{start, 0.0F}, [&](const uint index, const Passed held) {
        const float breadth = measure(index);
        const auto reached = [&](const float from) { return metal::clamp(inside - from, 0.0F, breadth); };
        const float2 part = reached(held.before) + (sides - 1.0F) * reached(period - held.before - breadth);
        const float amount = sides * breadth * (turns.y - turns.x) + part.y - part.x;
        return Passed{step(held.state, index, amount / (ends.y - ends.x)), held.before + breadth};
    }).state;
}

// --- [ORDERS]

static inline auto order_runs(const material_yarn_order& order) -> uint { return metal::max(order.runs.count, 1U); }

static inline auto order_run(const material_yarn_order& order, const uint index) -> material_yarn_run {
    return order.runs.count > 0U ? material_yarn_run(order.runs.first[index]) : material_yarn_run{1U, 0U, 0U, 0U, 0.0F};
}

template <typename Pitch = Even_pitch>
static inline auto order_extent(const material_yarn_order& order, const Pitch pitch = {}) -> Order_extent {
    const Order_extent once = fold(Steps<field_rows_limit>(order_runs(order)), Order_extent{0.0F, 0.0F}, [&](const uint index, const Order_extent sum) {
        const material_yarn_run run = order_run(order, index);
        return Order_extent{sum.yarns + float(run.count), sum.length + float(metal::max(run.count, 1U)) * pitch(run)};
    });
    const float sides = order.mirrored != 0U ? 2.0F : 1.0F;
    return {metal::max(sides * once.yarns, 1.0F), sides * once.length};
}

template <bool Numbered, typename Pitch = Even_pitch>
static inline auto wound_yarn(const material_yarn_order& order, const Order_extent whole, const float at, const uint seed, const Pitch pitch = {}) -> Wound_yarn {
    struct Walk {
        uint run;
        float yarns;
        float length;
    };

    const uint runs = order_runs(order);
    const float period = Numbered ? whole.yarns : whole.length;
    const float turn = metal::floor(at / period);
    const float inside = at - period * turn;
    const bool back = order.mirrored != 0U && inside >= 0.5F * period;
    const float sought = back ? period - inside - float(Numbered) : inside;
    const auto passed = [&](const Walk held) -> Walk {
        const material_yarn_run run = order_run(order, held.run);
        return {held.run + 1U, held.yarns + float(run.count), held.length + float(metal::max(run.count, 1U)) * pitch(run)};
    };
    const Walk found = fold(
        Steps<field_rows_limit>(runs - 1U),
        Walk{0U, 0.0F, 0.0F},
        [&](const uint, const Walk held) { return passed(held); },
        [&](const Walk held) {
            const Walk next = passed(held);
            return sought >= (Numbered ? next.yarns : next.length);
        });
    const material_yarn_run own = order_run(order, found.run);
    const float step = pitch(own);
    const float count = float(own.count);
    const float place = metal::clamp(Numbered ? sought - found.yarns : metal::floor((sought - found.length) / step), 0.0F, metal::max(count - 1.0F, 0.0F));
    const float center = found.length + (place + 0.5F) * step;
    const float index = found.yarns + place;
    const float number = turn * whole.yarns + (back ? whole.yarns - 1.0F - index : index);
    const auto beside = [&](const uint run, const bool open) {
        const uint next = (found.run + run) % runs;
        return open || order.mirrored == 0U ? next : found.run;
    };
    const auto given_way = [&]() -> material_yarn_run {
        const material_yarn_run after = order_run(order, beside(1U, found.run + 1U < runs));
        const material_yarn_run before = order_run(order, beside(runs - 1U, found.run > 0U));
        const float draw = unit_draws(as_type<uint>(int(number)), seed).x;
        const float2 left = 0.5F - (float2(count - place, place + 1.0F) - 0.5F) / metal::max(metal::min(float2(own.fade, before.fade), 2.0F * count), FLT_MIN);
        return draw < left.x ? after : 1.0F - draw < left.y ? before : own;
    };
    const material_yarn_run spun = runs > 1U && count > 0.0F ? given_way() : own;
    return {
        .number = number,
        .center = turn * whole.length + (back ? whole.length - center : center),
        .pitch = step,
        .place = place,
        .count = count,
        .side = back ? -1.0F : 1.0F,
        .yarn = spun.yarn,
        .dye = spun.dye
    };
}

static inline auto dyed_yarn(const material_yarn_dye_rows& dyes, const uint dye, const float3 own) -> float3 { return dye > 0U && dye <= dyes.count ? float3(dyes.first[dye - 1U].color) : own; }

static inline auto order_color(const material_yarn_order& order, const float3 own, const material_yarn_dye_rows& dyes, const float2 ends) -> float3 {
    const auto counted = [&](const uint index) { return float(order_run(order, index).count); };
    const auto summed = [&](const float3 sum, const uint index, const float share) { return sum + share * dyed_yarn(dyes, order_run(order, index).dye, own); };
    return order.runs.count > 0U ? sequence_fold(order.runs.count, order.mirrored != 0U, ends, float3(0.0F), counted, summed) : own;
}

// --- [REPEATS]

static inline auto yarn_repeat(const uint first, const uint second) -> uint {
    const uint2 common = fold(Steps<32U>(), uint2(first, second), [](const uint, const uint2 held) { return uint2(held.y, held.x % held.y); }, [](const uint2 held) { return held.y > 0U; });
    const ulong common_period = ulong(first / common.x) * second;
    return second > 0U && common_period <= ulong(1U << 24U) ? uint(common_period) : first;
}

#endif
