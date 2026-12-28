#pragma once

#include "accumulation.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { reconstruction_frame_motion_constant_objects };

typedef struct reconstruction_region {
    uint32_t x;
    uint32_t y;
    uint32_t width;
    uint32_t height;
} reconstruction_region;

typedef struct reconstruction_object_motion {
    packed_float4x4 previous_from_current MEANING("Where a point of the object stood in the previous frame, in world space");
    uint32_t first MEANING("First number it covers. Rows stand in the order of this number and none covers one of another");
    uint32_t count MEANING("Numbers from there on that move with it, as the parts of one object");
    float reactivity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its history to give up, 1 where no vector follows what the object shows");
} reconstruction_object_motion;

typedef struct reconstruction_frame_motion {
    shading_camera_view current;
    shading_camera_pose previous MEANING("Camera of the frame before. Its lens may state another size, as after a resize");
    uint32_t objects MEANING("Rows bound, one for each thing that moves. A number none covers moves with the camera alone");
} reconstruction_frame_motion;

typedef enum reconstruction_history_role : uint32_t {
    reconstruction_history_role_light MEANING("Linear light of this frame, as noisy as it was drawn. A pixel that holds no number was not drawn"),
    reconstruction_history_role_reflected MEANING("Part of that light mirrored by the surface shown or a pane before it. It moves with its image, so it gathers apart from the rest"),
    reconstruction_history_role_depth MEANING("Depth of each pixel as its coding reads it, a depth buffer or a picture of meters"),
    reconstruction_history_role_motion
    MEANING("Motion of the surface shown, in the form the record names where the caller supplies it. Found from depth and the two cameras otherwise, and a caller can take it alone, as a "
            "scaler reads it"),
    reconstruction_history_role_identifiers MEANING("Number of the object each pixel shows, counted from 0"),
    reconstruction_history_role_objects MEANING("Buffer of reconstruction_object_motion, one row for each thing that moves, in the order of the numbers they cover"),
    reconstruction_history_role_changes MEANING("Share of its history each pixel gives up, 1 where a material was edited or a screen shows something new. Read where motion is found here"),
    reconstruction_history_role_normal MEANING("Unit normal in world space, none to tell surfaces apart by distance alone"),
    reconstruction_history_role_diffuse_albedo
    MEANING("Share of light the surface scatters. It is divided out before light gathers and multiplied back at the end, so the grain of a material stays as sharp as it was drawn"),
    reconstruction_history_role_specular_albedo MEANING("Share of light the surface mirrors straight on, used as the one before"),
    reconstruction_history_role_roughness MEANING("Roughness of what mirrors, none for a clear mirror"),
    reconstruction_history_role_reflections MEANING("Meters along the ray from the surface shown to the image mirrored there, below 0 where a pane before it mirrors something nearer"),
    reconstruction_history_role_reactive MEANING("Share of its history each pixel gives up, found with the motion for a scaler that reads both"),
    reconstruction_history_role_mean MEANING("Light gathered over the frames, without the albedos supplied"),
    reconstruction_history_role_state MEANING("Samples, drift and deviation of the mean"),
    reconstruction_history_role_surface MEANING("Distance and packed normal of what each pixel shows"),
    reconstruction_history_role_reflected_mean,
    reconstruction_history_role_reflected_state,
    reconstruction_history_role_antialiased MEANING("The finished picture averaged over the frames, kept where antialiasing asks for it"),
    reconstruction_history_role_antialiased_state,
    reconstruction_history_role_picture MEANING("The finished picture")
} reconstruction_history_role;

typedef enum __attribute__((enum_extensibility(closed))) reconstruction_refinement_role : uint32_t {
    reconstruction_refinement_role_light MEANING("Linear light of this frame with every ray through the shifted middle of its pixel, as large as the picture or smaller. A pixel that holds no number was not drawn. "
                                  "None to show the moving picture alone"),
    reconstruction_refinement_role_moving MEANING("The same frame as a scaler or a filter cleaned it, of any size"),
    reconstruction_refinement_role_gathered MEANING("Light of the frames at rest, with its coverage and samples"),
    reconstruction_refinement_role_picture
} reconstruction_refinement_role;

typedef struct reconstruction_frame_history {
    reconstruction_accumulation accumulation;
    reconstruction_frame_motion view MEANING("Cameras of this frame and the one before, and the coding of depth. Two equal cameras with no objects are a view at rest. All 0 beside a picture of motion, which a "
                              "layer of reflections then follows as its surface does");
    shading_motion_field motion MEANING("How a supplied picture of motion is stored");
    float frames PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Most frames a mean holds. Up to 64 it is kept in 16 bits, above that in 32") USUAL(16.0F, 64.0F);
    float settled PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Samples after which a pixel keeps its own light") USUAL(8.0F, 64.0F);
    uint32_t rounds PARAMETER(parameter_unit_one, 0U, 16U, "Passes in which a pixel with a short history takes light from its own surface, each reaching twice as far") USUAL(0U, 5U);
    float antialiasing PARAMETER(
        parameter_unit_second, 0.0F, INFINITY, "Time in which the finished picture forgets half of what it showed, for a camera moved within its pixel each frame. 0 averages nothing")
        USUAL(0.0F, 0.2F);
} reconstruction_frame_history;

typedef struct reconstruction_refinement {
    reconstruction_region part MEANING("Pixels of the picture the view fills, all 0 for the whole");
    packed_float2 jitter PARAMETER(parameter_unit_pixel, -INFINITY, INFINITY, "Pixels of the light the whole picture is moved right and down in this frame");
    uint32_t frame MEANING("Frames gathered since the view, its light or its content last changed. 0 starts anew");
    float samples PARAMETER(parameter_unit_one, 1.0F, 65535.0F, "Samples each pixel of the light holds");
    float settled PARAMETER(
        parameter_unit_one, 1.0F, 65535.0F, "Samples after which a pixel shows its own light alone. Its share grows evenly up to there, so no picture on the way has more grain than the last")
        USUAL(64.0F, 1024.0F);
} reconstruction_refinement;

typedef struct reconstruction_froxel_grid {
    shading_camera_pose camera;
    float reach MEANING("Meters from the eye to the end of the last slice");
    float growth MEANING("Exponent of distance over slices. 1 keeps them even");
} reconstruction_froxel_grid;

typedef struct reconstruction_froxel_history {
    reconstruction_accumulation accumulation;
    reconstruction_froxel_grid current;
    reconstruction_froxel_grid previous;
} reconstruction_froxel_history;

static_assert(sizeof(reconstruction_object_motion) == 76U && alignof(reconstruction_object_motion) == 4U);
static_assert(sizeof(reconstruction_frame_motion) == 300U && alignof(reconstruction_frame_motion) == 4U);
static_assert(sizeof(reconstruction_frame_history) == 380U && alignof(reconstruction_frame_history) == 4U);
static_assert(__builtin_offsetof(reconstruction_frame_history, motion) == 332U && __builtin_offsetof(reconstruction_frame_history, frames) == 364U);
static_assert(sizeof(reconstruction_refinement) == 36U && alignof(reconstruction_refinement) == 4U);
static_assert(sizeof(reconstruction_froxel_grid) == 144U && alignof(reconstruction_froxel_grid) == 4U);
static_assert(sizeof(reconstruction_froxel_history) == 320U && alignof(reconstruction_froxel_history) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET shading_motion_field reconstruction_frame_motion_field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .moment = 0.0F, .confident = 1U, .fit = shading_picture_fit_stretched};

PRESET reconstruction_frame_history reconstruction_frame_history_live = {
    .accumulation = {.interval = 1.0F / 60.0F, .half_life = 0.5F, .response = 0.05F, .clip = 1.25F, .certainty = 3.0F, .separation = 0.02F, .turn = 0.436332F, .exposure = 1.0F},
    .view = {},
    .motion = reconstruction_frame_motion_field,
    .frames = 64.0F,
    .settled = 32.0F,
    .rounds = 4U,
    .antialiasing = 0.0F
};

PRESET reconstruction_frame_history reconstruction_frame_history_still = {
    .accumulation = {.interval = 1.0F / 60.0F, .half_life = INFINITY, .response = 0.05F, .clip = INFINITY, .certainty = 3.0F, .separation = 0.02F, .turn = 0.436332F, .exposure = 1.0F},
    .view = {},
    .motion = reconstruction_frame_motion_field,
    .frames = 4096.0F,
    .settled = 32.0F,
    .rounds = 4U,
    .antialiasing = 0.0F
};

#ifndef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] RECORD(reconstruction_history_role) size_t
    reconstruction_history_plan(const reconstruction_frame_history* _Nonnull history, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]]
MEANING("Leads a moving view over to a finished picture. While nothing changes, each frame adds its own light at the size of the picture, which takes the place of the cleaned one without a jump and "
        "ends at the true light") RECORD(reconstruction_refinement_role) size_t
    reconstruction_refinement_plan(
        const reconstruction_refinement* _Nonnull refinement, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
