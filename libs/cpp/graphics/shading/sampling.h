#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/primitives.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_wrap_mode_code { metal_wrap_mode_code_black, metal_wrap_mode_code_clamp, metal_wrap_mode_code_periodic, metal_wrap_mode_code_mirror } metal_wrap_mode_code;

typedef enum metal_sampling_code { metal_sampling_code_nearest, metal_sampling_code_linear, metal_sampling_code_cubic, metal_sampling_code_lanczos } metal_sampling_code;

static_assert(sizeof(metal_wrap_mode_code) == 4U && alignof(metal_wrap_mode_code) == 4U);
static_assert(sizeof(metal_sampling_code) == 4U && alignof(metal_sampling_code) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Texture>
static inline auto texture_extent(const Texture texture) -> uint2 {
    return uint2(texture.get_width(), texture.get_height());
}

static inline auto coordinate_remainder(const float point, const float period) -> float { return metal::abs(point) < period ? point : metal::fmod(point, period); }

static inline auto cubic_bspline_pixel(const metal::texture2d<float, metal::access::sample> image, const float2 pixel, const bool2 smooth = bool2(true)) -> float4 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    const auto axis = [](const float at) {
        const float whole = metal::floor(at - 0.5F);
        const float share = at - 0.5F - whole;
        const float rest = 1.0F - share;
        const float b = 4.0F + share * share * (3.0F * share - 6.0F);
        const float d = share * share * share;
        const float near = rest * rest * rest + b;
        const float far = 4.0F + rest * rest * (3.0F * rest - 6.0F) + d;
        return float3(whole - 0.5F + b / near, whole + 1.5F + d / far, far * (1.0F / 6.0F));
    };
    const uint2 size = texture_extent(image);
    const bool2 filter = smooth && size > 1U;
    const float2 at = metal::select(pixel, float2(0.5F), size == 1U);
    const float3 across = filter.x ? axis(at.x) : float3(at.xx, 0.0F);
    const auto row = [&](const float y) {
        const float4 first = image.sample(linear, float2(across.x, y));
        return filter.x ? metal::mix(first, image.sample(linear, float2(across.y, y)), across.z) : first;
    };
    const auto rows = [&] {
        const float3 down = axis(at.y);
        return metal::mix(row(down.x), row(down.y), down.z);
    };
    return filter.y ? rows() : row(at.y);
}

static inline auto cubic_bspline(const metal::texture2d<float, metal::access::sample> image, const float2 uv) -> float4 { return cubic_bspline_pixel(image, uv * float2(texture_extent(image))); }

static inline auto folded(const metal_wrap_mode_code wrap, const float point, const float size, const float offset) -> float2 {
#pragma METAL fp math_mode(safe)
    const auto cycled = [&](const bool mirror) {
        const float period = mirror ? 2.0F * size : size;
        const float turn = coordinate_remainder(coordinate_remainder(point, period) + coordinate_remainder(offset, period), period);
        const float span = metal::abs(turn);
        return float2(mirror ? metal::min(span, period - span) : metal::select(turn, turn + period, turn < 0.0F), 1.0F);
    };
    const float at = point + offset;
    switch (wrap) {
    case metal_wrap_mode_code_black:
        return float2(metal::clamp(at, 0.5F, size - 0.5F), metal::saturate(0.5F + metal::min(at, size - at)));
    case metal_wrap_mode_code_clamp:
        return float2(metal::clamp(at, 0.5F, size - 0.5F), 1.0F);
    case metal_wrap_mode_code_periodic:
        return cycled(false);
    case metal_wrap_mode_code_mirror:
        return cycled(true);
    }
}

static inline auto bounded(const metal_wrap_mode_code wrap, const metal_sampling_code sampling, const float point, const float size) -> float2 {
    const auto nearest = [&]() -> float {
        switch (wrap) {
        case metal_wrap_mode_code_black:
        case metal_wrap_mode_code_clamp:
            return metal::floor(point) + 0.5F;
        case metal_wrap_mode_code_periodic:
            return metal::floor(coordinate_remainder(point, size)) + 0.5F;
        case metal_wrap_mode_code_mirror:
            return metal::floor(coordinate_remainder(point, 2.0F * size)) + 0.5F;
        }
    };
    return folded(wrap, sampling == metal_sampling_code_nearest ? nearest() : point, size, 0.0F);
}

static inline auto wrapped_index(const metal_wrap_mode_code wrap, const int index, const int extent) -> int {
    const auto cycled = [&](const bool mirror) {
        const int period = mirror ? 2 * extent : extent;
        const int remainder = index % period;
        const int positive = metal::select(remainder, remainder + period, remainder < 0);
        return mirror ? metal::min(positive, period - 1 - positive) : positive;
    };
    const auto outside = [&]() -> int {
        switch (wrap) {
        case metal_wrap_mode_code_black:
            return -1;
        case metal_wrap_mode_code_clamp:
            return metal::clamp(index, 0, extent - 1);
        case metal_wrap_mode_code_periodic:
            return cycled(false);
        case metal_wrap_mode_code_mirror:
            return cycled(true);
        }
    };
    return uint(index) < uint(extent) ? index : outside();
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
    return present(normal) && metal::length_squared(normal) > 1e-6F ? safe_normalize(normal) : float3(0.0F);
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
    const int2 size = int2(texture_extent(texture));
    const float support = float(reach);
    const auto confined = [pad = support + 1.0F](const metal_wrap_mode_code wrap, const float at, const float extent) -> float {
        switch (wrap) {
        case metal_wrap_mode_code_black:
        case metal_wrap_mode_code_clamp:
            return metal::clamp(at, -pad, extent + pad);
        case metal_wrap_mode_code_periodic:
            return coordinate_remainder(at, extent);
        case metal_wrap_mode_code_mirror:
            return coordinate_remainder(at, 2.0F * extent);
        }
    };
    const float2 at = float2(confined(across, point.x, float(size.x)), confined(down, point.y, float(size.y)));
    const float2 origin = metal::floor(at - 0.5F);
    const float2 share = at - 0.5F - origin;
    const auto weight = [&](const auto distance) {
        constexpr float cubic_a = -0.75F;
        const auto span = metal::abs(distance);
        const auto zero = decltype(span)(0.0F);
        const auto lanczos = [&] {
            const auto x = metal::select(span, decltype(span)(1.0F), span == 0.0F);
            const auto sinc = support * metal::sinpi(x) * metal::sinpi(x / support) / (M_PI_F * M_PI_F * x * x);
            return metal::select(metal::select(zero, sinc, span < support), decltype(span)(1.0F), span == 0.0F);
        };
        const auto near = ((cubic_a + 2.0F) * span - (cubic_a + 3.0F)) * span * span + 1.0F;
        const auto far = metal::select(zero, ((cubic_a * span - 5.0F * cubic_a) * span + 8.0F * cubic_a) * span - 4.0F * cubic_a, span < 2.0F);
        return sampling == metal_sampling_code_lanczos ? lanczos() : metal::select(far, near, span < 1.0F);
    };
    const uint taps = uint(metal::max(reach, 0)) * 2U;
    const auto offset = [reach](const uint tap) { return int(tap) + (1 - reach); };
    const auto strip = [&](const uint start, const float4 sum) __attribute__((always_inline)) {
        const int first = offset(start);
        const int4 lane = int4(first) + int4(0, 1, 2, 3);
        const float4 weights = metal::select(float4(0.0F), weight(share.x - float4(lane)), lane <= reach);
        const int4 columns = [&](const auto... index) { return int4(wrapped_index(across, int(origin.x) + index, size.x)...); }(lane.x, lane.y, lane.z, lane.w);
        const auto added = [&](const uint index, const float4 held) __attribute__((always_inline)) {
            const int row = offset(index);
            const float4 gains = weight(share.y - float(row)) * weights;
            const int line = wrapped_index(down, int(origin.y) + row, size.y);
            const auto tap = [&](const int column, const float gain) { return gain != 0.0F ? fetched(texture, int2(column, line)) * gain : float4(0.0F); };
            return held + tap(columns[0], gains.x) + tap(columns[1], gains.y) + tap(columns[2], gains.z) + tap(columns[3], gains.w);
        };
        return fold(0U, taps, 1U, sum, added);
    };
    const auto filtered = [&]() __attribute__((always_inline)) {
        const float2 total = fold(0U, taps, 1U, float2(0.0F), [&](const uint tap, const float2 sum) { return sum + weight(share - float(offset(tap))); });
        return metal::all(share == 0.0F) ? texel(texture, int2(origin), across, down) : fold(0U, taps, 4U, float4(0.0F), strip) / (total.x * total.y);
    };
    const auto read = [&]() __attribute__((always_inline)) -> float4 {
        switch (sampling) {
        case metal_sampling_code_nearest:
            return texel(texture, int2(metal::floor(at)), across, down);
        case metal_sampling_code_linear:
            return bilinear(texture, at, across, down);
        case metal_sampling_code_cubic:
        case metal_sampling_code_lanczos:
            return filtered();
        }
    };
    return metal::all(metal::isfinite(point)) && metal::all(size > 0) ? read() : float4(0.0F);
}

template <typename Texture>
static inline auto sampled_associated(
    const Texture texture, const float2 point, const metal_sampling_code sampling, const int reach, const metal_wrap_mode_code across, const metal_wrap_mode_code down) -> float4 {
    const float4 stored = sampled(texture, point, sampling, reach, across, down);
    const auto bounded_alpha = [&] { return stored.a > 1.0F ? float4(stored.rgb / stored.a, 1.0F) : metal::select(stored, float4(0.0F), stored.a < 0.0F); };
    switch (sampling) {
    case metal_sampling_code_nearest:
    case metal_sampling_code_linear:
        return stored;
    case metal_sampling_code_cubic:
    case metal_sampling_code_lanczos:
        return bounded_alpha();
    }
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
