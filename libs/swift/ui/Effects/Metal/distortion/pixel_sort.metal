#include "effect.h"
#include "graphics/effects/warp.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/shading/numerics/iteration.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint sort_register_limit = 64U;
constexpr constant uint sort_view_run = 1024U;
constexpr constant uint sort_digit_bits = 4U;
constexpr constant uint sort_key_bits = CHAR_BIT * sizeof(ulong);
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
[[gnu::always_inline]] static inline auto select_index(const Key key, const int first, const uint count, const uint rank, const ulong own) -> int {
    const auto each_key = [&](const auto start, const auto step, const auto... continuing) {
        return fold(Steps<sort_view_run>(count), start, [&](const uint at, const auto held) { return step(at, key(first + int(at)), held); }, continuing...);
    };
    const ulong2 range = each_key(ulong2(own), [](const uint, const ulong value, const ulong2 held) { return ulong2(metal::min(held.x, value), metal::max(held.y, value)); });
    const ulong difference = range.x ^ range.y;
    const uint top = difference == 0UL ? 0U : (sort_key_bits - 1U - uint(metal::clz(difference))) & ~(sort_digit_bits - 1U);
    const auto refine = [&](const uint step, const ulong3 held) {
        const uint shift = top - sort_digit_bits * step;
        constexpr metal::make_integer_sequence<uint, 4U> quadrants{};
        const auto counts = each_key(metal::array<uint4, 4>{}, [&](const uint, const ulong value, const metal::array<uint4, 4> tally) {
            const uint digit = uint((value >> shift) & 15UL);
            const bool alike = (value >> shift) >> sort_digit_bits == held.x;
            return collected([&](const uint group) { return tally[group] + uint4(alike && (uint4(0U, 1U, 2U, 3U) + 4U * group == digit)); }, quadrants);
        });
        const auto total = [&](const uint group) { return counts[group].x + counts[group].y + counts[group].z + counts[group].w; };
        const uint2 group = radix_bucket(uint4(total(0U), total(1U), total(2U), total(3U)), uint(held.y));
        const uint2 local = radix_bucket(counts[group.x], group.y);
        return ulong3((held.x << sort_digit_bits) | (4U * group.x + local.x), local.y, counts[group.x][local.x] == 1U ? shift : shift == 0U ? 0U : sort_key_bits);
    };
    const auto selected = [&] {
        const ulong3 match = fold(Steps<sort_key_bits / sort_digit_bits>(top / sort_digit_bits + 1U), ulong3((range.x >> top) >> sort_digit_bits, rank, sort_key_bits), refine, [](const ulong3 held) {
            return held.z == sort_key_bits;
        });
        const auto locate = [&](const uint at, const ulong value, const uint2 held) {
            const bool equal = value >> match.z == match.x;
            return uint2(held.x + uint(equal), equal && held.x == uint(match.y) ? at : held.y);
        };
        return first + int(each_key(uint2(0U), locate, [&](const uint2 held) { return held.x <= uint(match.y); }).y);
    };
    return difference == 0UL ? first + int(rank) : selected();
}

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
            const int cell = pixel.x - pixel.x % int(sort_view_run);
            const int first = metal::max(cell, record.span != 0U ? edge(bucket, pixel.y, seed) : 0);
            const int last = metal::min(cell + int(sort_view_run), record.span != 0U ? metal::min(extent, edge(bucket + 1, pixel.y, seed)) : extent);
            const auto keyed = [&](const int index) { return index == pixel.x ? own : key(float4(at.tap(float(index - pixel.x) * axis)), at.site.encoding, line_shift); };
            const auto walk = [&](const int index, const int stop, const int step) {
                const auto member = [&](const int at_index) { return keyed(at_index) != no_sort_key; };
                return fold(Steps<sort_view_run>(uint(metal::abs(stop - index))), index, [=](const uint, const int at_index) { return at_index + step; }, member) - step;
            };
            const int low = walk(pixel.x - 1, first - 1, -1);
            const uint count = uint(walk(pixel.x + 1, last, 1) - low + 1);
            const auto selected = [&](const auto read) { return select_index(read, low, count, uint(pixel.x - low), own); };
            const auto cached = [&] {
                metal::array<ulong, sort_register_limit> keys;
                each(Steps<sort_register_limit>(count), [&](const uint index) { keys[index] = keyed(low + int(index)); });
                return selected([&](const int index) { return keys[uint(index - low)]; });
            };
            const int chosen = count <= 1U ? pixel.x : count <= sort_register_limit ? cached() : selected(keyed);
            return chosen == pixel.x ? center : at.tap((float(chosen - pixel.x) * share) * axis);
        };
        return own != no_sort_key && record.span != 1U ? sorted() : center;
    }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

[[gnu::always_inline]] inline auto drawn(const Pixel_sort sort, const Layer_site at, const Blending_parameters blending, const float share) -> half4 {
    return joined(at, share == 0.0F ? at.center() : sort.moved(at, share), blending, 1.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    const auto pack = [&](const uint turn, const uint2 carry) {
        const uint index = turn * lanes + lane;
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
    static_cast<void>(fold(Steps<shader_sort_line_limit>(padded_length / lanes), uint2(0U), pack));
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
