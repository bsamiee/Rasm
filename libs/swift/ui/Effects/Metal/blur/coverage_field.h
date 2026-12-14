#pragma once

#include <metal_stdlib>

#include "graphics/effects/coverage.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto coverage_value(const shader_coverage field, const float value) -> float { return field.inverted != 0U ? 1.0F - metal::saturate(value) : metal::saturate(value); }

static inline auto analytic_coverage(const shader_coverage field, const float2 position, const float4 bounds) -> float {
    const float2 uv = (position - bounds.xy) / metal::max(bounds.zw, float2(1e-4F));
    const float2 axis = field.shape.zw - field.shape.xy;
    const auto rounded = [&] {
        const float distance = sdf_continuous_squircle(position - bounds.xy - field.shape.xy * bounds.zw, field.shape.zw * bounds.zw, field.radius);
        return 1.0F - metal::smoothstep(-0.5F, 0.5F, distance / metal::max(field.feather, 1e-4F));
    };
    const auto covered = [&]() -> float {
        switch (field.kind) {
        case shader_coverage_kind_constant:
            return field.shape.x;
        case shader_coverage_kind_linear:
            return safe_div(metal::dot(uv - field.shape.xy, axis), metal::length_squared(axis), 0.0F);
        case shader_coverage_kind_rounded:
            return rounded();
        case shader_coverage_kind_stretched:
        case shader_coverage_kind_contained:
        case shader_coverage_kind_covering:
            return 1.0F;
        }
    };
    return coverage_value(field, covered());
}

static inline auto fitted_coverage_uv(const shader_coverage_kind fit, const float2 uv, const float2 extent, const float2 size) -> float2 {
    const float2 target = metal::max(extent, float2(1e-4F));
    const float2 scales = target / metal::max(size, 1.0F);
    const float2 filled = fit == shader_coverage_kind_stretched ? target : size * (fit == shader_coverage_kind_contained ? metal::min(scales.x, scales.y) : metal::max(scales.x, scales.y));
    return 0.5F + (uv - 0.5F) * target / metal::max(filled, 1e-4F);
}

static inline auto image_coverage(const shader_coverage field, const float2 uv, const float2 extent, const metal::texture2d<half> image) -> float {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    return coverage_value(field, float(image.sample(linear, fitted_coverage_uv(field.kind, uv, extent, float2(image.get_width(), image.get_height()))).a));
}
