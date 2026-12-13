#pragma once

#include <metal_stdlib>

#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto coverage_value(const float value, const float inverted) -> float { return inverted > 0.5F ? 1.0F - metal::saturate(value) : metal::saturate(value); }

static inline auto analytic_coverage(const float2 position, const float4 bounds, const float4 shape, const float4 control) -> float {
    const float2 uv = (position - bounds.xy) / metal::max(bounds.zw, float2(1e-4F));
    const float2 axis = shape.zw - shape.xy;
    const auto rounded = [&]() {
        const float2 local = position - bounds.xy - shape.xy * bounds.zw;
        const float distance = sdf_continuous_squircle(local, shape.zw * bounds.zw, control.z);
        return 1.0F - metal::smoothstep(-0.5F, 0.5F, distance / metal::max(control.w, 1e-4F));
    };
    const float value = control.x == 0.0F ? shape.x : control.x == 1.0F ? safe_div(metal::dot(uv - shape.xy, axis), metal::length_squared(axis), 0.0F) : rounded();
    return coverage_value(value, control.y);
}

static inline auto fitted_coverage_uv(const float2 uv, const float2 extent, const float2 size, const float fit) -> float2 {
    const float2 target = metal::max(extent, float2(1e-4F));
    const float2 scales = target / metal::max(size, 1.0F);
    const float2 filled = fit == 0.0F ? target : size * (fit == 1.0F ? metal::min(scales.x, scales.y) : metal::max(scales.x, scales.y));
    return 0.5F + (uv - 0.5F) * target / metal::max(filled, 1e-4F);
}
