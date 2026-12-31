#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "grading.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_match_bins = 256U, imaging_match_regions = 8U, imaging_match_references = 16U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) imaging_color_match {
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the whole match applied");
    float tone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light and contrast taken from the reference");
    float color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of cast and palette taken from the reference");
    float limit PARAMETER(parameter_unit_one, 1e-3F, 4.0F, "Greatest change of any color as an Oklab distance, approached smoothly") USUAL(0.05F, 0.5F);
    float neutral_protection PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color change kept off grays");
    float neutral_reach PARAMETER(parameter_unit_one, 1e-3F, 1.0F, "Oklab chroma at which a color stops counting as gray") USUAL(0.01F, 0.1F);
    packed_float3 protected_color PARAMETER(parameter_unit_one, -0.5F, 1.0F, "Oklab color to leave alone, such as skin") LANES("lightness", "a", "b");
    float protected_reach PARAMETER(parameter_unit_one, 1e-3F, 1.0F, "Oklab distance over which that color is left alone") USUAL(0.02F, 0.3F);
    float protection PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the change kept off that color");
} imaging_color_match;

typedef struct SUBJECT(color) imaging_match_fit {
    uint32_t rounds PARAMETER(parameter_unit_one, 1U, 256U, "Directions of color matched in turn") USUAL(8U, 32U);
    uint32_t side PARAMETER(parameter_unit_one, 2U, 128U, "Entries along a side of the table of changes") USUAL(17U, 33U);
    uint32_t smoothing PARAMETER(parameter_unit_one, 0U, 64U, "Times the table is smoothed, which keeps neighboring colors together") USUAL(0U, 4U);
    uint32_t seed SEED("Set of directions and sample places");
    float adaptation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the difference closed along each direction") USUAL(0.5F, 1.0F);
    float span PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Oklab distance from gray the two pictures are compared over") USUAL(1.0F, 2.0F);
    float clipping PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light at which a channel stops recording. Clipped pixels are left out, as their color is unknown") USUAL(0.9F, 16.0F);
    float peak PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Light the table reaches. A brighter color changes as the brightest there does") USUAL(1.0F, 16.0F);
} imaging_match_fit;

typedef struct imaging_match_round {
    imaging_match_fit fit;
    uint32_t round MEANING("Directions matched so far");
} imaging_match_round;

typedef struct imaging_match_pass {
    uint32_t regions MEANING("Regions, whose rows follow this record");
    float peak;
} imaging_match_pass;

typedef struct imaging_match_row {
    imaging_color_match change;
    uint32_t first_anchor;
    uint32_t anchors;
} imaging_match_row;

static_assert(sizeof(imaging_color_match) == 44U && alignof(imaging_color_match) == 4U);
static_assert(sizeof(imaging_match_fit) == 32U && sizeof(imaging_match_round) == 36U && sizeof(imaging_match_pass) == 8U);
static_assert(sizeof(imaging_match_row) == 52U && alignof(imaging_match_row) == 4U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(open))) imaging_match_role : uint32_t {
    imaging_match_role_scene MEANING("Picture to change, in linear light with Rec.709 primaries, premultiplied by its coverage") = 0U,
    imaging_match_role_picture MEANING("The finished picture") = 1U,
    imaging_match_role_kept MEANING("Share of each pixel, in red, that keeps its own color") = 2U,
    imaging_match_role_mattes MEANING("First of the mattes, one for each region: its share of each pixel, in red. A region without one takes what the others leave") = 3U,
    imaging_match_role_changes
        MEANING("First of the tables, one for each region: the change of each color in Oklab. Taken from one frame and given to the rest of a shot, it keeps the match from drifting") =
            imaging_match_role_mattes
        + imaging_match_regions,
    imaging_match_role_references MEANING("First of the reference pictures, in light as the scene") = imaging_match_role_changes + imaging_match_regions,
    imaging_match_role_reference_mattes MEANING("First of the mattes of the reference pictures: the share of each pixel that counts, in red") = imaging_match_role_references + imaging_match_references
} imaging_match_role;

typedef struct imaging_match_region {
    imaging_color_match change MEANING("How far the region follows its references");
    uint32_t references MEANING("Reference pictures of the region, which take turns. They come after those of the regions before");
    uint32_t anchors MEANING("Colors of the region that have to arrive, such as a gray card seen in both pictures. They come after those of the regions before");
} imaging_match_region;

typedef struct imaging_match {
    imaging_match_fit fit;
    const imaging_match_region* _Nullable regions;
    size_t region_count;
    const imaging_color_move* _Nullable anchors
        MEANING("Oklab color in the picture, the color it is in the reference, and how far around it the rest follows. An infinite reach carries the whole region. No protection holds an anchor back");
    size_t anchor_count;
} imaging_match;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Gives each region of a picture the colors of its own references, in one pass over the picture") size_t imaging_match_plan(
    const imaging_match* match, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif
