#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { frame_motion_constant_objects };

PRESET motion_field frame_motion_field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .moment = 0.0F, .confident = 1U, .fit = picture_fit_stretched};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Object_motion {
    metal_packed_float4x4 previous_from_current MEANING("Where a point of the object stood in the previous frame, in world space");
    uint32_t first MEANING("First number it covers. Rows stand in the order of this number and none covers one of another");
    uint32_t count MEANING("Numbers from there on that move with it, as the parts of one object");
    float reactivity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its history to give up, 1 where no vector follows what the object shows");
} Object_motion;

typedef struct Frame_motion {
    metal_depth_view current;
    metal_camera_parameters previous MEANING("Camera of the frame before. Its lens may state another size, as after a resize");
    uint32_t objects MEANING("Rows bound, one for each thing that moves. A number none covers moves with the camera alone");
} Frame_motion;

static_assert(sizeof(Object_motion) == 76U && alignof(Object_motion) == 4U);
static_assert(sizeof(Frame_motion) == 332U && alignof(Frame_motion) == 4U);
