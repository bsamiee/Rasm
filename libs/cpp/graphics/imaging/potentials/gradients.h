#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_poisson_cycles = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_poisson_edge : uint32_t {
    imaging_poisson_edge_closed MEANING("Nothing crosses it"),
    imaging_poisson_edge_open MEANING("The held picture stands past it"),
    imaging_poisson_edge_joined MEANING("It meets the opposite edge, as on a repeating tile of any size")
} imaging_poisson_edge;

typedef struct imaging_poisson_problem {
    packed_float4 load PARAMETER(parameter_unit_per_square_meter, -__FLT_MAX__, __FLT_MAX__, "Curvature asked of each channel everywhere. A negative one raises a dome");
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Width and height of a pixel. 1 states every length in pixels");
    float screening PARAMETER(parameter_unit_per_square_meter, 0.0F, __FLT_MAX__, "Pull toward the held picture inside the mask, one over the square of the distance over which a change fades");
    imaging_poisson_edge across MEANING("What the left and right edges do");
    imaging_poisson_edge down MEANING("What the top and bottom edges do");
    uint32_t channels PARAMETER(parameter_unit_one, 1, 4, "Channels solved, each by itself");
    uint32_t cycles PARAMETER(parameter_unit_one,
        0,
        imaging_poisson_cycles,
        "Multigrid cycles, which trade time for accuracy. 8 leave under a thousandth of the error, whatever the mask. Slopes alone start from the picture they add up to, which is exact where they "
        "belong to one surface, so 0 takes that as it is and 2 settle slopes with noise or cuts") USUAL(2.0F, 10.0F);
} imaging_poisson_problem;

typedef struct imaging_poisson_channel {
    imaging_poisson_problem problem;
    uint32_t width;
    uint32_t height;
    uint32_t channel;
} imaging_poisson_channel;

static_assert(sizeof(imaging_poisson_problem) == 44U && alignof(imaging_poisson_problem) == 4U);
static_assert(sizeof(imaging_poisson_channel) == 56U && alignof(imaging_poisson_channel) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) imaging_poisson_role : uint32_t {
    imaging_poisson_role_result MEANING("Solved channels, the rest 0 and the fourth 1"),
    imaging_poisson_role_source MEANING("Curvature asked of each channel, in 1/m2"),
    imaging_poisson_role_slopes MEANING("Slopes to the right and down to rise from, as of a normal map"),
    imaging_poisson_role_guide MEANING("Picture whose changes from pixel to pixel the result repeats"),
    imaging_poisson_role_mask MEANING("Coverage of what is solved, in its first value. The rest keeps the held picture"),
    imaging_poisson_role_held MEANING("Picture the result meets at the rim of the mask, 0 without it"),
    imaging_poisson_role_joints MEANING("How much the change from the pixel on the left counts, and from the one above, in red and green. 0 cuts two pixels apart, so parts with cuts all round each "
                                        "find a level of their own. Every change counts whole where it is absent")
} imaging_poisson_role;

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Solves the screened Poisson equation for the smoothest picture of a stated curvature: domes under a mask, height from slopes, seamless fills, tone from gradients. It has "
                         "the size the request states, "
                         "and every picture bound beside it has its pixels")
size_t imaging_poisson_plan(const imaging_poisson_problem* problem, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
