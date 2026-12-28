#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { stipple_sum_words = 6U, imaging_stipple_levels = 15U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) Stippling {
    packed_float4 ink;
    packed_float4 paper;
    packed_float3 luminance;
    float least_radius PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Radius of a dot on white");
    float greatest_radius PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Radius of a dot on black");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its cell in which a dot starts away from the middle");
    float relaxation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way each round moves a dot to the center of its darkness");
    float power PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Exponent on darkness. Above 1 gathers dots in the shadows");
    float faint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the greatest dot under which dots fade out");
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

typedef struct SUBJECT(pattern) imaging_stipple {
    packed_float3 ink COLOR("Linear color of a dot");
    float inking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of a dot");
    packed_float3 paper COLOR("Linear color between dots");
    float covering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of that paper, 0 for one ink of several");
    packed_float3 luminance SUPPLIED("Share of red, green and blue in the light a dot stands against, one of them alone for a plate of one ink");
    uint32_t dots PARAMETER(parameter_unit_one, 1.0F, 16777216.0F, "Dots that share the darkness of the picture") USUAL(1000.0F, 200000.0F);
    uint32_t rounds PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Times every dot moves to the middle of the darkness nearest to it. In a frame that goes on from the last one they move once")
        USUAL(4.0F, 24.0F);
    float least_radius PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Radius no dot is smaller than") USUAL(0.0F, 0.001F);
    float greatest_radius PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Radius of a dot on black, which no dot passes") USUAL(5.0e-4F, 0.01F);
    float carrying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which the area of a dot is the darkness it stands for, which keeps a flat tone flat. 0 sizes it by the tone under its middle");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which dots start at random and not evenly over the darkness");
    float relaxation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of the way each round moves a dot, over 1 to go past the middle and settle in fewer rounds") USUAL(0.5F, 1.6F);
    float power PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Exponent on darkness. Above 1 gathers dots in the shadows") USUAL(0.5F, 3.0F);
    float faint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness under which dots fade out") USUAL(0.0F, 0.1F);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Length of a dot over its width, along the form") USUAL(1.0F, 4.0F);
    float uniformity PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Distance over which the direction of form is averaged") USUAL(0.001F, 0.02F);
    uint32_t seed SEED("Draw of the places dots start from");
} imaging_stipple;

typedef struct imaging_stipple_cells {
    uint32_t width MEANING("Pixels of the picture across");
    uint32_t height;
    uint32_t columns MEANING("Texels across the picture that holds a dot in each");
    uint32_t rows;

#ifdef __METAL_VERSION__
    auto image() const -> uint2 { return uint2(width, height); }

    auto pixel(const uint2 at) const -> uint { return at.x + width * at.y; }

    auto dot(const uint2 cell) const -> uint { return cell.x + columns * cell.y; }

    auto cell(const uint dot) const -> uint2 { return uint2(dot % columns, dot / columns); }

    auto claim(const uint dot) const -> uint { return columns * rows - dot; }
#endif
} imaging_stipple_cells;

typedef struct imaging_stipple_sums {
    uint32_t words MEANING("Darkness times column, darkness times row, and darkness, as 64 bits each")[3][2];
} imaging_stipple_sums;

typedef enum __attribute__((enum_extensibility(closed))) imaging_stipple_role : uint32_t {
    imaging_stipple_role_finished,
    imaging_stipple_role_picture,
    imaging_stipple_role_sites MEANING("A texel for each dot: its place in pixels from the top left, below 0 where there is none, and the pixels of full darkness it stood for before its last move"),
    imaging_stipple_role_start MEANING("Sites to begin from in place of those of the last frame"),
    imaging_stipple_role_form MEANING("Direction of form as a structure tensor, for dots drawn out along another form than that of the picture"),
    imaging_stipple_role_stamp MEANING("Shape of a dot in red over its square, drawn to the right")
} imaging_stipple_role;

static_assert(sizeof(imaging_stipple) == 92U && alignof(imaging_stipple) == 4U);
static_assert(sizeof(imaging_stipple_cells) == 16U && alignof(imaging_stipple_cells) == 4U && sizeof(imaging_stipple_sums) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_stipple_plan(
    const imaging_stipple* _Nonnull stipple, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
