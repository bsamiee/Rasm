#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "primitives.h"
#else
#include <stdint.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_wrap_mode_code : uint32_t { metal_wrap_mode_code_black, metal_wrap_mode_code_clamp, metal_wrap_mode_code_periodic, metal_wrap_mode_code_mirror } metal_wrap_mode_code;

typedef enum metal_sampling_code : uint32_t { metal_sampling_code_nearest, metal_sampling_code_linear, metal_sampling_code_cubic, metal_sampling_code_lanczos } metal_sampling_code;

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [WRAPPING]

template <typename T>
static inline auto wrap_period(const metal_wrap_mode_code wrap, const T size) -> T {
    switch (wrap) {
    case metal_wrap_mode_code_black:
    case metal_wrap_mode_code_clamp:
        return T(0);
    case metal_wrap_mode_code_periodic:
        return size;
    case metal_wrap_mode_code_mirror:
        return size + size;
    }
}

static inline auto folded(const metal_wrap_mode_code wrap, const float point, const float size, const float offset) -> float2 {
#pragma METAL fp math_mode(safe)
    const float period = wrap_period(wrap, size);
    const auto cycled = [&] {
        const float turn = coordinate_remainder(coordinate_remainder(point, period) + coordinate_remainder(offset, period), period);
        const float span = metal::abs(turn);
        return float2(wrap == metal_wrap_mode_code_mirror ? metal::min(span, period - span) : metal::select(turn, turn + period, turn < 0.0F), 1.0F);
    };
    const float at = point + offset;
    const float opacity = wrap == metal_wrap_mode_code_black ? metal::saturate(0.5F + metal::min(at, size - at)) : 1.0F;
    return !metal::isfinite(point) || !metal::isfinite(offset) || size <= 0.0F ? float2(0.0F) : period > 0.0F ? cycled() : float2(metal::clamp(at, 0.5F, size - 0.5F), opacity);
}

static inline auto bounded(const metal_wrap_mode_code wrap, const metal_sampling_code sampling, const float point, const float size) -> float2 {
    const float period = wrap_period(wrap, size);
    const auto nearest = [&] { return metal::floor(period > 0.0F ? coordinate_remainder(point, period) : point) + 0.5F; };
    return folded(wrap, sampling == metal_sampling_code_nearest ? nearest() : point, size, 0.0F);
}

template <typename Index>
static inline auto wrapped_index(const metal_wrap_mode_code wrap, const Index index, const int extent) -> Index {
    const auto inside = index >= 0 && index < extent;
    const int period = wrap_period(wrap, extent);
    const auto cycled = [&] {
        const Index remainder = index % period;
        const Index positive = metal::select(remainder, remainder + period, remainder < 0);
        return wrap == metal_wrap_mode_code_mirror ? metal::min(positive, period - 1 - positive) : positive;
    };
    return metal::all(inside) ? index : period > 0 ? cycled() : wrap == metal_wrap_mode_code_black ? metal::select(Index(-1), index, inside) : metal::clamp(index, Index(0), Index(extent - 1));
}

// --- [READS]

template <typename Texture, typename... Level>
static inline auto texture_extent(const Texture texture, const Level... level) -> uint2 {
    return uint2(texture.get_width(level...), texture.get_height(level...));
}

struct Sample_identity {
    auto operator()(const float4 stored) const -> float4 { return stored; }
};

template <typename Texture, typename Map = Sample_identity>
static inline auto fetched(const Texture texture, const int2 index, const Map map = {}) -> float4 {
    return metal::all(index >= 0) ? map(float4(texture.read(uint2(index)))) : float4(0.0F);
}

template <typename Texture, typename Map = Sample_identity>
static inline auto texel(const Texture texture, const int2 index, const metal_wrap_mode_code across, const metal_wrap_mode_code down, const Map map = {}) -> float4 {
    return fetched(texture, int2(wrapped_index(across, index.x, int(texture.get_width())), wrapped_index(down, index.y, int(texture.get_height()))), map);
}

template <typename T>
static inline auto clamped(const metal::texture2d<T, metal::access::read> texture, const int2 at, const int2 offset = int2(0)) -> metal::vec<T, 4> {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    return texture.read(edge, at, offset);
}

template <int Columns, int Rows, typename T>
static inline auto clamped_pair(const metal::texture2d<T, metal::access::read> texture, const int2 at, const int2 offset = int2(0)) -> metal::block_color<metal::vec<T, 4>, Columns, Rows> {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    return texture.template block_read<Columns, Rows>(edge, at, offset);
}

template <typename T>
static inline auto clamped_window(const metal::texture2d<T, metal::access::read> texture, const int2 at, const metal::vec<T, 4> center) -> metal::array<metal::vec<T, 4>, 9> {
    const auto [nw, n] = clamped_pair<2, 1>(texture, at, int2(-1, -1));
    const auto [ne, e] = clamped_pair<1, 2>(texture, at, int2(1, -1));
    const auto [s, se] = clamped_pair<2, 1>(texture, at, int2(0, 1));
    const auto [w, sw] = clamped_pair<1, 2>(texture, at, int2(-1, 0));
    return {{nw, n, ne, w, center, e, sw, s, se}};
}

static inline auto sampled_normal(const metal::texture2d<float, metal::access::read> normals, const uint2 at, const bool available) -> float3 {
    const float3 normal = available ? normals.read(at).xyz : float3(0.0F);
    return present(normal) ? safe_normalize(normal, 1e-6F) : float3(0.0F);
}

static inline auto same_chart(const metal::texture2d<uint, metal::access::read> charts, const uint2 pixel) {
    const bool mapped = !metal::is_null_texture(charts);
    const uint chart = mapped ? charts.read(pixel).x : 0U;
    return [=](const uint2 neighbor) { return !mapped || chart == charts.read(neighbor).x; };
}

// --- [FILTERS]

constexpr constant metal::sampler edge_texels(metal::coord::pixel, metal::address::clamp_to_edge);

template <typename Value, typename Pair>
static inline auto area_sum(const float2 center, const float2 footprint, const Value none, const Pair pair) -> Value {
    constexpr uint widest = 32U;
    const float2 extent = metal::min(footprint, float(widest - 1U));
    const float2 low = center - 0.5F * extent;
    const float2 high = low + extent;
    const int2 first = int2(metal::floor(low));
    const uint2 count = uint2(int2(metal::ceil(high)) - first);
    const uint pairs = (count.x + 1U) / 2U;
    return fold(Steps<widest * widest / 2U>(pairs * count.y), none, [&](const uint index, const Value held) {
        const int2 at = first + int2(int(2U * (index % pairs)), int(index / pairs));
        const float3 texels = float3(int3(at, at.x + 1));
        const float3 shares = metal::max(metal::min(high.xyx, texels + 1.0F) - metal::max(low.xyx, texels), 0.0F) / extent.xyx;
        return held + pair(at, shares.y * shares.xz);
    });
}

struct Footprint {
    static constexpr constant uint side = 32U;

    float2 extent;
    float2 low;
    int2 first;
    uint2 count;

    Footprint(const float2 center, const float2 span)
        : extent(metal::min(span, float(side - 1U))), low(center - 0.5F * extent), first(int2(metal::floor(low))), count(uint2(int2(metal::ceil(low + extent)) - first)) {}

    auto share(const int2 at) const -> float2 { return metal::max(metal::min(low + extent, float2(at + 1)) - metal::max(low, float2(at)), 0.0F) / extent; }
};

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_footprint(const Footprint footprint, const uint2 source, const State initial, const Step step) -> State {
    return fold(Steps<Footprint::side * Footprint::side>(footprint.count.x * footprint.count.y), initial, [&](const uint index, const State held) {
        const int2 at = footprint.first + int2(uint2(index % footprint.count.x, index / footprint.count.x));
        const float2 share = footprint.share(at);
        return metal::all(at >= 0 && at < int2(source) && share > 0.0F) ? step(uint2(at), share.x * share.y, held) : held;
    });
}

static inline auto area_average(const metal::texture2d<float, metal::access::read> image, const float2 center, const float2 footprint, const metal::sampler border = edge_texels) -> float4 {
    const Footprint covered(center, footprint);
    const uint pairs = (covered.count.x + 1U) / 2U;
    return fold(Steps<Footprint::side * Footprint::side / 2U>(pairs * covered.count.y), float4(0.0F), [&](const uint index, const float4 held) {
        const int2 at = covered.first + int2(int(2U * (index % pairs)), int(index / pairs));
        const float2 share = covered.share(at);
        const auto read = image.block_read<2, 1>(border, at);
        return held + share.y * (share.x * read.value<0, 0>() + covered.share(at + int2(1, 0)).x * read.value<1, 0>());
    });
}

static inline auto cubic_bspline_axis(const float grid) -> float4 {
    const float whole = metal::floor(grid);
    const float share = grid - whole;
    const float2 t(share, 1.0F - share);
    const float2 outer = t * t * t;
    const float2 inner = 4.0F + t * t * (3.0F * t - 6.0F);
    const float2 sums = inner + outer.yx;
    const float trailing = sums.y * (1.0F / 6.0F);
    return float4(whole + float2(-0.5F, 1.5F) + float2(inner.x, outer.x) / sums, 1.0F - trailing, trailing);
}

template <typename Tap>
[[gnu::always_inline]] static inline auto cubic_bspline_taps(const Tap tap, const float2 grid, const bool2 filter) {
    const float4 across = filter.x ? cubic_bspline_axis(grid.x) : float4(grid.xx + 0.5F, 1.0F, 0.0F);
    const float4 down = filter.y ? cubic_bspline_axis(grid.y) : float4(grid.yy + 0.5F, 1.0F, 0.0F);
    const auto row = [&](const float y, const float weight) {
        const auto first = tap(float2(across.x, y), across.z * weight);
        return filter.x ? first + tap(float2(across.y, y), across.w * weight) : first;
    };
    const auto first = row(down.x, down.z);
    return filter.y ? first + row(down.y, down.w) : first;
}

static inline auto cubic_bspline_pixel(const metal::texture2d<float, metal::access::sample> image, const float2 pixel, const bool2 smooth = bool2(true)) -> float4 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 size = texture_extent(image);
    const float2 grid = metal::select(pixel - 0.5F, float2(0.0F), size == 1U);
    return cubic_bspline_taps([&](const float2 at, const float weight) { return image.sample(linear, at) * weight; }, grid, smooth && size > 1U);
}

static inline auto cubic_bspline(const metal::texture2d<float, metal::access::sample> image, const float2 uv) -> float4 { return cubic_bspline_pixel(image, uv * float2(texture_extent(image))); }

template <typename Texture, typename Map = Sample_identity>
static inline auto bilinear(const Texture texture, const float2 point, const metal_wrap_mode_code across, const metal_wrap_mode_code down, const float2 offset = float2(0.0F), const Map map = {})
    -> float4 {
    const int2 size = int2(texture_extent(texture));
    const float2 column = folded(across, point.x, float(size.x), offset.x);
    const float2 row = folded(down, point.y, float(size.y), offset.y);
    const float2 at = float2(column.x, row.x) - 0.5F;
    const int2 base = int2(metal::floor(at));
    const float2 share = at - float2(base);
    const int2 columns = wrapped_index(across, base.x + int2(0, 1), size.x);
    const int2 rows = wrapped_index(down, base.y + int2(0, 1), size.y);
    const auto horizontal = [&](const int y) __attribute__((always_inline)) {
        const float4 first = fetched(texture, int2(columns.x, y), map);
        return share.x > 0.0F && columns.x != columns.y ? metal::mix(first, fetched(texture, int2(columns.y, y), map), share.x) : first;
    };
    const auto interpolated = [&] {
        const float4 upper = horizontal(rows.x);
        return share.y > 0.0F && rows.x != rows.y ? metal::mix(upper, horizontal(rows.y), share.y) : upper;
    };
    const float opacity = column.y * row.y;
    return opacity > 0.0F ? interpolated() * opacity : float4(0.0F);
}

template <typename Texture, typename Map = Sample_identity>
static inline auto sampled(
    const Texture texture, const float2 point, const metal_sampling_code sampling, const int reach, const metal_wrap_mode_code across, const metal_wrap_mode_code down, const Map map = {}) -> float4 {
#pragma METAL fp math_mode(safe)
    const int2 size = int2(texture_extent(texture));
    const int radius = metal::max(0, sampling == metal_sampling_code_cubic ? metal::min(reach, 2) : reach);
    const float support = float(radius);
    const auto confined = [pad = support + 1.0F](const metal_wrap_mode_code wrap, const float at, const float extent) {
        const float period = wrap_period(wrap, extent);
        return period > 0.0F ? coordinate_remainder(at, period) : metal::clamp(at, -pad, extent + pad);
    };
    const float2 at = float2(confined(across, point.x, float(size.x)), confined(down, point.y, float(size.y)));
    const auto filtered = [&]() __attribute__((always_inline)) {
        const bool2 collapsed = size == 1 && bool2(across != metal_wrap_mode_code_black, down != metal_wrap_mode_code_black);
        const float2 grid = metal::select(at - 0.5F, float2(0.0F), collapsed);
        const float2 center = metal::round(grid);
        const float2 share = grid - center;
        const int2 first = metal::select(metal::select(int2(1 - radius), int2(-radius), share < 0.0F), int2(0), share == 0.0F);
        const int2 end = metal::select(first + 2 * radius, int2(1), share == 0.0F);
        const auto cardinal = [&](const float fraction, const int4 offset, const int limit) {
            const float4 distance = fraction - float4(offset);
            const auto lanczos = [&] {
                const float4 window = distance / support;
                const float4 alternating = metal::select(float4(1.0F), float4(-1.0F), (offset & 1) != 0);
                return (fraction / distance) * alternating * safe_div(metal::precise::sinpi(window), M_PI_F * window, float4(1.0F));
            };
            const auto cubic = [&] {
                const float4 span = metal::abs(distance);
                const float4 beyond = span - 2.0F;
                return metal::select(-0.75F * (span - 1.0F) * beyond * beyond, (1.0F - span) * (1.0F + span - 1.25F * span * span), span < 1.0F);
            };
            return fraction == 0.0F ? float4(offset == 0) : metal::select(float4(0.0F), sampling == metal_sampling_code_lanczos ? lanczos() : cubic(), offset < limit);
        };

        struct Taps {
            int4 texels;
            float4 weights;
        };
        const auto block = [&](const int start, const int limit, const float origin, const float fraction, const metal_wrap_mode_code wrap, const int extent) {
            const int4 offsets = start + int4(0, 1, 2, 3);
            return Taps{wrapped_index(wrap, int(origin) + offsets, extent), cardinal(fraction, offsets, limit)};
        };
        const Taps first_rows = block(first.y, end.y, center.y, share.y, down, size.y);
        struct Footprint_sum {
            float4 color;
            float2 mass;
        };
        const auto columns = [&](const uint column, const Footprint_sum held) {
            const Taps across_taps = block(first.x + int(column), end.x, center.x, share.x, across, size.x);
            const auto row = [&](const int y, const float weight) {
                const auto texel = [&](const int x, const float gain) { return gain != 0.0F ? fetched(texture, int2(x, y), map) * gain : float4(0.0F); };
                const auto [x, w] = across_taps;
                return weight != 0.0F && y >= 0 ? weight * (texel(x.x, w.x) + texel(x.y, w.y) + texel(x.z, w.z) + texel(x.w, w.w)) : float4(0.0F);
            };
            const auto accumulate = [&](const Taps down_taps, const Footprint_sum sum) {
                const auto [y, w] = down_taps;
                return Footprint_sum{sum.color + row(y.x, w.x) + row(y.y, w.y) + row(y.z, w.z) + row(y.w, w.w), float2(sum.mass.x, sum.mass.y + metal::dot(w, float4(1.0F)))};
            };
            const auto initial = accumulate(first_rows, {held.color, float2(held.mass.x + metal::dot(across_taps.weights, float4(1.0F)), 0.0F)});
            return fold(
                4U, uint(end.y - first.y), 4U, initial, [&](const uint line, const Footprint_sum sum) { return accumulate(block(first.y + int(line), end.y, center.y, share.y, down, size.y), sum); });
        };
        const auto [color, mass] = fold(0U, uint(end.x - first.x), 4U, Footprint_sum{}, columns);
        return safe_div(color, float4(mass.x * mass.y));
    };
    const auto read = [&]() __attribute__((always_inline)) -> float4 {
        switch (sampling) {
        case metal_sampling_code_nearest:
            return texel(texture, int2(metal::floor(at)), across, down, map);
        case metal_sampling_code_linear:
            return bilinear(texture, at, across, down, float2(0.0F), map);
        case metal_sampling_code_cubic:
        case metal_sampling_code_lanczos:
            return radius == 0 || metal::all(metal::fract(at) == 0.5F) ? texel(texture, int2(metal::floor(at)), across, down, map) : filtered();
        }
    };
    return present(point) && metal::all(size > 0) ? read() : float4(0.0F);
}

template <typename Texture, typename Map = Sample_identity>
static inline auto sampled_associated(
    const Texture texture, const float2 point, const metal_sampling_code sampling, const int reach, const metal_wrap_mode_code across, const metal_wrap_mode_code down, const Map map = {}) -> float4 {
    const float4 stored = sampled(texture, point, sampling, reach, across, down, map);
    const bool overshot = sampling == metal_sampling_code_cubic || sampling == metal_sampling_code_lanczos;
    return overshot && stored.a > 1.0F ? float4(stored.rgb / stored.a, 1.0F) : overshot && stored.a < 0.0F ? float4(0.0F) : stored;
}

template <typename Texture>
static inline auto ramp_sample(const Texture table, const uint first, const uint count, const float offset, const float position) -> float4 {
    const auto interpolated = [&] {
        const float last = float(count - 1U);
        const float span = last + 2.0F * offset;
        const float index = metal::clamp(metal::fma(position, span, -offset), 0.0F, last);
        const float nearest = metal::round(index);
        const uint low = uint(index);
        return nearest == index || position == (nearest + offset) / span ? table.read(uint2(first + uint(nearest), 0U))
                                                                         : metal::mix(table.read(uint2(first + low, 0U)), table.read(uint2(first + low + 1U, 0U)), index - float(low));
    };
    return count == 0U ? float4(0.0F) : count == 1U ? table.read(uint2(first, 0U)) : interpolated();
}
#endif
