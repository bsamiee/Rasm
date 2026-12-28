#pragma once

#include "graphics/imaging/color/grading.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { sort_row_texels = 1U << 12U, radix_digits = 1U << 8U, radix_threads = 1U << 8U, radix_block = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Sort_metric : uint32_t { sort_metric_hue, sort_metric_saturation, sort_metric_luma } Sort_metric;

typedef enum Span_place : uint32_t { span_place_outside, span_place_member, span_place_start } Span_place;

typedef struct Spans_parameters {
    Sort_metric metric;
    Grading_style_parameters style;
    packed_float3 luminance;
    float low;
    float high;
    uint32_t descending;
    float jitter;
    metal_seed_parameters seed;
} Spans_parameters;

typedef struct Radix_pass {
    uint32_t count MEANING("Pairs of a key and a value to sort");
    uint32_t shift MEANING("Lowest bit of the digit this pass sorts by: 0, 8, 16, then 24");
    uint32_t descending;
} Radix_pass;

static_assert(sizeof(Spans_parameters) == 128U && alignof(Spans_parameters) == 4U);
static_assert(sizeof(Radix_pass) == 12U && alignof(Radix_pass) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto ordered_float(const float value) -> uint {
    constexpr uint sign = uint(1) << (sizeof(uint) * CHAR_BIT - 1U);
    const uint bits = as_type<uint>(value);
    return (bits & sign) != 0U ? 0U - bits : bits | sign;
}

static inline auto span_key(const float metric, const float low, const float high, const bool descending) -> float4 {
    const bool wrapped = low > high;
    const bool2 within(metric >= low, metric <= high);
    const bool member = wrapped ? metal::any(within) : metal::all(within);
    return metal::isfinite(metric) ? float4(descending ? -metric : metric, float(member ? span_place_member : span_place_outside), float(wrapped && within.x == descending), 0.0F) : float4(0.0F);
}

static inline auto radix_digit(const Radix_pass pass, const uint key) -> uint { return (pass.descending != 0U ? ~key : key) >> pass.shift & (radix_digits - 1U); }

static inline auto radix_blocks(const Radix_pass pass) -> uint { return (pass.count + radix_block - 1U) / radix_block; }
#endif
