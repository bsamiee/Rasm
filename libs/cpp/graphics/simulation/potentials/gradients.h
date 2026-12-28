#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#include "graphics/simulation/library.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_potential_problem {
    packed_float4 load PARAMETER(parameter_unit_per_square_meter, -__FLT_MAX__, __FLT_MAX__, "Curvature asked of each channel everywhere. A negative one raises a dome");
    float pitch PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Side of a pixel. 1 states every length in pixels");
    float screening PARAMETER(parameter_unit_per_square_meter, 0.0F, __FLT_MAX__, "Pull toward the held picture inside the mask, one over the square of the distance over which a change fades");
    simulation_side edge MEANING("Closed lets nothing cross the border, open holds it at the held picture, periodic repeats");
    uint32_t channels PARAMETER(parameter_unit_one, 1, 4, "Channels solved, each by itself");
    uint32_t cycles PARAMETER(parameter_unit_one, 1, simulation_most_cycles, "Multigrid cycles. 8 leave under a thousandth of the error, whatever the mask") USUAL(4.0F, 10.0F);
} simulation_potential_problem;

typedef struct simulation_potential_channel {
    simulation_potential_problem problem;
    uint32_t width;
    uint32_t height;
    uint32_t channel;
} simulation_potential_channel;

static_assert(sizeof(simulation_potential_problem) == 36U && alignof(simulation_potential_problem) == 4U);
static_assert(sizeof(simulation_potential_channel) == 48U && alignof(simulation_potential_channel) == 4U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) simulation_potential_role : uint32_t {
    simulation_potential_role_result MEANING("Solved channels, the rest 0 and the fourth 1"),
    simulation_potential_role_source MEANING("Curvature asked of each channel, in 1/m2"),
    simulation_potential_role_slopes MEANING("Slopes across and down to rise from, as of a normal map"),
    simulation_potential_role_guide MEANING("Picture whose changes from pixel to pixel the result repeats"),
    simulation_potential_role_mask MEANING("Coverage of what is solved, in its first value. The rest keeps the held picture"),
    simulation_potential_role_held MEANING("Picture the result meets at the rim of the mask, 0 without it")
} simulation_potential_role;

typedef struct simulation_potential {
    simulation_potential_problem problem;
    uint32_t reserved;
    METAL_OBJECT(MTLTexture) result;
    METAL_OBJECT(MTLTexture) _Nullable source MEANING("Picture of curvature asked of each channel, in 1/m2");
    METAL_OBJECT(MTLTexture) _Nullable slopes MEANING("Picture of slopes across and down to rise from, as of a normal map");
    METAL_OBJECT(MTLTexture) _Nullable guide MEANING("Picture whose changes from pixel to pixel the result repeats");
    METAL_OBJECT(MTLTexture) _Nullable mask MEANING("Coverage of what is solved, in its first value. The rest keeps the held picture");
    METAL_OBJECT(MTLTexture) _Nullable held MEANING("Picture the result meets at the rim of the mask, 0 where it is null");
} simulation_potential;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Solves a picture of the size the request states. Every picture bound beside it has its pixels") size_t simulation_potential_plan(
    const simulation_potential_problem* problem, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Solves for the smoothest picture of a stated curvature: domes under a mask, height from slopes, seamless fills, tone from gradients") scheduling_status
simulation_potential_solve(simulation_library* library, const simulation_potential* potential, scheduling_pace pace, void* _Nullable* _Nullable error);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
