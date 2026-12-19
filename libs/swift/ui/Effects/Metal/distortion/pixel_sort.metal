#include "effect.h"
#include "graphics/effects/warp.h"
#include "graphics/imaging/color/grading.h"
#include "simulation/packs.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint sort_register_limit = 64U;
constexpr constant ulong no_sort_key = ~0UL;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sort_metric_of(const float4 color, const metal_display_encoding encoding, const shader_sort_metric kind) -> float {
    const float4 linear = display_decoded_premultiplied(color, encoding);
    const auto hsy = [&] {
        constexpr Grading_style_parameters style = {.saturation_scale = 1.4F, .style = grading_style_code_linear, .encoding = {}};
        return to_hsy(unpremultiply(linear).rgb, rec709_luma_weights, style);
    };
    switch (kind) {
    case shader_sort_metric_luma:
        return straight_luma(linear);
    case shader_sort_metric_hue:
        return hsy().x;
    case shader_sort_metric_saturation:
        return hsy().y;
    }
}

static inline auto radix_bucket(const uint4 counts, const uint rank) -> uint2 {
    const uint4 before(0U, counts.x, counts.x + counts.y, counts.x + counts.y + counts.z);
    const uint lane = uint(rank >= before.y) + uint(rank >= before.z) + uint(rank >= before.w);
    return uint2(lane, rank - before[lane]);
}

template <typename Key>
[[gnu::always_inline]] static inline auto select_index(const Key key, const int first, const int last, const int rank, const ulong own) -> int {
    const ulong2 range = fold(uint(first), uint(last + 1), 1U, ulong2(own), [&](const uint index, const ulong2 held) {
        const ulong value = key(int(index));
        return ulong2(metal::min(held.x, value), metal::max(held.y, value));
    });
    const ulong difference = range.x ^ range.y;
    const uint top = difference == 0UL ? 0U : (63U - uint(metal::clz(difference))) & ~3U;
    constexpr uint unselected = uint(sizeof(ulong) * 8U);
    const auto refine = [&](const uint step, const ulong3 held) {
        const uint shift = top - 4U * step;
        constexpr metal::make_integer_sequence<uint, 4U> quadrants{};
        const auto tally = [&](const uint index, const metal::array<uint4, 4> counts) {
            const ulong value = key(int(index)) >> shift;
            const uint digit = uint(value & 15UL);
            return collected([&](const uint group) { return counts[group] + uint4((value >> 4U) == held.x && (uint4(0U, 1U, 2U, 3U) + 4U * group == digit)); }, quadrants);
        };
        const auto counts = fold(uint(first), uint(last + 1), 1U, metal::array<uint4, 4>{}, tally);
        const auto total = [&](const uint group) {
            const uint4 c = counts[group];
            return (c.x + c.y) + (c.z + c.w);
        };
        const uint2 group = radix_bucket(uint4(total(0U), total(1U), total(2U), total(3U)), uint(held.y));
        const uint2 local = radix_bucket(counts[group.x], group.y);
        const ulong chosen = (held.x << 4U) | (4U * group.x + local.x);
        return ulong3(chosen, local.y, counts[group.x][local.x] == 1U ? shift : shift == 0U ? 0U : unselected);
    };
    const auto selected = [&] {
        const ulong3 match = fold(0U, top / 4U + 1U, 1U, ulong3(range.x >> (top + 4U), uint(rank), unselected), refine, [](const ulong3 held) { return held.z == unselected; });
        const auto locate = [&](const uint index, const uint2 held) {
            const bool equal = (key(int(index)) >> uint(match.z)) == match.x;
            return uint2(held.x + uint(equal), equal && held.x == uint(match.y) ? index : held.y);
        };
        return int(fold(uint(first), uint(last + 1), 1U, uint2(0U, uint(last)), locate, [&](const uint2 held) { return held.x <= uint(match.y); }).y);
    };
    return difference == 0UL ? first + rank : selected();
}

template <typename Key>
[[gnu::always_inline]] static inline auto select_short(const Key key, const int first, const int last, const int rank) -> int {
    metal::array<ulong, sort_register_limit> order;
    static_cast<void>(each(0U, uint(last - first + 1), 1U, [&](const uint index) { order[index] = key(first + int(index)) * sort_register_limit + index; }));
    const auto select = [&](const uint, const int2 limits) {
        const ulong pivot = order[uint(limits.x + (limits.y - limits.x) / 2)];
        const auto walk = [&](const int first_ix, const uint length, const int step) {
            const auto before = [&](const int index) { return step > 0 ? order[uint(index)] < pivot : order[uint(index)] > pivot; };
            return fold(0U, length, 1U, first_ix, [=](const uint, const int index) { return index + step; }, before);
        };
        const auto split = [&](const uint, const int2 span) {
            const uint length = uint(span.y - span.x + 1);
            const int i = walk(span.x, length, 1);
            const int j = walk(span.y, length, -1);
            const auto exchange = [&] {
                const ulong held = order[uint(i)];
                order[uint(i)] = order[uint(j)];
                order[uint(j)] = held;
                return int2(i + 1, j - 1);
            };
            return i < j ? exchange() : i == j ? int2(i + 1, j - 1) : int2(i, j);
        };
        const int2 sides = fold(0U, uint(limits.y - limits.x + 1), 1U, limits, split, [](const int2 span) { return span.x <= span.y; });
        return limits.x < sides.y && rank <= sides.y ? int2(limits.x, sides.y) : sides.x < limits.y && rank >= sides.x ? int2(sides.x, limits.y) : int2(rank);
    };
    static_cast<void>(fold(0U, uint(last - first), 1U, int2(0, last - first), select, [](const int2 limits) { return limits.x < limits.y; }));
    return first + int(order[uint(rank)] % sort_register_limit);
}

// --- [MODELS] --------------------------------------------------------------------------

struct Pixel_sort {
    shader_pixel_sort record;

    template <typename T>
    auto oriented(const T axes) const -> T {
        return record.vertical != 0U ? axes.yx : axes;
    }

    auto shift(const int line, const uint seed) const -> float { return record.span == 0U && record.jitter > 0.0F ? record.jitter * (2.0F * unit_draws(int4(0, line, 0, 0), seed).x - 1.0F) : 0.0F; }

    auto key(const float4 color, const metal_display_encoding encoding, const float line_shift) const -> ulong {
        const auto measured = [&] {
            const float raw = sort_metric_of(color, encoding, record.metric);
            const float moved = raw - line_shift;
            const float value = record.span == 0U && record.jitter > 0.0F ? (record.metric == shader_sort_metric_hue ? metal::fract(moved) : moved) : raw;
            const bool2 within(value >= record.low, value <= record.high);
            const bool wrapped = record.low > record.high;
            const bool descending = record.descending != 0U;
            const float signed_value = descending ? -value : value;
            const uint bits = signed_value == 0.0F ? 0U : as_type<uint>(signed_value);
            const uint ordered = bits ^ (signed_value < 0.0F ? ~0U : 1U << (8U * sizeof(uint) - 1U));
            return metal::isfinite(value) && (wrapped ? metal::any(within) : metal::all(within)) ? (ulong(wrapped && within.x == descending) << 32U) | ordered : no_sort_key;
        };
        return color.a > 0.0F ? measured() : no_sort_key;
    }

    auto edge(const int segment, const int line, const uint seed) const -> int {
        const float phase = record.jitter > 0.0F ? (unit_draws(int4(segment, line, 0, 0), seed).x - 0.5F) * record.jitter : 0.0F;
        return segment * int(record.span) + int(metal::round(phase * float(record.span)));
    }

    auto segment(const int index, const int line, const uint seed) const -> int {
        const int bucket = index / int(record.span);
        return index < edge(bucket, line, seed) ? bucket - 1 : index >= edge(bucket + 1, line, seed) ? bucket + 1 : bucket;
    }

    auto moved(const Layer_site at, const float share) const -> half4 {
        const float2 offset = (at.site.position - at.site.bounds.xy) / at.site.pixel;
        const int2 pixel = int2(metal::floor(oriented(offset)));
        const int extent = int(metal::ceil(oriented(at.site.extent()).x / at.site.pixel));
        const float2 axis = oriented(float2(at.site.pixel, 0.0F));
        const uint seed = seeded(record.seed);
        const float line_shift = shift(pixel.y, seed);
        const half4 center = at.center();
        const ulong own = key(float4(center), at.site.encoding, line_shift);
        const auto sorted = [&] {
            const int bucket = record.span != 0U ? segment(pixel.x, pixel.y, seed) : 0;
            const int first = record.span != 0U ? metal::max(0, edge(bucket, pixel.y, seed)) : 0;
            const int last = record.span != 0U ? metal::min(extent, edge(bucket + 1, pixel.y, seed)) : extent;
            const auto sample = [&](const int index) { return at.tap(float(index - pixel.x) * axis); };
            const auto keyed = [&](const int index) { return index == pixel.x ? own : key(float4(sample(index)), at.site.encoding, line_shift); };
            const auto walk = [&](const int index, const int stop, const int step) {
                const auto member = [&](const int at_index) { return keyed(at_index) != no_sort_key; };
                return fold(0U, uint(metal::abs(stop - index)), 1U, index, [=](const uint, const int at_index) { return at_index + step; }, member) - step;
            };
            const int low = walk(pixel.x - 1, first - 1, -1);
            const int high = walk(pixel.x + 1, last, 1);
            const int rank = pixel.x - low;
            const int chosen = high <= low ? pixel.x : uint(high - low) < sort_register_limit ? select_short(keyed, low, high, rank) : select_index(keyed, low, high, rank, own);
            return chosen == pixel.x ? center : at.tap((float(chosen - pixel.x) * share) * axis);
        };
        return own != no_sort_key && record.span != 1U ? sorted() : center;
    }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

[[gnu::always_inline]] inline auto drawn(const Pixel_sort sort, const Layer_site at, const Blending_mode_code mode, const float share) -> half4 {
    return joined(at, share == 0.0F ? at.center() : sort.moved(at, share), mode, 1.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void pixel_sort_keys(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
    device uint2* const keys [[buffer(0)]],
    constant metal_display_encoding& encoding [[buffer(1)]],
    constant shader_pixel_sort& record [[buffer(2)]],
    constant uint& padded_length [[buffer(3)]],
    const uint line [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    const Pixel_sort sort{record};
    const uint length = sort.oriented(texture_extent(source)).x;
    const uint seed = seeded(record.seed);
    const float line_shift = sort.shift(int(line), seed);
    const ulong row_base = ulong(line) * padded_length;
    const auto pack = [&](const uint base, const uint2 carry) {
        const uint index = base + lane;
        const bool active = index < length;
        const ulong key = active && record.span != 1U ? sort.key(source.read(sort.oriented(uint2(index, line))), encoding, line_shift) : no_sort_key;
        const uint member = uint(key != no_sort_key);
        const uint shifted = metal::simd_shuffle_up(member, 1U);
        const uint prior = lane == 0U ? carry.y : shifted;
        const bool cut = member != 0U && prior != 0U && index > 0U && record.span > 1U && sort.segment(int(index), int(line), seed) != sort.segment(int(index) - 1, int(line), seed);
        const uint span = carry.x + metal::simd_prefix_inclusive_sum(uint(index > 0U && (member == 0U || prior == 0U || cut)));
        const uint phase = 1U - uint((key >> 32U) & 1UL);
        const uint order = uint(key);
        const uint2 encoded(((uint(shader_sort_line_limit - 1) - span) << 17U) | (phase << 16U) | (~order >> 16U), (order << 16U) | index);
        keys[row_base + index] = active ? encoded : uint2(0U, ~0U);
        return uint2(metal::simd_broadcast(span, ushort(lanes - 1U)), metal::simd_broadcast(member, ushort(lanes - 1U)));
    };
    static_cast<void>(fold(0U, padded_length, lanes, uint2(0U), pack));
}

[[kernel]] void pixel_sort_gather(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const device uint2* const keys [[buffer(0)]],
    constant shader_pixel_sort& record [[buffer(1)]],
    constant uint& padded_length [[buffer(2)]],
    constant metal_display_encoding& encoding [[buffer(3)]],
    constant metal_display_encoding& destination [[buffer(4)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Pixel_sort sort{record};
    const uint2 at = sort.oriented(pixel);
    const uint index = keys[ulong(at.y) * padded_length + at.x].y & 0xFFFFU;
    const float4 color = source.read(sort.oriented(uint2(index, at.y)));
    output.write(encoding == destination ? color : display_encoded_premultiplied(display_decoded_premultiplied(color, encoding), destination), pixel);
}

INSTANTIATE_IMAGE_EFFECT("pixel_sort", SwiftUI::Layer, Pixel_sort);
