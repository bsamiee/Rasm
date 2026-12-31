#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_convolution_tap_limit MEMBER(imaging_correlation, tap_limit) = 1U << 14U, imaging_convolution_tile_bytes = 1U << 14U };

enum { imaging_convolution_direct_taps = 1U << 6U, imaging_convolution_block_limit = 1U << 12U, imaging_convolution_line_samples = 1U << 9U, imaging_convolution_lane_samples = 1U << 4U };

enum {
    imaging_convolution_constant_side MEANING("Samples along a line of a tile, 256 or 512"),
    imaging_convolution_constant_joining,
    imaging_residual_constant_denoised MEANING("1 to weigh the detail against its neighbors before it is put back"),
    imaging_convolution_constant_scene MEANING("1 to transform a pair of scene tiles, 0 for a spread")
};

enum : uint32_t { imaging_deconvolution_most_taps = 255U, imaging_deconvolution_most_rounds = 16U, imaging_deconvolution_most_areas = 64U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SPREADS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_convolution_role : uint32_t {
    imaging_convolution_role_scene MEANING("Picture whose light spreads, linear and premultiplied"),
    imaging_convolution_role_spread MEANING("Where the light of one pixel lands, in red, green and blue. Each lane counts by its share of its own sum"),
    imaging_convolution_role_spectrum MEANING("Transform of the spread, for every picture it is laid on"),
    imaging_convolution_role_picture
} imaging_convolution_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_convolution_lanes : uint32_t {
    imaging_convolution_lanes_light MEANING("Light alone, never below 0. Coverage stays that of the picture"),
    imaging_convolution_lanes_all MEANING("All four, of either sign. Coverage spreads by the mean of the three lanes of the spread")
} imaging_convolution_lanes;

typedef struct SUBJECT(quality) imaging_convolution {
    uint32_t width PARAMETER(parameter_unit_pixel, 1, shading_grid_longest_side, "Columns of the spread. The pixel itself stands on column width / 2");
    uint32_t height PARAMETER(parameter_unit_pixel, 1, shading_grid_longest_side, "Rows of the spread. The pixel itself stands on row height / 2");
    shading_texture_wrap across MEANING("What lies beyond the sides of the picture");
    shading_texture_wrap down;
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which a highlight starts to spread, 0 for all of it. Counts for light alone") USUAL(0.0F, 4.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that light that leaves its pixel");
    imaging_convolution_lanes lanes;
} imaging_convolution;

typedef struct imaging_convolution_tiles {
    uint32_t hop_across MEANING("Pixels one tile adds to the picture. The rest of its samples overlap the tile before");
    uint32_t hop_down;
    uint32_t blocks_across MEANING("Blocks the spread is cut into, each as wide as a hop. One block holds all of it");
    uint32_t blocks_down;
    uint32_t partner MEANING("Tiles between the two that share one transform, as its real and its imaginary part");
    uint32_t pairs MEANING("Transforms kept for a row of tiles, which starts as many tiles before the picture as the spread reaches");
    uint32_t rows_held MEANING("Rows of tiles kept at a time, each in the place of the one that many rows before it");
    uint32_t first_row MEANING("First row of tiles this pass makes, from the first one the spread reaches");
} imaging_convolution_tiles;

typedef struct imaging_fourier_lines {
    uint32_t first MEANING("First line of the buffer, counted in lines");
    float sense MEANING("1 into frequencies, -1 back, without a scale");
} imaging_fourier_lines;

static_assert(sizeof(imaging_convolution) == 28U && alignof(imaging_convolution) == 4U);
static_assert(sizeof(imaging_convolution_tiles) == 32U && alignof(imaging_convolution_tiles) == 4U);
static_assert(sizeof(imaging_fourier_lines) == 8U && alignof(imaging_fourier_lines) == 4U);

// --- [RESTORING]

typedef enum __attribute__((enum_extensibility(closed))) imaging_deconvolution_role : uint32_t {
    imaging_deconvolution_role_picture MEANING("The blurred picture in linear light, premultiplied"),
    imaging_deconvolution_role_spread
    MEANING("Where the light of one pixel landed, in red, green and blue: the blur of a lens at that focus, or the path of a shake. Each lane counts by its share of its own sum. A blur that "
            "differs by place holds one for each area, side by side as the areas lie in the picture"),
    imaging_deconvolution_role_filter MEANING("Transform of the filter that restores, for every picture of one size with this spread"),
    imaging_deconvolution_role_spectrum MEANING("Transform of the spread, read where light was clipped"),
    imaging_deconvolution_role_strength MEANING("Share of what was lost that comes back at each place, in red, at any size. All of it where nobody supplies it"),
    imaging_deconvolution_role_restored
} imaging_deconvolution_role;

typedef struct SUBJECT(quality) imaging_restoring_filter {
    uint32_t width PARAMETER(parameter_unit_pixel, 1, imaging_deconvolution_most_taps, "Columns of a spread that is held. The pixel itself stands on column width / 2");
    uint32_t height PARAMETER(parameter_unit_pixel, 1, imaging_deconvolution_most_taps, "Rows of a spread that is held. The pixel itself stands on row height / 2");
    float noise PARAMETER(parameter_unit_one, 0.000001F, 1.0F, "Power of the noise against that of the picture. Detail the spread passed more weakly than this stays blurred") USUAL(0.001F, 0.01F);
    float smoothness PARAMETER(
        parameter_unit_one, 0.0F, __FLT_MAX__, "Times the noise counts more at one cycle for each pixel, by the square of the frequency, as pictures hold less fine detail than coarse")
        USUAL(0.0F, 60.0F);
} imaging_restoring_filter;

typedef struct SUBJECT(quality) imaging_deconvolution {
    imaging_restoring_filter filter;
    float overshoot PARAMETER(
        parameter_unit_one, 0.0F, __FLT_MAX__, "Times the range of light within the spread by which a restored pixel may pass it. 0 leaves no ringing and keeps points of light dim") USUAL(0.1F, 1.0F);
    float clipping PARAMETER(
        parameter_unit_one, 0x1p-126F, INFINITY, "Light at which a channel stopped recording, infinite where none did. From there up a pixel states only the least it may have been") USUAL(0.9F, 1.0F);
    uint32_t rounds PARAMETER(parameter_unit_one, 1, imaging_deconvolution_most_rounds, "Rounds in which clipped light is estimated from what it spread over its surroundings. 1 takes it as recorded")
        USUAL(3, 5);
    shading_texture_wrap across MEANING("What lies beyond the sides of the picture");
    shading_texture_wrap down;
    packed_float2 shake PARAMETER(parameter_unit_pixel, -254.0F, 254.0F, "Way the picture moved while it was exposed, at an even pace. It draws the spread and gives its size where nobody holds one")
        USUAL(-32.0F, 32.0F) LANES("across", "down");
    float turn PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Angle the picture turned clockwise about its middle in that time, beside the shake. The path of each place is then its own")
        USUAL(-0.02F, 0.02F);
    float corners PARAMETER(parameter_unit_pixel,
        0.0F,
        21.0F,
        "Deviation of the blur of a lens that is sharp in the middle and soft in the corners of the whole picture. It grows with the square "
        "of the distance from the middle, as a curved field of focus does") USUAL(0.0F, 4.0F);
    uint32_t columns PARAMETER(parameter_unit_one,
        0U,
        imaging_deconvolution_most_areas,
        "Areas across the whole picture that the spreads held stand for, each as wide as the others. Between "
        "their middles the blur passes from one to the next. 0 for one spread everywhere") USUAL(3, 9);
    uint32_t rows PARAMETER(parameter_unit_one, 0U, imaging_deconvolution_most_areas, "Areas down the whole picture") USUAL(3, 9);
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture where this one is a part of it, 0 where it is all of it");
} imaging_deconvolution;

typedef struct imaging_area_step {
    float residual MEANING("Share of what is still missing that this round adds");
    float momentum MEANING("Share of the round before that goes on");
} imaging_area_step;

static_assert(sizeof(imaging_restoring_filter) == 16U && alignof(imaging_restoring_filter) == 4U);
static_assert(sizeof(imaging_deconvolution) == 76U && alignof(imaging_deconvolution) == 4U);
static_assert(sizeof(imaging_area_step) == 8U && alignof(imaging_area_step) == 4U);

// --- [CORRELATION]

typedef enum __attribute__((enum_extensibility(closed))) imaging_correlation_joining : uint32_t {
    imaging_correlation_joining_sum MEANING("Sum of all filters in all four lanes, of either sign"),
    imaging_correlation_joining_strongest MEANING("Greatest size that any filter finds in red, green and blue. Coverage is 1"),
    imaging_correlation_joining_norm MEANING("Root of the sum of the squares of what they find, the same way")
} imaging_correlation_joining;

typedef struct imaging_correlation_filter {
    uint32_t width PARAMETER(parameter_unit_pixel, 1, imaging_convolution_tap_limit, "Taps along a row");
    uint32_t height PARAMETER(parameter_unit_pixel, 1, imaging_convolution_tap_limit, "Rows of taps");
    int32_t left PARAMETER(parameter_unit_pixel, -32767, 32767, "Column of the first tap from the pixel it answers for");
    int32_t top PARAMETER(parameter_unit_pixel, -32767, 32767, "Row of the first tap from the pixel it answers for");
} imaging_correlation_filter;

typedef struct imaging_correlation_window {
    imaging_correlation_filter filter MEANING("Window all the filters share. A smaller one lies in it with taps of 0 around its own");
    uint32_t count;
    float gain;
    shading_texture_wrap across;
    shading_texture_wrap down;
} imaging_correlation_window;

static_assert(sizeof(imaging_correlation_filter) == 16U && sizeof(imaging_correlation_window) == 32U && alignof(imaging_correlation_window) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) imaging_correlation_role : uint32_t { imaging_correlation_role_picture, imaging_correlation_role_answer } imaging_correlation_role;

typedef struct imaging_correlation {
    const imaging_correlation_filter* _Nonnull filters;
    size_t filter_count PARAMETER(parameter_unit_one, 1, imaging_convolution_tap_limit, "Filters in the list");
    const float* _Nonnull weights MEANING("Taps row by row, filter after filter");
    size_t weight_count;
    imaging_correlation_joining joining;
    float gain PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Factor on the answer") USUAL(0.0F, 1.0F);
    shading_texture_wrap across MEANING("What lies beyond the sides of the picture");
    shading_texture_wrap down;
} imaging_correlation;

#endif

// --- [DETAIL]

typedef enum __attribute__((enum_extensibility(closed))) imaging_detail_role : uint32_t {
    imaging_detail_role_picture MEANING("Picture that holds the detail, in linear light, premultiplied"),
    imaging_detail_role_reference MEANING("The whole picture without its detail, at any size"),
    imaging_detail_role_estimate MEANING("What became of the reference and takes the detail back, the same way"),
    imaging_detail_role_restored
} imaging_detail_role;

typedef struct SUBJECT(quality) imaging_detail {
    uint32_t denoised MEANING("1 to weigh the detail against its neighbors before it is put back");
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture where this one is a part of it, 0 where it is all of it");
} imaging_detail;

static_assert(sizeof(imaging_detail) == 20U && alignof(imaging_detail) == 4U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t imaging_convolution_plan(
    const imaging_convolution* _Nonnull convolution, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t imaging_deconvolution_plan(
    const imaging_deconvolution* _Nonnull deconvolution, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that weigh the neighbors of each pixel by the taps of filters. A lone filter whose rows are multiples of one row runs along rows, then along columns") size_t
imaging_correlation_plan(const imaging_correlation* _Nonnull correlation, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that lays what a picture holds beyond its reference over an estimate") size_t imaging_detail_plan(
    const imaging_detail* _Nonnull detail, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
