#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/analysis/sorting.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    imaging_sort_view_run MEMBER(imaging_spans, view_run) = 1U << 10U,
    imaging_sort_walk_taps MEMBER(imaging_spans, walk_taps) = 1U << 8U,
    imaging_sort_heading_cell = 4U,
    imaging_sort_constant_path = 0U
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) imaging_spans {
    imaging_measure measure MEANING("What bounds each run and orders its pixels, taken from linear light");
    shading_color_encoding encoding MEANING("Form of the stored picture");
    imaging_light_weights light;
    uint32_t stops MEANING("1 to measure in stops");
    float low PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Least value a run holds. Above high, runs pass through the seam of the hue circle") USUAL(0.0F, 1.0F);
    float high PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Greatest value a run holds") USUAL(0.0F, 1.0F);
    float margin PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Distance past a limit at which a pixel that was in a run leaves it, so grain at the limit splits no run from frame to frame")
        USUAL(0.0F, 0.1F);
    uint32_t descending MEANING("1 to order each run from its greatest value along the heading");
    float jitter PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Farthest both limits stray from line to line, in the unit of the measure") USUAL(0.0F, 0.3F);
    uint32_t length PARAMETER(parameter_unit_pixel, 0, 536870911, "Pixels after which a run ends and the next begins, 0 for no limit") USUAL(0, 1000);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that length by which the ends of runs stray");
    float angle PARAMETER(parameter_unit_radian,
        -__FLT_MAX__,
        __FLT_MAX__,
        "Heading of the lines, 0 to the right and a quarter turn down. A line steps aside by whole pixels, so each pixel lies on one line and keeps its color") USUAL(-6.2831853F, 6.2831853F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its way each pixel goes");
    shading_random_seed seed;
} imaging_spans;

typedef enum __attribute__((enum_extensibility(closed))) imaging_sort_path : uint32_t {
    imaging_sort_path_lines MEANING("The table of sorted lines says where each pixel comes from"),
    imaging_sort_path_field MEANING("Each pixel walks along the headings, over the levels"),
    imaging_sort_path_held MEANING("The moves are given")
} imaging_sort_path;

typedef struct imaging_sort_frame {
    shading_kernel_origin origin MEANING("First pixel of the picture in the whole one, from whose corner lines and runs count");
    uint32_t width MEANING("Width and height of the picture");
    uint32_t height;
    uint32_t upright MEANING("1 where the lines run up or down. The rows of their table are then as long as the picture is high");
    uint32_t follows MEANING("1 where runs follow headings in place of lines");
    uint32_t first MEANING("First line the table holds, as a large picture is sorted in bands of lines");
    float kept MEANING("Share of the earlier levels and headings that stays");
    float interval MEANING("Seconds since the frame they come from");
} imaging_sort_frame;

static_assert(sizeof(imaging_spans) == 72U && alignof(imaging_spans) == 4U && __builtin_offsetof(imaging_spans, low) == 24U && __builtin_offsetof(imaging_spans, seed) == 60U);
static_assert(sizeof(imaging_sort_frame) == 36U && alignof(imaging_sort_frame) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) imaging_sort_role : uint32_t {
    imaging_sort_role_scene MEANING("Picture whose pixels move"),
    imaging_sort_role_mask MEANING("Where pixels may move, in red, as a selection gives it. Everywhere where absent"),
    imaging_sort_role_share MEANING("Share of its way each pixel goes, in red"),
    imaging_sort_role_motion MEANING("Motion of this clip or another, the direction of form or a drawn stroke, which the runs follow in place of straight lines"),
    imaging_sort_role_levels MEANING("Level of each pixel, then above a half where it lies in a run"),
    imaging_sort_role_moves
    MEANING("Pixels right and down from each pixel to the one it takes, as the offsets of a warp read them at nearest sampling. Animate it, or give another picture the same shuffle"),
    imaging_sort_role_picture
} imaging_sort_role;

typedef struct SUBJECT(pattern) imaging_sort {
    imaging_spans spans;
    const shading_motion_field* _Nullable motion MEANING("What the picture of motion holds. Null for straight lines");
    float hold PARAMETER(
        parameter_unit_second, 0.0F, INFINITY, "Time over which runs give way to those of a new picture, through a cut as well. They move with the motion meanwhile. 0 takes each picture as it is")
        USUAL(0.0F, 2.0F);
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time since the frame before");
    shading_kernel_origin origin SUPPLIED("First pixel of the picture in the whole one, for a part of it. A run without a length can cross the whole picture, so its lines want all of it");
} imaging_sort;

[[gnu::nothrow]] MEANING("Passes that sort the pixels of a picture in runs along lines or along a field") size_t imaging_sort_plan(
    const imaging_sort* _Nonnull sort, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

MEANING("Farthest a pixel can take its color from, right and down in pixels. Past any picture along a line without a length after which its runs end") static inline packed_float2 imaging_sort_reach(
    const imaging_spans spans, const uint32_t follows) {
    const float length = STATIC_CAST(float, spans.length);
    const float walk = 0.5F * (spans.length > 0U ? length : STATIC_CAST(float, imaging_sort_walk_taps));
    const float run = spans.length > 0U ? length + 2.0F * __builtin_ceilf(0.5F * length * spans.raggedness) : __FLT_MAX__;
    const float across = __builtin_fabsf(__builtin_cosf(spans.angle));
    const float down = __builtin_fabsf(__builtin_sinf(spans.angle));
    const float longest = across > down ? across : down;
    const packed_float2 reach = {follows != 0U ? walk : run * (across / longest), follows != 0U ? walk : run * (down / longest)};
    return reach;
}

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
        return fold(Steps<imaging_sort_view_run>(count), start, [&](const uint at, const auto held) { return step(at, key(first + int(at)), held); }, continuing...);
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
        const auto alike = [&](const uint digit) { return counts[digit / 4U][digit % 4U]; };
        const auto passed = [&](const uint digit, const uint2 left) { return uint2(digit + 1U, left.y - alike(digit)); };
        const uint2 found = fold(Steps<(1U << digit_bits) - 1U>(), uint2(0U, held.y), passed, [&](const uint2 left) { return left.y >= alike(left.x); });
        return uint3((held.x << digit_bits) | found.x, found.y, alike(found.x) == 1U ? shift : shift == 0U ? 0U : key_bits);
    };
    const uint3 match = fold(Steps<key_bits / digit_bits>(top / digit_bits + 1U), uint3((range.x >> top) >> digit_bits, rank, key_bits), refined, [](const uint3 held) { return held.z == key_bits; });
    const auto next = [&](const uint at, const uint value, const uint2 held) {
        const bool equal = value >> match.z == match.x;
        return uint2(held.x + uint(equal), equal && held.x == match.y ? at : held.y);
    };
    return first + int(each_key(uint2(0U), next, [&](const uint2 held) { return held.x <= match.y; }).y);
}

// --- [TYPES] ---------------------------------------------------------------------------

struct Lines {
    bool upright;
    bool reversed;
    float slope;
    int breadth;
    int2 first;

    static auto over(const float angle, const uint2 picture, const bool upright, const uint2 origin = uint2(0U)) -> Lines {
        const float2 heading = bearing(angle);
        const float2 axis = upright ? heading.yx : heading;
        return {upright, axis.x < 0.0F, axis.y / axis.x, int(upright ? picture.x : picture.y), int2(upright ? origin.yx : origin)};
    }

    auto aside(const int along) const -> int { return int(metal::floor(metal::fma(slope, float(along + first.x), 0.5F))) - first.y; }

    auto wrapped(const int across) const -> int { return wrapped_index(shading_texture_wrap_periodic, across, breadth); }

    auto pixel(const int2 at) const -> int2 {
        const int2 placed(at.x, wrapped(at.y + aside(at.x)));
        return upright ? placed.yx : placed;
    }

    auto place(const int2 pixel) const -> int2 {
        const int2 turned = upright ? pixel.yx : pixel;
        return int2(turned.x, wrapped(turned.y - aside(turned.x)));
    }

    auto counted(const int2 at) const -> int2 { return int2(at.x + first.x, wrapped(at.y + aside(at.x)) - aside(at.x)); }
};

struct Spans {
    imaging_spans record;
    uint field;
    bool descending;

    static auto of(const imaging_spans record, const bool reversed) -> Spans { return {record, seeded(record.seed), (record.descending != 0U) != reversed}; }

    // --- [LEVELS]

    auto level(const float4 light, const float moved = 0.0F) const -> float {
        const float value = light.a > 0.0F && present(light) ? measured(record.measure, record.light, unpremultiply(light)) : NAN;
        const float stated = (record.stops != 0U ? light_stops(value) : value) - moved;
        return present(circular(record.measure) ? metal::fract(stated) : stated, !metal::isnan(value));
    }

    auto shift(const int line) const -> float { return record.jitter > 0.0F ? record.jitter * (2.0F * unit_draws(int4(0, line, 0, 0), field).x - 1.0F) : 0.0F; }

    auto wrapped() const -> bool { return record.low > record.high; }

    auto holds(const float level, const float margin = 0.0F) const -> bool {
        const bool2 within(level >= record.low - margin, level <= record.high + margin);
        return record.length != 1U && (wrapped() ? metal::any(within) : metal::all(within));
    }

    auto seam() const -> float { return 0.5F * (record.low + record.high); }

    auto key(const float2 level) const -> float4 {
        const bool later = wrapped() && (level.x > seam()) == descending;
        return level.y > 0.5F ? float4(descending ? -level.x : level.x, float(imaging_span_place_member), float(later), 0.0F) : float4(0.0F);
    }

    auto order(const float level, const bool held) const -> uint {
        const uint first = wrapped() ? ordered_float(descending ? -seam() : seam()) : 0U;
        const uint rank = ordered_float(descending ? -level : level);
        return held ? rank - first - uint(rank < first) : absent;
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

    auto starts(const int2 at) const -> bool { return record.length > 1U && run(at) != run(at - int2(1, 0)); }

    template <typename Light>
    [[gnu::always_inline]] auto sorted_place(const int2 at, const int extent, const Light light) const -> int {
        constexpr uint cached_keys = 64U;
        const float moved = shift(at.y);
        const bool limited = record.length > 1U;
        const int first = limited ? metal::max(0, edge(run(at), at.y)) : 0;
        const int last = limited ? metal::min(extent, edge(run(at) + 1, at.y)) : extent;
        const auto ordered = [&](const int index) __attribute__((always_inline)) {
            const float held = level(light(index), moved);
            return order(held, holds(held));
        };
        const uint own = ordered(at.x);
        const auto walked = [&](const int stop, const int step) {
            const int next = at.x + step;
            return fold(
                       Steps<imaging_sort_view_run>(uint(metal::abs(stop - next))),
                       next,
                       [=](const uint, const int held) { return held + step; },
                       [&](const int held) { return ordered(held) != absent; })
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
        return own != absent && at.x >= first && at.x < last && last - first <= int(imaging_sort_view_run) ? sorted() : at.x;
    }

    template <typename Order, typename Heading>
    [[gnu::always_inline]] auto walked(const float2 center, const Order ordered, const Heading heading) const -> float2 {
        struct Walk {
            float2 at;
            float2 way;
            uint members;
            bool open;
        };

        constexpr uint middle = uint(imaging_sort_walk_taps) / 2U;
        constexpr float side = float(middle);
        const float reach = record.length > 0U ? 0.5F * float(record.length) : side;
        const float stride = metal::max(reach / side, 1.0F);
        const Steps<middle - 1U> steps(metal::min(reach / stride, side - 1.0F));
        const auto advanced = [&](const float2 at, const float2 before) __attribute__((always_inline)) {
            const auto headed = [&](const float2 point) __attribute__((always_inline)) {
                const shading::Motion seen = heading(point);
                const float2 way = safe_normalize(seen.offset);
                return seen.confidence <= 0.0F ? before : metal::dot(way, before) < 0.0F ? -way : way;
            };
            const float2 way = midway(at, stride, headed);
            return metal::float2x2(at + stride * way, way);
        };
        metal::array<uint, imaging_sort_walk_taps> orders;
        const uint own = ordered(center);
        orders[middle] = own;
        const float2 start = safe_normalize(heading(center).offset);
        const auto met = [&](const int toward) __attribute__((always_inline)) {
            return fold(
                steps,
                Walk{center, float(toward) * start, 0U, own != absent && metal::any(start != 0.0F)},
                [&](const uint index, const Walk held) __attribute__((always_inline)) {
                    const metal::float2x2 next = advanced(held.at, held.way);
                    const uint order = metal::any(next[1] != 0.0F) ? ordered(next[0]) : absent;
                    orders[uint(int(middle) + toward * (int(index) + 1))] = order;
                    return Walk{next[0], next[1], held.members + uint(order != absent), order != absent};
                },
                [](const Walk held) { return held.open; })
                .members;
        };
        const uint behind = met(-1);
        const uint ahead = met(1);
        const auto moved = [&]() __attribute__((always_inline)) {
            const int chosen = selected([&](const int index) { return orders[uint(index)]; }, int(middle - behind), behind + ahead + 1U, behind, own) - int(middle);
            const metal::float2x2 first(center, chosen < 0 ? -start : start);
            return fold(Steps<middle>(uint(metal::abs(chosen))), first, [&](const uint, const metal::float2x2 held) __attribute__((always_inline)) { return advanced(held[0], held[1]); })[0] - center;
        };
        return behind + ahead > 0U ? moved() : float2(0.0F);
    }
};

}
#endif
