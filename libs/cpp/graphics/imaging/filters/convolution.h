#pragma once

#include "graphics/imaging/filters/edges.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { convolution_tap_limit = 1U << 14U, convolution_tile_bytes = 1U << 14U };

enum { fourier_tile_side = 256, fourier_samples_per_lane = 16, fourier_lines_per_group = 512 / fourier_tile_side };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Convolution {
    uint32_t width;
    uint32_t height;
    int32_t origin_x MEANING("Column of the first tap from the pixel it lights");
    int32_t origin_y MEANING("Row of the first tap from the pixel it lights");
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
} Convolution;

typedef struct Convolution_edges {
    Convolution window;
    Edge_response_parameters response;
    uint32_t count MEANING("Filters, whose taps together stay within the limit of one convolution");
} Convolution_edges;

typedef struct Fourier_tiles {
    uint32_t first MEANING(
        "First tile of the pass, counted along the rows of the picture. Each transform holds two tiles, one as its real and one as its imaginary part, so the spread has to be real light");
    uint32_t support PARAMETER("px", 0, fourier_tile_side / 2 - 1, "Reach of the spread from its middle");
    float threshold MEANING("Light at which a highlight starts to spread");
    float intensity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the highlights that spreads");
} Fourier_tiles;

typedef struct Spectral_gain {
    int32_t width MEANING("Columns of the picture whose half spectrum this is");
    float exponent MEANING("Power of frequency by which energy falls");
    float knee MEANING("Cycles per pixel below which energy stays level");
    float coverage;
} Spectral_gain;

typedef struct Adaptive_sharpen_parameters {
    packed_float3 luminance;
    float amount;
    float radius MEANING("Pixels to the neighbors compared");
    float onset MEANING("Contrast at which the gain starts to fall");
    float ceiling MEANING("Contrast that stays as it is");
} Adaptive_sharpen_parameters;

static_assert(sizeof(Convolution) == 24U && alignof(Convolution) == 4U);
static_assert(sizeof(Convolution_edges) == 36U && alignof(Convolution_edges) == 4U);
static_assert(sizeof(Fourier_tiles) == 16U && sizeof(Spectral_gain) == 16U && alignof(Spectral_gain) == 4U);
static_assert(sizeof(Adaptive_sharpen_parameters) == 28U && alignof(Adaptive_sharpen_parameters) == 4U);
static_assert(__builtin_offsetof(Convolution, origin_x) == 8U && __builtin_offsetof(Convolution, across) == 16U);
static_assert(__builtin_offsetof(Convolution_edges, response) == 24U && __builtin_offsetof(Convolution_edges, count) == 32U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Read>
[[gnu::always_inline]] static inline auto adaptively_sharpened(const float4 center, const Adaptive_sharpen_parameters settings, const Read read) -> float4 {
    struct Ring {
        float3 low;
        float3 high;
        float3 detail;
    };

    const auto sharpened = [&] {
        constexpr float2 isotropic(0.2F, 0.05F);
        const float3 rgb = unpremultiply(center).rgb;
        const auto straight = [&](const float2 offset) __attribute__((always_inline)) {
            const float4 tap = read(offset);
            return metal::mix(rgb, unpremultiply(tap).rgb, metal::saturate(tap.a / center.a));
        };
        const auto ring = [&](const float2 first) {
            const metal::float4x3 taps(straight(first), straight(-first), straight(float2(-first.y, first.x)), straight(float2(first.y, -first.x)));
            const float3 low = metal::min(metal::min(taps[0], taps[1]), metal::min(taps[2], taps[3]));
            const float3 high = metal::max(metal::max(taps[0], taps[1]), metal::max(taps[2], taps[3]));
            return Ring{metal::min(rgb, low), metal::max(rgb, high), 4.0F * rgb - taps * float4(1.0F)};
        };
        const Ring cross = ring(float2(settings.radius, 0.0F));
        const Ring corners = ring(float2(settings.radius));
        const float3 low = 0.5F * (cross.low + metal::min(cross.low, corners.low));
        const float3 high = 0.5F * (cross.high + metal::max(cross.high, corners.high));
        const float3 weights = float3(settings.luminance);
        const float contrast = metal::dot(high - low, weights) / metal::max(1.0F, metal::abs(metal::dot(rgb, weights)));
        const float gain = settings.amount * (settings.ceiling > settings.onset ? 1.0F - metal::smoothstep(settings.onset, settings.ceiling, contrast) : float(contrast <= settings.onset));
        return float4(center.a * metal::clamp(rgb + gain * (isotropic.x * cross.detail + isotropic.y * corners.detail), low, high), center.a);
    };
    return center.a > 0.0F && settings.amount != 0.0F && settings.radius > 0.0F ? sharpened() : center;
}
#endif
