#pragma once

#include "accumulation.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"

#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum history_role : uint32_t {
    history_role_light MEANING("Linear light of this frame, as noisy as it was drawn"),
    history_role_depth MEANING("Depth of each pixel as its coding reads it, a depth buffer or a picture of meters"),
    history_role_motion MEANING("Motion as its field describes it, none for a still view"),
    history_role_normal MEANING("Unit normal in world space, none to tell surfaces apart by distance alone"),
    history_role_mean MEANING("Light gathered over the frames, the finished picture where no round follows"),
    history_role_state MEANING("Samples, drift and deviation of the mean"),
    history_role_surface MEANING("Distance and packed normal of what each pixel shows"),
    history_role_picture MEANING("Mean in which a short history took light from its own surface")
} history_role;

typedef struct History_filter {
    metal_accumulation accumulation MEANING("Settings the history was gathered with. Its certainty tells noise from a difference in light");
    float settled MEANING("Samples after which a pixel keeps its own light") USUAL(8.0F, 64.0F);
    uint32_t stride MEANING("Texels between the pixel and its neighbors, doubled for each pass");
} History_filter;

typedef struct History_parameters {
    metal_accumulation accumulation;
    metal_depth_coding depth;
    motion_field motion MEANING("How the motion picture is stored. Vectors that lead back end at the previous frame, and a velocity is followed over the interval");
} History_parameters;

typedef struct Frame_history {
    History_parameters gathering;
    float settled MEANING("Samples after which a pixel keeps its own light") USUAL(8.0F, 64.0F);
    uint32_t rounds MEANING("Passes of the filter, each reaching twice as far, 0 for the mean alone");
} Frame_history;

typedef struct Froxel_history {
    metal_accumulation accumulation;
    metal_camera_parameters current;
    metal_camera_parameters previous;
    float reach MEANING("Meters from the eye to the end of the last slice");
    float growth MEANING("Exponent of distance over slices. 1 keeps them even");
    float previous_reach MEANING("Meters from the previous eye to the end of its last slice");
    float previous_growth MEANING("Exponent of distance over the previous slices");
} Froxel_history;

static_assert(sizeof(History_filter) == 40U && alignof(History_filter) == 4U);
static_assert(sizeof(History_parameters) == 80U && alignof(History_parameters) == 4U);
static_assert(sizeof(Frame_history) == 88U && alignof(Frame_history) == 4U);
static_assert(sizeof(Froxel_history) == 352U && alignof(Froxel_history) == 4U);

#ifndef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

#define RECONSTRUCTION_HISTORY_OPERATIONS(OPERATION) \
    OPERATION(history_plan, size_t, (const Frame_history* _Nonnull history, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal))

#define RECONSTRUCTION_DECLARATION(name, result, parameters) [[gnu::nothrow]] result reconstruction_##name parameters;

RECONSTRUCTION_HISTORY_OPERATIONS(RECONSTRUCTION_DECLARATION)

#ifdef __cplusplus
}
#endif
#endif
