#pragma once

#include "../../shading/primitives.h"
#include "../../shading/sampling.h"
#include "edges.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { feature_inputs = 16, feature_width = 8, feature_height = 4, feature_channels = 32, feature_simdgroups = 4, feature_kernel = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Read>
[[gnu::always_inline]] static inline auto adaptively_sharpened(const float4 center, const Adaptive_sharpen_parameters settings, const Read read) -> float4 {
    const auto sharpened = [&] {
        const float3 rgb = unpremultiply(center).rgb;
        const auto straight = [&](const float2 offset) __attribute__((always_inline)) {
            const float4 tap = read(offset);
            return metal::mix(rgb, unpremultiply(tap).rgb, metal::saturate(tap.a / center.a));
        };
        const auto ring = [&](const float2 first) {
            const float2 second(-first.y, first.x);
            const auto pair = [&](const float2 offset) {
                const float3 a = straight(offset);
                const float3 b = straight(-offset);
                return metal::float3x3(metal::min(a, b), metal::max(a, b), (rgb - a) + (rgb - b));
            };
            const auto a = pair(first);
            const auto b = pair(second);
            return metal::float3x3(metal::min3(rgb, a[0], b[0]), metal::max3(rgb, a[1], b[1]), a[2] + b[2]);
        };
        const auto cross = ring(float2(settings.radius, 0.0F));
        const auto corners = ring(float2(settings.radius));
        const float3 low = metal::mix(cross[0], metal::min(cross[0], corners[0]), 0.5F);
        const float3 high = metal::mix(cross[1], metal::max(cross[1], corners[1]), 0.5F);
        const float3 weights = float3(settings.luminance);
        const float luma = metal::abs(metal::dot(rgb, weights));
        const float contrast = metal::dot(high - low, weights) / metal::max(1.0F, luma);
        const float gain = settings.amount * (settings.ceiling > settings.onset ? 1.0F - metal::smoothstep(settings.onset, settings.ceiling, contrast) : float(contrast <= settings.onset));
        const float3 detail = 0.15F * cross[2] + 0.10F * corners[2];
        return float4(center.a * metal::clamp(metal::fma(float3(gain), detail, rgb), low, high), center.a);
    };
    return center.a > 0.0F && settings.amount != 0.0F && settings.radius > 0.0F ? sharpened() : center;
}
#endif
