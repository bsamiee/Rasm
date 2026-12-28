#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/numerics/dual.h"
#include "primitives.h"
#else
#include <stdint.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) metal_wrap_mode_code : uint32_t {
    metal_wrap_mode_code_black,
    metal_wrap_mode_code_clamp,
    metal_wrap_mode_code_periodic,
    metal_wrap_mode_code_mirror
} metal_wrap_mode_code;

typedef enum __attribute__((enum_extensibility(closed))) metal_sampling_code : uint32_t {
    metal_sampling_code_nearest,
    metal_sampling_code_linear,
    metal_sampling_code_cubic,
    metal_sampling_code_lanczos
} metal_sampling_code;

typedef enum __attribute__((enum_extensibility(closed))) metal_sampling_limit : uint32_t { metal_sampling_limit_reach = 8U } metal_sampling_limit;

typedef enum __attribute__((enum_extensibility(closed))) picture_fit : uint32_t { picture_fit_stretched, picture_fit_contained, picture_fit_covering } picture_fit;

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [WRAPPING]

template <typename T>
static inline auto wrap_period(const metal_wrap_mode_code wrap, const T size) -> T {
    return size * T(metal::subsat(uint(wrap), uint(metal_wrap_mode_code_clamp)));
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
    return metal::all(inside) ? index : period > 0 ? cycled() : metal::select(metal::min(metal::max(index, Index(0)), Index(extent - 1)), Index(-1), wrap == metal_wrap_mode_code_black && !inside);
}

static inline auto fitted_scale(const picture_fit fit, const float2 extent, const float2 size) -> float2 {
    const float2 widths = extent / size;
    return fit == picture_fit_stretched ? float2(1.0F) : widths / (fit == picture_fit_contained ? metal::min(widths.x, widths.y) : metal::max(widths.x, widths.y));
}

// --- [READS]

constexpr constant metal::sampler edge_texels(metal::coord::pixel, metal::address::clamp_to_edge);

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

template <typename Texture>
static inline auto read_or(const Texture texture, const uint2 at, const decltype(texture.read(at)) absent) -> decltype(texture.read(at)) {
    return metal::is_null_texture(texture) ? absent : texture.read(at);
}

template <typename Texture, typename Value>
static inline auto write_bound(const Texture texture, const Value value, const uint2 at) -> void {
    metal::is_null_texture(texture) ? void() : texture.write(value, at);
}

template <typename T>
static inline auto clamped(const metal::texture2d<T, metal::access::read> texture, const int2 at, const int2 offset = int2(0)) -> metal::vec<T, 4> {
    return texture.read(edge_texels, at, offset);
}

template <int Columns, int Rows, typename T>
static inline auto clamped_pair(const metal::texture2d<T, metal::access::read> texture, const int2 at, const int2 offset = int2(0)) -> metal::block_color<metal::vec<T, 4>, Columns, Rows> {
    return texture.template block_read<Columns, Rows>(edge_texels, at, offset);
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

template <typename Value, typename Pair>
static inline auto area_sum(const float2 center, const float2 footprint, const Value none, const Pair pair) -> Value {
    const Footprint covered(center, footprint);
    const uint pairs = (covered.count.x + 1U) / 2U;
    return fold(Steps<Footprint::side * Footprint::side / 2U>(pairs * covered.count.y), none, [&](const uint index, const Value held) {
        const int2 at = covered.first + int2(int(2U * (index % pairs)), int(index / pairs));
        const float2 share = covered.share(at);
        return held + pair(at, share.y * float2(share.x, covered.share(at + int2(1, 0)).x));
    });
}

static inline auto area_average(const metal::texture2d<float, metal::access::read> image, const float2 center, const float2 footprint) -> float4 {
    return area_sum(center, footprint, float4(0.0F), [&](const int2 at, const float2 shares) {
        const auto read = image.block_read<2, 1>(edge_texels, at);
        return shares.x * read.value<0, 0>() + shares.y * read.value<1, 0>();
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

static inline auto clamped_bilinear(const metal::texture2d<float, metal::access::read> texture, const float2 point) -> float4 {
    const float2 at = point - 0.5F;
    const float2 base = metal::floor(at);
    const float2 share = at - base;
    const auto [first, second] = clamped_pair<2, 1>(texture, int2(base));
    const auto [third, fourth] = clamped_pair<2, 1>(texture, int2(base), int2(0, 1));
    return metal::mix(metal::mix(first, second, share.x), metal::mix(third, fourth, share.x), share.y);
}

struct Texture_filter {
    metal_sampling_code sampling;
    int reach;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
};

template <metal_sampling_code Kernel>
struct Sampling_kernel {
    static constexpr constant int lanes = Kernel == metal_sampling_code_nearest ? 1 : Kernel != metal_sampling_code_linear ? 4 : 2;
    static constexpr constant uint blocks = Kernel == metal_sampling_code_lanczos ? uint(metal_sampling_limit_reach) / 2U : 1U;
    int radius;

    struct Taps {
        int4 texels;
        float4 weights;
    };

    explicit Sampling_kernel(const int reach)
        : radius(Kernel == metal_sampling_code_lanczos ? metal::min(metal::max(reach, 1), int(metal_sampling_limit_reach)) : int(Kernel)) {}

    auto weights(const float share, const int4 offset) const -> float4 {
#pragma METAL fp math_mode(safe)
        const float4 distance = share - float4(offset);
        const float4 span = metal::abs(distance);
        if constexpr (Kernel == metal_sampling_code_nearest) {
            return float4(offset == 0);
        } else if constexpr (Kernel == metal_sampling_code_linear) {
            return metal::max(1.0F - span, 0.0F);
        } else if constexpr (Kernel == metal_sampling_code_cubic) {
            const float4 tail = metal::max(2.0F - span, 0.0F);
            return metal::select(-0.75F * (span - 1.0F) * tail * tail, (1.0F - span) * (1.0F + span - 1.25F * span * span), span < 1.0F);
        } else {
            const float4 window = distance / float(radius);
            const float4 lobes = safe_div(float4(share), distance, float4(1.0F)) * float4(1 - 2 * (offset & 1));
            return metal::select(float4(0.0F), lobes * safe_div(metal::precise::sinpi(window), M_PI_F * window, float4(1.0F)), metal::abs(window) < 1.0F);
        }
    }

    auto taps(const metal_wrap_mode_code wrap, const float at, const int extent, const uint block) const -> Taps {
        const float period = wrap_period(wrap, float(extent));
        const float pad = float(radius) + 1.0F;
        const float place = period > 0.0F ? coordinate_remainder(at, period) : metal::clamp(at, -pad, float(extent) + pad);
        const float center = metal::floor(place);
        const float share = place - center - 0.5F;
        const int4 offsets = metal::min(int(share >= 0.0F) - radius, 0) + 4 * int(block) + int4(0, 1, 2, 3);
        return {wrapped_index(wrap, int(center) + offsets, extent), weights(share, offsets)};
    }

    template <typename Read>
    static auto weighted(const float4 weights, const Read read) -> float4 {
        return unrolled<0, lanes>(float4(0.0F), [&](const int tap, const float4 sum) { return weights[tap] != 0.0F ? sum + weights[tap] * read(tap) : sum; });
    }

    template <typename Texture, typename Map>
    auto operator()(const Texture texture, const float2 point, const Texture_filter filter, const Map map) const -> float4 {
        const int2 size = int2(texture_extent(texture));
        const uint side = uint(metal::max(radius + 1, 2)) / 2U;
        const bool readable = present(point) && metal::all(size > 0);
        const auto sum = fold(Steps<blocks * blocks>(readable ? side * side : 0U), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
            const Taps across = taps(filter.across, point.x, size.x, index % side);
            const Taps down = taps(filter.down, point.y, size.y, index / side);
            const auto row = [&](const int y) { return weighted(across.weights, [&](const int tap) { return fetched(texture, int2(across.texels[tap], y), map); }); };
            return held
                   + metal::float2x4(
                       weighted(down.weights, [&](const int tap) { return row(down.texels[tap]); }), float4(metal::dot(across.weights, float4(1.0F)) * metal::dot(down.weights, float4(1.0F))));
        });
        return safe_div(sum[0], sum[1]);
    }
};

template <typename Texture, typename Map = Sample_identity>
static inline auto sampled(const Texture texture, const float2 point, const Texture_filter filter, const Map map = {}) -> float4 {
    return chosen<metal_sampling_code_nearest, metal_sampling_code_linear, metal_sampling_code_cubic, metal_sampling_code_lanczos>(
        filter.sampling, [&](const auto known) { return Sampling_kernel<decltype(known)::value>(filter.reach)(texture, point, filter, map); });
}

template <typename Texture, typename Map = Sample_identity>
static inline auto sampled_associated(const Texture texture, const float2 point, const Texture_filter filter, const Map map = {}) -> float4 {
    const float4 stored = sampled(texture, point, filter, map);
    return stored * (filter.sampling < metal_sampling_code_cubic ? 1.0F : safe_div(metal::saturate(stored.a), stored.a, 1.0F));
}

template <typename Read>
static inline auto ramp_value(const uint count, const float offset, const float position, const Read read) -> float4 {
    const auto interpolated = [&] {
        const float last = float(count - 1U);
        const float span = last + 2.0F * offset;
        const float index = metal::clamp(metal::fma(position, span, -offset), 0.0F, last);
        const float nearest = metal::round(index);
        const uint low = uint(index);
        return nearest == index || position == (nearest + offset) / span ? read(uint(nearest)) : metal::mix(read(low), read(low + 1U), index - float(low));
    };
    return count == 0U ? float4(0.0F) : count == 1U ? read(0U) : interpolated();
}

template <typename Texture>
static inline auto ramp_sample(const Texture table, const uint first, const uint count, const float offset, const float position) -> float4 {
    return ramp_value(count, offset, position, [&](const uint at) { return table.read(uint2(first + at, 0U)); });
}

template <typename Color>
static inline auto ramp_sample(const device Color* const colors, const uint first, const uint count, const float offset, const float position) -> float4 {
    return ramp_value(count, offset, position, [&](const uint at) { return float4(colors[first + at]); });
}

template <typename Read>
[[gnu::always_inline]] static inline auto tetrahedral(const float3 share, const Read corner) {
    const float3 rank = float3(share.yzx < share) + float3(share.zxy <= share);
    const float most = metal::max3(share.x, share.y, share.z);
    const float least = metal::min3(share.x, share.y, share.z);
    const float middle = share.x + share.y + share.z - most - least;
    const auto weighted = [&](const float weight, const uint3 at) { return weight > 0.0F ? weight * corner(at) : decltype(corner(uint3(0U)))(0.0F); };
    return weighted(1.0F - most, uint3(0U)) + weighted(most - middle, uint3(rank > 1.5F)) + weighted(middle - least, uint3(rank > 0.5F)) + weighted(least, uint3(1U));
}

template <uint Most, typename Radius>
[[gnu::always_inline]] static inline auto disc_taps(const Steps<Most> steps, const Radius radius) {
    return [=](const auto start, const auto next) __attribute__((always_inline)) {
        return fold(steps, start, [&](const uint tap, const auto held) { return next(radius((float(tap) + 0.5F) / float(steps.count)) * bearing(math_golden_angle * float(tap)), held); });
    };
}
#endif
