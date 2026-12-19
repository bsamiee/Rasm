#pragma once

#include "../../shading/primitives.h"
#include "../../shading/sampling.h"
#include "edges.h"

// --- [MODELS] --------------------------------------------------------------------------

enum { feature_inputs = 16, feature_width = 8, feature_height = 4, feature_channels = 32, feature_simdgroups = 4, feature_kernel = 3 };

typedef struct Convolution {
    uint32_t width;
    uint32_t height;
    int32_t origin_x;
    int32_t origin_y;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
} Convolution;

typedef struct Convolution_edges {
    Convolution window;
    Edge_response_parameters response;
    uint32_t count;
} Convolution_edges;

typedef struct Adaptive_sharpen_parameters {
    packed_float3 luminance;
    float amount;
    float radius;
    float onset;
    float ceiling;
} Adaptive_sharpen_parameters;

static_assert(sizeof(Convolution) == 24U && alignof(Convolution) == 4U);
static_assert(sizeof(Convolution_edges) == 36U && alignof(Convolution_edges) == 4U);
static_assert(sizeof(Adaptive_sharpen_parameters) == 28U && alignof(Adaptive_sharpen_parameters) == 4U);
static_assert(__builtin_offsetof(Convolution, origin_x) == 8U && __builtin_offsetof(Convolution, across) == 16U);
static_assert(__builtin_offsetof(Convolution_edges, response) == 24U && __builtin_offsetof(Convolution_edges, count) == 32U);

#ifdef __METAL_VERSION__
#include "../../shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
[[gnu::always_inline]] static inline auto adaptively_sharpened(const float4 center, const Adaptive_sharpen_parameters settings, const Read read) -> float4 {
    const auto sharpened = [&] {
        const float3 rgb = unpremultiply(center).rgb;
        const auto straight = [&](const float2 offset) __attribute__((always_inline)) {
            const float4 tap = read(offset);
            return metal::mix(rgb, unpremultiply(tap).rgb, metal::saturate(tap.a / center.a));
        };
        const float2 axis(settings.radius, 0.0F);
        const float2 corner(settings.radius, settings.radius);
        const float3 left = straight(-axis);
        const float3 right = straight(axis);
        const float3 top = straight(-axis.yx);
        const float3 bottom = straight(axis.yx);
        const float3 top_left = straight(-corner);
        const float3 top_right = straight(float2(corner.x, -corner.y));
        const float3 bottom_left = straight(float2(-corner.x, corner.y));
        const float3 bottom_right = straight(corner);
        const float3 cross_low = metal::min3(rgb, metal::min(left, right), metal::min(top, bottom));
        const float3 cross_high = metal::max3(rgb, metal::max(left, right), metal::max(top, bottom));
        const float3 corner_low = metal::min(metal::min(top_left, top_right), metal::min(bottom_left, bottom_right));
        const float3 corner_high = metal::max(metal::max(top_left, top_right), metal::max(bottom_left, bottom_right));
        const float3 low = 0.5F * (cross_low + metal::min(cross_low, corner_low));
        const float3 high = 0.5F * (cross_high + metal::max(cross_high, corner_high));
        const float3 weights = float3(settings.luminance);
        const float luma = metal::max(metal::dot(rgb, weights), 0.0F);
        const float contrast = metal::dot(high - low, weights) / metal::max(1.0F, luma);
        const float gain = settings.amount * (settings.ceiling > settings.onset ? 1.0F - metal::smoothstep(settings.onset, settings.ceiling, contrast) : float(contrast <= settings.onset));
        const float3 surround = 0.15F * (left + right + top + bottom) + 0.10F * (top_left + top_right + bottom_left + bottom_right);
        const float3 detail = rgb - surround;
        return float4(center.a * metal::clamp(metal::fma(float3(gain), detail, rgb), low, high), center.a);
    };
    return center.a > 0.0F && settings.amount != 0.0F && settings.radius > 0.0F ? sharpened() : center;
}
#endif
