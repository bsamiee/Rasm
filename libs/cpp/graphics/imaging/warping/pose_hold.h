#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/motion.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_pose_longest = 6, imaging_pose_layers = imaging_pose_longest - 1, imaging_pose_stride = imaging_pose_longest + 1 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_pose {
    uint32_t object PARAMETER(parameter_unit_one, 0, 65535, "Number in the object picture");
    uint32_t frames PARAMETER(parameter_unit_one, 1, imaging_pose_longest, "Frames between drawings. One follows the picture every frame");
} imaging_pose;

static_assert(sizeof(imaging_pose) == 8U && alignof(imaging_pose) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) imaging_pose_role : uint32_t {
    imaging_pose_role_picture MEANING("This frame in linear light"),
    imaging_pose_role_objects MEANING("Object numbers in red, read at the nearest pixel"),
    imaging_pose_role_camera MEANING("Camera motion from this frame to the last. Omit for a fixed camera"),
    imaging_pose_role_plate MEANING("Clean background at this frame. Without it the picture gives what was behind the figure"),
    imaging_pose_role_shown MEANING("The held figures over the moving scene"),
    imaging_pose_role_kept MEANING("First of the pairs of light and labels kept by the stream, from two frames per drawing through six")
} imaging_pose_role;

typedef struct SUBJECT(motion) imaging_pose_hold {
    const imaging_pose* _Nullable poses MEANING("Objects from back to front. Unlisted objects move every frame behind the listed ones");
    uint32_t count PARAMETER(parameter_unit_one, 0, 65536, "Number of poses");
    uint32_t frame SUPPLIED("Frames from the start of this shot, zero on a cut");
    shading_motion_field camera SUPPLIED("How to read the camera motion. A zero span takes pixels back one frame");
    float interval SUPPLIED("Seconds since the previous frame for velocity fields");
} imaging_pose_hold;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Keeps the pose and silhouette of each object for whole frames while the camera and the ground continue moving") RECORD(imaging_pose_role) size_t
    imaging_pose_hold_plan(const imaging_pose_hold* _Nonnull hold, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
