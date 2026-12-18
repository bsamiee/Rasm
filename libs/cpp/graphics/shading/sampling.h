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

static inline auto cubic_bspline(const metal::texture2d<float, metal::access::sample> image, const float2 uv) -> float4 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 size = texture_extent(image);
    const float2 extent = float2(size);
    const float2 grid = uv * extent - 0.5F;
    const float2 whole = metal::floor(grid);
    const float2 share = grid - whole;
    const float2 rest = 1.0F - share;
    const float2 a = rest * rest * rest;
    const float2 b = 4.0F + share * share * (3.0F * share - 6.0F);
    const float2 c = 4.0F + rest * rest * (3.0F * rest - 6.0F);
    const float2 d = share * share * share;
    const float2 near = a + b;
    const float2 far = c + d;
    const float2 first = whole - 0.5F + b / near;
    const float2 last = whole + 1.5F + d / far;
    const float2 weight = far * (1.0F / 6.0F);
    const auto row = [&](const float y) { return metal::mix(image.sample(linear, float2(first.x, y)), image.sample(linear, float2(last.x, y)), weight.x); };
    const auto column = [&] { return metal::mix(image.sample(linear, float2(0.5F, first.y)), image.sample(linear, float2(0.5F, last.y)), weight.y); };
    return size.x == 1U ? (size.y == 1U ? image.read(uint2(0U)) : column()) : size.y == 1U ? row(0.5F) : metal::mix(row(first.y), row(last.y), weight.y);
}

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
    const auto totals = [&](const auto& self, const float2 total, const int step) -> float2 { return step <= reach ? self(self, total + weight(share - float(step)), step + 1) : total; };
    const auto strip = [&](const float4 sum, const int first) __attribute__((always_inline)) {
        const int4 lane = int4(first) + int4(0, 1, 2, 3);
        const float4 weights = metal::select(float4(0.0F), weight(share.x - float4(lane)), lane <= reach);
        const int4 columns = [&](const auto... index) { return int4(wrapped_index(across, int(origin.x) + index, size.x)...); }(lane.x, lane.y, lane.z, lane.w);
        const auto added = [&](const float4 held, const int row) __attribute__((always_inline)) {
            const float4 gains = weight(share.y - float(row)) * weights;
            const int line = wrapped_index(down, int(origin.y) + row, size.y);
            const auto tap = [&](const int column, const float gain) { return gain != 0.0F ? fetched(texture, int2(column, line)) * gain : float4(0.0F); };
            return held + tap(columns[0], gains.x) + tap(columns[1], gains.y) + tap(columns[2], gains.z) + tap(columns[3], gains.w);
        };
        const auto rows = [&](const auto& self, const float4 held, const int row) __attribute__((always_inline)) -> float4 { return row <= reach ? self(self, added(held, row), row + 1) : held; };
        return rows(rows, sum, 1 - reach);
    };
    const auto swept = [&](const auto& self, const float4 sum, const int first) __attribute__((always_inline)) -> float4 { return first <= reach ? self(self, strip(sum, first), first + 4) : sum; };
    const auto filtered = [&]() __attribute__((always_inline)) {
        const float2 total = totals(totals, float2(0.0F), 1 - reach);
        return metal::all(share == 0.0F) ? texel(texture, int2(origin), across, down) : swept(swept, float4(0.0F), 1 - reach) / (total.x * total.y);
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
