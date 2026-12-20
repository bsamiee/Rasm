#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "primitives.h"
#else
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_wrap_mode_code : uint32_t { metal_wrap_mode_code_black, metal_wrap_mode_code_clamp, metal_wrap_mode_code_periodic, metal_wrap_mode_code_mirror } metal_wrap_mode_code;

typedef enum metal_sampling_code : uint32_t { metal_sampling_code_nearest, metal_sampling_code_linear, metal_sampling_code_cubic, metal_sampling_code_lanczos } metal_sampling_code;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Texture, typename... Level>
static inline auto texture_extent(const Texture texture, const Level... level) -> uint2 {
    return uint2(texture.get_width(level...), texture.get_height(level...));
}

static inline auto cubic_bspline_axis(const float grid) -> float4 {
    const float whole = metal::floor(grid);
    const float share = grid - whole;
    const float2 t(share, 1.0F - share);
    const float2 outer = t * t * t;
    const float2 inner = 4.0F + t * t * (3.0F * t - 6.0F);
    const float2 sums = inner + outer.yx;
    return float4(whole + float2(-0.5F, 1.5F) + float2(inner.x, outer.x) / sums, sums * (1.0F / 6.0F));
}

static inline auto cubic_bspline_pixel(const metal::texture2d<float, metal::access::sample> image, const float2 pixel, const bool2 smooth = bool2(true)) -> float4 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 size = texture_extent(image);
    const bool2 filter = smooth && size > 1U;
    const float2 at = metal::select(pixel, float2(0.5F), size == 1U);
    const float4 across = filter.x ? cubic_bspline_axis(at.x - 0.5F) : float4(at.xx, 1.0F, 0.0F);
    const auto row = [&](const float y) {
        const float4 first = image.sample(linear, float2(across.x, y));
        return filter.x ? metal::mix(first, image.sample(linear, float2(across.y, y)), across.w) : first;
    };
    const auto rows = [&] {
        const float4 down = cubic_bspline_axis(at.y - 0.5F);
        return metal::mix(row(down.x), row(down.y), down.w);
    };
    return filter.y ? rows() : row(at.y);
}

static inline auto cubic_bspline(const metal::texture2d<float, metal::access::sample> image, const float2 uv) -> float4 { return cubic_bspline_pixel(image, uv * float2(texture_extent(image))); }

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

template <typename Texture>
static inline auto fetched(const Texture texture, const int2 index) -> float4 {
    return metal::all(index >= 0) ? texture.read(uint2(index)) : float4(0.0F);
}

template <typename Texture>
static inline auto texel(const Texture texture, const int2 index, const metal_wrap_mode_code across, const metal_wrap_mode_code down) -> float4 {
    return fetched(texture, int2(wrapped_index(across, index.x, int(texture.get_width())), wrapped_index(down, index.y, int(texture.get_height()))));
}

template <typename T>
static inline auto clamped(const metal::texture2d<T, metal::access::read> texture, const int2 at) -> metal::vec<T, 4> {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    return texture.read(edge, at);
}

static inline auto sampled_normal(const metal::texture2d<float, metal::access::read> normals, const uint2 at, const bool available) -> float3 {
    const float3 normal = available ? normals.read(at).xyz : float3(0.0F);
    return present(normal) ? safe_normalize(normal, 1e-6F) : float3(0.0F);
}

template <typename Texture, typename Map>
static inline auto bilinear(const Texture texture, const float2 point, const metal_wrap_mode_code across, const metal_wrap_mode_code down, const float2 offset, const Map map) -> float4 {
    const int2 size = int2(texture_extent(texture));
    const float2 column = folded(across, point.x, float(size.x), offset.x);
    const float2 row = folded(down, point.y, float(size.y), offset.y);
    const float2 at = float2(column.x, row.x) - 0.5F;
    const int2 base = int2(metal::floor(at));
    const float2 share = at - float2(base);
    const int left = wrapped_index(across, base.x, size.x);
    const int right = wrapped_index(across, base.x + 1, size.x);
    const auto horizontal = [&](const int y) __attribute__((always_inline)) {
        const int line = wrapped_index(down, y, size.y);
        const float4 first = map(fetched(texture, int2(left, line)));
        return share.x > 0.0F && left != right ? metal::mix(first, map(fetched(texture, int2(right, line))), share.x) : first;
    };
    const auto interpolated = [&] {
        const float4 upper = horizontal(base.y);
        return share.y > 0.0F ? metal::mix(upper, horizontal(base.y + 1), share.y) : upper;
    };
    const float opacity = column.y * row.y;
    return opacity > 0.0F ? interpolated() * opacity : float4(0.0F);
}

template <typename Texture>
static inline auto bilinear(const Texture texture, const float2 point, const metal_wrap_mode_code across, const metal_wrap_mode_code down, const float2 offset = float2(0.0F)) -> float4 {
    return bilinear(texture, point, across, down, offset, [](const float4 stored) { return stored; });
}

template <typename Texture>
static inline auto sampled(const Texture texture, const float2 point, const metal_sampling_code sampling, const int reach, const metal_wrap_mode_code across, const metal_wrap_mode_code down)
    -> float4 {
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
        const float2 origin = metal::floor(at - 0.5F);
        const float2 share = at - 0.5F - origin;
        const auto cardinal = [&](const float fraction, const int4 offset) {
            const float4 distance = fraction - float4(offset);
            const auto lanczos = [&] {
                const float4 squared = distance * distance;
                const float4 sign = metal::select(float4(1.0F), float4(-1.0F), (offset & 1) != 0);
                return sign * metal::precise::sinpi(distance / support) / squared;
            };
            const auto cubic = [&] {
                constexpr float slope = -0.75F;
                const float4 span = metal::abs(distance);
                const float4 beyond = span - 2.0F;
                const float4 near = (1.0F - span) * (1.0F + span - (slope + 2.0F) * span * span);
                const float4 far = slope * (span - 1.0F) * beyond * beyond;
                return metal::select(far, near, span < 1.0F);
            };
            return fraction == 0.0F ? float4(offset == 0) : metal::select(float4(0.0F), sampling == metal_sampling_code_lanczos ? lanczos() : cubic(), offset <= radius);
        };
        const auto axis = [&](const float fraction, const auto collect) {
            const uint taps = fraction == 0.0F ? 1U : uint(radius) * 2U;
            const int first = fraction == 0.0F ? 0 : 1 - radius;
            return fold(0U, taps, 4U, metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 sum) {
                const int4 offsets = first + int(index) + int4(0, 1, 2, 3);
                return sum + collect(offsets, cardinal(fraction, offsets));
            });
        };
        const auto columns = [&](const int4 offsets, const float4 weights) {
            const int4 x = wrapped_index(across, int(origin.x) + offsets, size.x);
            const auto rows = [&](const int4 places, const float4 vertical) {
                const int4 y = wrapped_index(down, int(origin.y) + places, size.y);
                const auto gather = [&](const int line, const float gain) {
                    const auto tap = [&](const int column, const float weight) { return weight != 0.0F ? fetched(texture, int2(column, line)) * weight : float4(0.0F); };
                    return gain != 0.0F ? gain * (tap(x.x, weights.x) + tap(x.y, weights.y) + tap(x.z, weights.z) + tap(x.w, weights.w)) : float4(0.0F);
                };
                return metal::float2x4(gather(y.x, vertical.x) + gather(y.y, vertical.y) + gather(y.z, vertical.z) + gather(y.w, vertical.w), float4(metal::dot(vertical, float4(1.0F))));
            };
            const auto sum = axis(share.y, rows);
            return metal::float2x4(safe_div(float4(sum[0]), float4(sum[1])), float4(metal::dot(weights, float4(1.0F))));
        };
        const auto sum = axis(share.x, columns);
        return safe_div(float4(sum[0]), float4(sum[1]));
    };
    const auto read = [&]() __attribute__((always_inline)) -> float4 {
        switch (sampling) {
        case metal_sampling_code_nearest:
            return texel(texture, int2(metal::floor(at)), across, down);
        case metal_sampling_code_linear:
            return bilinear(texture, at, across, down);
        case metal_sampling_code_cubic:
        case metal_sampling_code_lanczos:
            return radius == 0 || metal::all(metal::fract(at) == 0.5F) ? texel(texture, int2(metal::floor(at)), across, down) : filtered();
        }
    };
    return present(point) && metal::all(size > 0) ? read() : float4(0.0F);
}

template <typename Texture>
static inline auto sampled_associated(
    const Texture texture, const float2 point, const metal_sampling_code sampling, const int reach, const metal_wrap_mode_code across, const metal_wrap_mode_code down) -> float4 {
    const float4 stored = sampled(texture, point, sampling, reach, across, down);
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
