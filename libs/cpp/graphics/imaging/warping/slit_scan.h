#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_slit_scan_role : uint32_t {
    imaging_slit_scan_role_picture MEANING("The picture of this moment"),
    imaging_slit_scan_role_strips MEANING("Strips laid so far, the newest first, which the stream of the run keeps. Without a stream the scan starts with every picture"),
    imaging_slit_scan_role_shown
} imaging_slit_scan_role;

typedef struct SUBJECT(motion) imaging_slit_scan {
    packed_float2 slit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Point of the slit, as shares of the width and height of the picture. On an edge the strips come from the pixels beside it")
        LANES("across", "down");
    float direction PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Way the strips go from the slit, from the right toward the bottom. The slit lies across it") USUAL(-3.1415927F, 3.1415927F);
    float speed PARAMETER(
        parameter_unit_one, 0.0F, 100.0F, "Short sides of the picture the strips add in a second. What passes the slit this fast keeps its shape, and what passes half as fast comes out twice as wide")
        USUAL(0.01F, 1.0F);
    float band PARAMETER(parameter_unit_short_side, 0.0F, 100.0F, "How far the strips reach from the slit. Past it they go under the picture as it is") USUAL(0.2F, 2.0F);
    float opening PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of that speed by which the picture on the other side moves away, so the scan opens wider until the slit reaches the edge. 0 where it stands");
    float time SUPPLIED("Seconds since the scan began");
    float interval SUPPLIED("Seconds since the picture before");
} imaging_slit_scan;

typedef struct imaging_slit_pass {
    packed_float2 way MEANING("Unit direction of the strips");
    packed_float2 slit MEANING("Point of the slit in pixels");
    float lowest MEANING("Least place across the strips of a corner of the picture, in pixels");
    float opened MEANING("Pixels the other side has moved away");
    float band MEANING("Pixels the strips reach from the slit");
    float within MEANING("Pixels its strip is taken from before the slit, where the picture ends closer behind it than the strip is wide");
    uint32_t added MEANING("Columns this picture adds");
} imaging_slit_pass;

static_assert(sizeof(imaging_slit_scan) == 32U && alignof(imaging_slit_scan) == 4U && sizeof(imaging_slit_pass) == 36U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that lay a strip of each moment beside the last, inside a picture that goes on around them") size_t imaging_slit_scan_plan(
    const imaging_slit_scan* _Nonnull scan, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
