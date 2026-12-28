#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "motion_blur.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_motion_blur_role : uint32_t {
    imaging_motion_blur_role_scene MEANING("Linear light, premultiplied"),
    imaging_motion_blur_role_motion MEANING("Picture of motion, of any size. Without one only the camera moves"),
    imaging_motion_blur_role_depth MEANING("Distance along the view to each surface, which says what hides what. Without one all lies at one distance"),
    imaging_motion_blur_role_behind MEANING("Picture this operation made of what the scene hides. The alpha of the scene is then the share of a pixel it holds"),
    imaging_motion_blur_role_exposed MEANING("Finished picture of the part of the exposure before this one, read where the light of this one starts above 0"),
    imaging_motion_blur_role_picture MEANING("The finished picture, the mean over the exposure so far")
} imaging_motion_blur_role;

typedef struct imaging_motion_blur_scene {
    imaging_motion_blur blur;
    const metal_packed_float4x4* _Nullable poses MEANING("Each takes a pixel of the finished picture to the place in the scene's picture the camera sees there at that moment, for row vectors");
} imaging_motion_blur_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POSES]

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline metal_packed_float4x4 imaging_camera_turned(const metal_projection_parameters lens, const metal_packed_quaternion turn) {
    const packed_float3 right = {1.0F - 2.0F * (turn.y * turn.y + turn.z * turn.z), 2.0F * (turn.x * turn.y + turn.z * turn.w), 2.0F * (turn.x * turn.z - turn.y * turn.w)};
    const packed_float3 up = {2.0F * (turn.x * turn.y - turn.z * turn.w), 1.0F - 2.0F * (turn.x * turn.x + turn.z * turn.z), 2.0F * (turn.y * turn.z + turn.x * turn.w)};
    const packed_float3 back = {2.0F * (turn.x * turn.z + turn.y * turn.w), 2.0F * (turn.y * turn.z - turn.x * turn.w), 1.0F - 2.0F * (turn.x * turn.x + turn.y * turn.y)};
    const packed_float2 step = {lens.size.x / (float)lens.width, lens.size.y / (float)lens.height};
    const packed_float2 corner = {lens.center.x - 0.5F * lens.size.x, lens.center.y + 0.5F * lens.size.y};
    const packed_float3 first = {corner.x * right.x + corner.y * up.x - back.x, corner.x * right.y + corner.y * up.y - back.y, corner.x * right.z + corner.y * up.z - back.z};
    const metal_packed_float4x4 pose = {
        .rows = {
            {right.x + corner.x * right.z, -(right.y + corner.y * right.z) * step.x / step.y, 0.0F, -step.x * right.z},
            {-(up.x + corner.x * up.z) * step.y / step.x, up.y + corner.y * up.z, 0.0F, step.y * up.z},
            {0.0F, 0.0F, 1.0F, 0.0F},
            {(first.x + corner.x * first.z) / step.x, -(first.y + corner.y * first.z) / step.y, 0.0F, -first.z}
        }
    };
    return pose;
}

#pragma clang diagnostic pop

// --- [PLANS]

[[gnu::nothrow]] MEANING("Passes that expose a picture while the camera and what it sees move") size_t
    imaging_motion_blur_plan(const imaging_motion_blur_scene* scene, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
