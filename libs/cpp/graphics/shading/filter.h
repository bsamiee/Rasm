#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "color.h"
#include "primitives.h"
#include "sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
static inline auto gaussian_weight(const T squared, const float sigma) -> T {
    const float variance = sigma * sigma;
    return variance >= FLT_MIN ? metal::fast::exp2(squared * (-0.5F * M_LOG2E_F / variance)) : metal::select(T(0.0F), T(1.0F), squared == 0.0F);
}

static inline auto karis_weight(const float4 color) -> float { return 1.0F / (1.0F + metal::max(rec709_luma(color.rgb), 0.0F)); }

static inline auto blur_average(const metal::float2x4 sum) -> float4 { return safe_div(float4(sum[0]), float4(sum[1])); }

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_cubic(const Tap tap, const float2 grid, const float2 interval) -> float4 {
    const float4 x = cubic_bspline_axis(grid.x);
    const float4 y = cubic_bspline_axis(grid.y);
    const float2 first = float2(x.x, y.x) * interval;
    const float2 last = float2(x.y, y.y) * interval;
    return blur_average(tap(first, x.z * y.z) + tap(float2(last.x, first.y), x.w * y.z) + tap(float2(first.x, last.y), x.z * y.w) + tap(last, x.w * y.w));
}

template <typename Tap, typename Weight>
[[gnu::always_inline]] static inline auto blur_karis(const Tap tap, const float2 position, const float2 spacing, const Weight response) -> float4 {
    const auto at = [&](const float x, const float y) { return tap(position + float2(x, y) * spacing, 0.25F); };
    const auto group = [&](const metal::float2x4 sum, const float weight) { return sum * (weight * response(blur_average(sum))); };
    const auto middle = at(0.0F, 0.0F);
    const auto left = at(-2.0F, 0.0F) + middle;
    const auto right = at(2.0F, 0.0F) + middle;
    const auto row = [&](const float y) {
        const auto axis = at(0.0F, y);
        return group(left + at(-2.0F, y) + axis, 0.125F) + group(right + axis + at(2.0F, y), 0.125F);
    };
    const auto center = at(-1.0F, -1.0F) + at(1.0F, -1.0F) + at(-1.0F, 1.0F) + at(1.0F, 1.0F);
    return blur_average(group(center, 0.5F) + row(-2.0F) + row(2.0F));
}

template <bool Upsample, typename Tap>
[[gnu::always_inline]] static inline auto kawase_ring(const Tap tap, const float2 first) -> metal::float2x4 {
    const auto pair = [&](const float2 corner, const float2 axis) {
        const auto diagonal = tap(corner, Upsample ? 2.0F : 1.0F);
        return Upsample ? diagonal + tap(axis, 1.0F) : diagonal;
    };
    const float2 next(-first.x, first.y);
    const float2 vertical(0.0F, 2.0F * first.y);
    const float2 horizontal(2.0F * next.x, 0.0F);
    return pair(first, vertical) + pair(next, horizontal) + pair(-first, -vertical) + pair(-next, -horizontal);
}

template <bool Upsample, typename Tap>
[[gnu::always_inline]] static inline auto blur_kawase(const Tap tap, const float2 position, const float2 spacing) -> float4 {
    const auto ring = kawase_ring<Upsample>([&](const float2 offset, const float weight) { return tap(position + offset, weight); }, -spacing);
    return blur_average(ring + (Upsample ? metal::float2x4(0.0F) : tap(position, 4.0F)));
}

template <typename Sum, typename Spoke, typename Term>
[[gnu::always_inline]] static inline auto radial_sum(const Sum start, const Spoke spoke, const float angle, const float count, const Term term) -> Sum {
    const metal::float2x2 turn = rotation(angle);

    struct State {
        Sum sum;
        Spoke direction;
    };

    return fold(0U, uint(metal::ceil(metal::max(count, 0.0F))), 1U, State{start, spoke}, [&](const uint index, const State state) {
        return State{state.sum + term(state.direction, float(index)), turn * state.direction};
    }).sum;
}

#endif
