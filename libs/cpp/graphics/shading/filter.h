#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "primitives.h"
#include "textures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
static inline auto gaussian_weight(const T squared, const float sigma) -> T {
    const float variance = sigma * sigma;
    return variance >= FLT_MIN ? metal::fast::exp2(squared * (-0.5F * M_LOG2E_F / variance)) : metal::select(T(0.0F), T(1.0F), squared == 0.0F);
}

static inline auto karis_weight(const float4 color) -> float { return 1.0F / (1.0F + metal::max(rec709_luma(color.rgb), 0.0F)); }

static inline auto footprint_taps(const float footprint, const float budget) -> float { return metal::max(1.0F, metal::min(metal::ceil(footprint), metal::floor(budget))); }

static inline auto blur_average(const metal::float2x4 sum) -> float4 { return safe_div(float4(sum[0]), float4(sum[1])); }

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_cubic(const Tap tap, const float2 grid, const float2 interval) -> float4 {
    return blur_average(cubic_bspline_taps([&](const float2 point, const float weight) { return tap(point * interval, weight); }, grid, bool2(true)));
}

template <typename Tap, typename Weight>
[[gnu::always_inline]] static inline auto blur_karis(const Tap tap, const float2 position, const float2 spacing, const Weight response, const float outer = 2.0F) -> float4 {
    const auto at = [&](const float x, const float y) { return tap(position + float2(x, y) * spacing, 0.25F); };
    const auto group = [&](const metal::float2x4 sum, const float weight) { return sum * (weight * response(blur_average(sum))); };
    const auto middle = at(0.0F, 0.0F);
    const auto center = at(-1.0F, -1.0F) + at(1.0F, -1.0F) + at(-1.0F, 1.0F) + at(1.0F, 1.0F);
    const auto surrounded = [&] {
        const auto left = at(-outer, 0.0F) + middle;
        const auto right = at(outer, 0.0F) + middle;
        const auto row = [&](const float y) {
            const auto axis = at(0.0F, y);
            return group(left + at(-outer, y) + axis, 0.125F) + group(right + axis + at(outer, y), 0.125F);
        };
        return row(-outer) + row(outer);
    };
    return blur_average(group(center, 0.5F) + (outer > 0.0F ? surrounded() : group(middle * 4.0F, 0.5F)));
}

template <typename Tap>
[[gnu::always_inline]] static inline auto kawase_ring(const Tap tap, const float2 first) -> metal::float2x4 {
    const auto pair = [&](const float2 corner, const float2 axis) { return tap(corner, 2.0F) + tap(axis, 1.0F); };
    const float2 next(-first.x, first.y);
    const float2 vertical(0.0F, 2.0F * first.y);
    const float2 horizontal(2.0F * next.x, 0.0F);
    return pair(first, vertical) + pair(next, horizontal) + pair(-first, -vertical) + pair(-next, -horizontal);
}

template <uint Most, typename Sum, typename Spoke, typename Term>
[[gnu::always_inline]] static inline auto radial_sum(const Steps<Most> steps, const Sum start, const Spoke spoke, const float angle, const Term term) -> Sum {
    const metal::float2x2 turn = rotation(angle);

    struct State {
        Sum sum;
        Spoke direction;
    };

    return fold(steps, State{start, spoke}, [&](const uint index, const State state) { return State{state.sum + term(state.direction, float(index)), turn * state.direction}; }).sum;
}

#endif
