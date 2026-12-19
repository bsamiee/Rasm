#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "color.h"
#include "primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
static inline auto gaussian_weight(const T squared, const float sigma) -> T {
    const float variance = sigma * sigma;
    return variance >= FLT_MIN ? metal::fast::exp2(squared * (-0.5F * M_LOG2E_F / variance)) : metal::select(T(0.0F), T(1.0F), squared == 0.0F);
}

static inline auto karis_weight(const float4 color) -> float {
    const float luma = metal::max(rec709_luma(color.rgb), 0.0F);
    return 1.0F / (1.0F + luma);
}

static inline auto blur_average(const metal::float2x4 sum) -> float4 { return sum[0] / metal::max(sum[1].x, FLT_MIN); }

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
[[gnu::always_inline]] static inline auto blur_kawase(const Tap tap, const float2 position, const float2 spacing) -> float4 {
    const auto ring = [&](const auto... corners) {
        return (...
                + (tap(position + float2(corners) * spacing, Upsample ? 2.0F : 1.0F)
                    + (Upsample ? tap(position + float2(corners.x - corners.y, corners.x + corners.y) * spacing, 1.0F) : metal::float2x4(0.0F))));
    };
    const auto neighbors = ring(int2(-1, -1), int2(1, -1), int2(1, 1), int2(-1, 1));
    return blur_average(Upsample ? neighbors : neighbors + tap(position, 4.0F));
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
