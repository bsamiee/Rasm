#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { stipple_sum_words = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Stippling {
    packed_float4 ink;
    packed_float4 paper;
    packed_float3 luminance;
    float least_radius PARAMETER("px", 0.0F, INFINITY, "Radius of a dot on white");
    float greatest_radius PARAMETER("px", 0.0F, INFINITY, "Radius of a dot on black");
    float jitter PARAMETER("1", 0.0F, 1.0F, "Share of its cell in which a dot starts away from the middle");
    float relaxation PARAMETER("1", 0.0F, 1.0F, "Share of the way each round moves a dot to the center of its darkness");
    float power PARAMETER("1", 0.0F, 16.0F, "Exponent on darkness. Above 1 gathers dots in the shadows");
    float faint PARAMETER("1", 0.0F, 1.0F, "Share of the greatest dot under which dots fade out");
    uint32_t width MEANING("Pixels of the picture across");
    uint32_t height MEANING("Pixels of the picture down");
    uint32_t columns MEANING("Texels of the seeds texture across");
    uint32_t rows MEANING("Texels of the seeds texture down");
    uint32_t dots MEANING("Dots drawn, at most a seed texel each");
    uint32_t seed;

#ifdef __METAL_VERSION__
    auto image() const -> uint2 { return uint2(width, height); }

    auto pixel(const uint2 at) const -> uint { return at.x + width * at.y; }

    auto dot(const uint2 cell) const -> uint { return cell.x + columns * cell.y; }

    auto cell(const uint dot) const -> uint2 { return uint2(dot % columns, dot / columns); }

    auto claim(const uint dot) const -> uint { return columns * rows - dot; }

    auto sums(const uint dot) const -> uint { return width * height + stipple_sum_words * dot; }
#endif
} Stippling;

static_assert(sizeof(Stippling) == 92U && alignof(Stippling) == 4U);
