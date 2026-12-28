#pragma once

#include "graphics/imaging/color/grading.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/analysis/sorting.h"
#include "graphics/shading/numerics/iteration.h"
#else
#include "graphics/scheduling/plan.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { sort_view_run = 1U << 10U, sort_walk_taps = 1U << 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_sort_role : uint32_t {
    imaging_sort_role_scene MEANING("Picture whose pixels move"),
    imaging_sort_role_mask MEANING("Where pixels may move, in red. Everywhere where absent"),
    imaging_sort_role_share MEANING("Share of its way each pixel goes, in red"),
    imaging_sort_role_motion MEANING("Picture of motion the runs follow, in place of straight lines"),
    imaging_sort_role_keys MEANING("Table of the lines, one to a row, with the key of each pixel"),
    imaging_sort_role_moves MEANING("Pixels right and down from each pixel to the one it takes. Animate it, or give another picture the same shuffle"),
    imaging_sort_role_picture
} imaging_sort_role;

typedef enum __attribute__((enum_extensibility(closed))) Sort_metric : uint32_t { sort_metric_hue, sort_metric_saturation, sort_metric_luma } Sort_metric;

typedef struct Spans_parameters {
    Sort_metric metric;
    Grading_style_parameters style;
    shading_color_encoding encoding MEANING("Form of the stored picture, whose light the metric measures");
    packed_float3 luminance;
    float low MEANING("Least value a run holds. Above high, runs pass through the seam of the hue circle");
    float high MEANING("Greatest value a run holds");
    uint32_t descending MEANING("1 to order each run from its greatest value along the heading");
    float jitter MEANING("Farthest both limits stray from line to line, in the units of the metric");
    uint32_t length MEANING("Pixels after which a run ends and the next begins, 0 for no limit");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that length by which the ends of runs stray");
    float angle PARAMETER(parameter_unit_radian,
        -6.2831853F,
        6.2831853F,
        "Heading of the lines, 0 to the right and a quarter turn down. A line steps aside by whole pixels, so each pixel lies on one line and keeps its color. The table of lines has the extent of "
        "the picture, turned for upright lines");
    metal_seed_parameters seed;
} Spans_parameters;

static_assert(sizeof(Spans_parameters) == 144U && alignof(Spans_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_sort_plan(const Spans_parameters* _Nonnull spans,
    const motion_field* _Nullable motion,
    const metal_varying_parameters* _Nullable share,
    const scheduling_request* _Nonnull request,
    void* _Nullable storage,
    size_t size,
    scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

namespace sorting {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint absent = ~0U;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Key>
[[gnu::always_inline]] static inline auto selected(const Key key, const int first, const uint count, const uint rank, const uint own) -> int {
    constexpr uint digit_bits = 4U;
    constexpr uint key_bits = CHAR_BIT * sizeof(uint);
    const auto each_key = [&](const auto start, const auto step, const auto... continuing) __attribute__((always_inline)) {
        return fold(Steps<sort_view_run>(count), start, [&](const uint at, const auto held) { return step(at, key(first + int(at)), held); }, continuing...);
    };
    const auto bucket = [](const uint4 counts, const uint wanted) {
        const uint4 before(0U, counts.x, counts.x + counts.y, counts.x + counts.y + counts.z);
        const uint lane = uint(wanted >= before.y) + uint(wanted >= before.z) + uint(wanted >= before.w);
        return uint2(lane, wanted - before[lane]);
    };
    const uint2 range = each_key(uint2(own), [](const uint, const uint value, const uint2 held) { return uint2(metal::min(held.x, value), metal::max(held.y, value)); });
    const uint difference = range.x ^ range.y;
    const uint top = difference == 0U ? 0U : (key_bits - 1U - metal::clz(difference)) & ~(digit_bits - 1U);
    const auto refined = [&](const uint step, const uint3 held) {
        const uint shift = top - digit_bits * step;
        const auto counts = each_key(metal::array<uint4, 4>{}, [&](const uint, const uint value, const metal::array<uint4, 4> tally) {
            const uint digit = (value >> shift) & ((1U << digit_bits) - 1U);
            const bool alike = (value >> shift) >> digit_bits == held.x;
            return collected<4U>([&](const uint group) { return tally[group] + uint4(alike && (uint4(0U, 1U, 2U, 3U) + 4U * group == digit)); });
        });
        const auto total = [&](const uint group) { return counts[group].x + counts[group].y + counts[group].z + counts[group].w; };
        const uint2 group = bucket(uint4(total(0U), total(1U), total(2U), total(3U)), held.y);
        const uint2 local = bucket(counts[group.x], group.y);
        return uint3((held.x << digit_bits) | (4U * group.x + local.x), local.y, counts[group.x][local.x] == 1U ? shift : shift == 0U ? 0U : key_bits);
    };
    const auto located = [&] {
        const uint3 match =
            fold(Steps<key_bits / digit_bits>(top / digit_bits + 1U), uint3((range.x >> top) >> digit_bits, rank, key_bits), refined, [](const uint3 held) { return held.z == key_bits; });
        const auto next = [&](const uint at, const uint value, const uint2 held) {
            const bool equal = value >> match.z == match.x;
            return uint2(held.x + uint(equal), equal && held.x == match.y ? at : held.y);
        };
        return first + int(each_key(uint2(0U), next, [&](const uint2 held) { return held.x <= match.y; }).y);
    };
    return difference == 0U ? first + int(rank) : located();
}

// --- [TYPES] ---------------------------------------------------------------------------

struct Lines {
    bool upright;
    bool reversed;
    float slope;
    int breadth;

    static auto over(const float angle, const uint2 picture, const uint2 table) -> Lines {
        const float2 heading = bearing(angle);
        const bool upright = metal::any(table != picture) || (picture.x == picture.y && metal::abs(heading.y) > metal::abs(heading.x));
        const float2 axis = upright ? heading.yx : heading;
        return {upright, axis.x < 0.0F, axis.y / axis.x, int(upright ? picture.x : picture.y)};
    }

    auto aside(const int along) const -> int { return int(metal::floor(metal::fma(slope, float(along), 0.5F))); }

    auto wrapped(const int across) const -> int {
        const int rest = across % breadth;
        return rest < 0 ? rest + breadth : rest;
    }

    auto pixel(const int2 at) const -> int2 {
        const int2 placed(at.x, wrapped(at.y + aside(at.x)));
        return upright ? placed.yx : placed;
    }

    auto place(const int2 pixel) const -> int2 {
        const int2 turned = upright ? pixel.yx : pixel;
        return int2(turned.x, wrapped(turned.y - aside(turned.x)));
    }

    auto line(const int2 at) const -> int { return wrapped(at.y + aside(at.x)) - aside(at.x); }
};

struct Spans {
    Spans_parameters record;
    uint field;
    bool descending;

    static auto of(const Spans_parameters record, const bool reversed) -> Spans { return {record, seeded(record.seed), (record.descending != 0U) != reversed}; }

    auto measured(const float4 light) const -> float {
        const float3 weights = float3(record.luminance);
        switch (record.metric) {
        case sort_metric_hue:
            return hexcone_hue(light.rgb);
        case sort_metric_saturation:
            return to_hsy(unpremultiply(light).rgb, weights, record.style).y;
        case sort_metric_luma:
            return metal::dot(light.rgb, weights) / association(light.a);
        }
    }

    auto shift(const int line) const -> float { return record.jitter > 0.0F ? record.jitter * (2.0F * unit_draws(int4(0, line, 0, 0), field).x - 1.0F) : 0.0F; }

    auto key(const float4 light, const float moved) const -> float4 {
        const auto held = [&] {
            const float metric = measured(light) - moved;
            return span_key(record.metric == sort_metric_hue ? metal::fract(metric) : metric, record.low, record.high, descending);
        };
        return light.a > 0.0F && present(light) && record.length != 1U ? held() : float4(0.0F);
    }

    auto order(const float4 key) const -> uint {
        const uint first = record.low > record.high ? ordered_float(descending ? -record.high : record.low) : 0U;
        const uint rank = ordered_float(key.x);
        return key.y != float(span_place_outside) ? rank - first - uint(rank < first) : absent;
    }

    // --- [RUNS]

    auto edge(const int run, const int line) const -> int {
        const float phase = record.raggedness > 0.0F ? record.raggedness * (unit_draws(int4(run, line, 0, 0), field).x - 0.5F) : 0.0F;
        return run * int(record.length) + int(metal::round(phase * float(record.length)));
    }

    auto run(const int2 at) const -> int {
        const int nearest = at.x / int(record.length);
        return at.x < edge(nearest, at.y) ? nearest - 1 : at.x >= edge(nearest + 1, at.y) ? nearest + 1 : nearest;
    }

    auto starts(const int2 at) const -> bool { return record.length > 1U && at.x > 0 && run(at) != run(at - int2(1, 0)); }

    template <typename Light>
    [[gnu::always_inline]] auto sorted_place(const int2 at, const int extent, const Light light) const -> int {
        constexpr uint cached_keys = 64U;
        const float moved = shift(at.y);
        const bool limited = record.length > 1U;
        const int own_run = limited ? run(at) : 0;
        const int first = limited ? metal::max(0, edge(own_run, at.y)) : 0;
        const int last = limited ? metal::min(extent, edge(own_run + 1, at.y)) : extent;
        const auto ordered = [&](const int index) __attribute__((always_inline)) { return order(key(light(index), moved)); };
        const uint own = ordered(at.x);
        const auto walked = [&](const int stop, const int step) {
            const int next = at.x + step;
            return fold(
                       Steps<sort_view_run>(uint(metal::abs(stop - next))), next, [=](const uint, const int held) { return held + step; }, [&](const int held) { return ordered(held) != absent; })
                   - step;
        };
        const auto sorted = [&] {
            const int low = walked(first - 1, -1);
            const uint count = uint(walked(last, 1) - low + 1);
            const auto chosen = [&](const auto read) __attribute__((always_inline)) { return selected(read, low, count, uint(at.x - low), own); };
            const auto cached = [&] {
                metal::array<uint, cached_keys> keys;
                each(Steps<cached_keys>(count), [&](const uint index) { keys[index] = ordered(low + int(index)); });
                return chosen([&](const int index) { return keys[uint(index - low)]; });
            };
            return count <= 1U ? at.x : count <= cached_keys ? cached() : chosen(ordered);
        };
        return own != absent && at.x >= first && at.x < last && last - first <= int(sort_view_run) ? sorted() : at.x;
    }
};

}
#endif
