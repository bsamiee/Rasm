#pragma once

#include <stdint.h>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"

#include "history.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SCALING]

typedef struct reconstruction_size {
    uint32_t width;
    uint32_t height;
} reconstruction_size;

typedef enum __attribute__((enum_extensibility(closed))) reconstruction_color_mode : uint32_t {
    reconstruction_color_mode_perceptual,
    reconstruction_color_mode_linear,
    reconstruction_color_mode_hdr
} reconstruction_color_mode;

typedef enum __attribute__((enum_extensibility(closed))) reconstruction_commands : uint32_t { reconstruction_commands_metal3, reconstruction_commands_metal4 } reconstruction_commands;

typedef struct reconstruction_guides {
    METAL_OBJECT(MTLTexture) diffuse_albedo;
    METAL_OBJECT(MTLTexture) specular_albedo;
    METAL_OBJECT(MTLTexture) normal MEANING("Unit normal in world space");
    METAL_OBJECT(MTLTexture) roughness;
    METAL_OBJECT(MTLTexture) _Nullable reflections MEANING("Meters along the ray from the surface to the image mirrored there");
    METAL_OBJECT(MTLTexture) _Nullable strength MEANING("1 where the picture is to stay as it is");
    METAL_OBJECT(MTLTexture) _Nullable overlay MEANING("Transparent things over the scene, linear color with their coverage in alpha");
} reconstruction_guides;

typedef struct reconstruction_interval {
    METAL_OBJECT(MTLTexture) _Nullable previous MEANING("The picture before this one, null to let the scaler keep it");
    METAL_OBJECT(MTLTexture) _Nullable overlay MEANING("Interface to lay over the new picture");
    METAL_OBJECT(MTLTexture) _Nullable distortion MEANING("Where a lens moves each pixel of the output");
    float seconds PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time between the two pictures");
    uint32_t overlay_composited MEANING("1 where the overlay already holds the picture beneath it");
} reconstruction_interval;

typedef struct reconstruction_frame {
    METAL_OBJECT(MTLTexture)
    color MEANING("Picture to enlarge. For an interval it is the later of the two, at the size of the output. This and every texture below may have any storage and usage. Those MetalFX cannot use in "
                  "place are copied, which readable inputs and a private, writable output avoid");
    METAL_OBJECT(MTLTexture) output MEANING("Written whole. The texture of a layer needs framebufferOnly off");
    METAL_OBJECT(MTLTexture) _Nullable motion MEANING("Each pixel's way to its place in the previous frame. Without it the picture is enlarged on its own");
    METAL_OBJECT(MTLTexture) _Nullable depth MEANING("Depth as the view stores it, required with motion");
    METAL_OBJECT(MTLTexture) _Nullable exposure MEANING("One R16Float texel that color is multiplied by, null to measure the exposure of each frame that is not exposed yet");
    METAL_OBJECT(MTLTexture) _Nullable reactive MEANING("Share of its history each pixel gives up, 1 where no vector follows what it shows");
    const reconstruction_guides* _Nullable guides MEANING("Removes noise while it enlarges");
    const reconstruction_interval* _Nullable interval MEANING("Makes the picture between this one and the previous in place of enlarging. It is encoded after the picture it leads to, and starts "
                                                              "again where a picture passed without one or the view itself did");
    METAL_OBJECT(MTLFence) _Nullable fence MEANING("Waited for before the frame's textures are touched and updated after, for textures Metal does not track");
    shading_camera_view view
        MEANING("How depth is stored and how many pixels of color the picture is moved in this frame, both read with motion. Guides and an interval read the camera too, whose lens has to be one a "
                "matrix states. shading_camera_view_of makes a view of two matrices");
    shading_motion_field vectors MEANING("How motion is stored, all 0 for what frame_motion writes. Vectors stand on this frame, lead to the previous one and run along the sides of the picture");
    reconstruction_region content MEANING("Pixels the renderer filled in color, depth, motion and the reactive share, all 0 for the whole. Without noise guides its size may change from frame to "
                                          "frame and the history stays, as long as it has the shape of the output");
    float pre_exposure MEANING("Factor color was already multiplied by, 0 for none");
    reconstruction_color_mode color_mode MEANING("How a picture without motion is encoded");
    uint32_t motion_jittered MEANING("1 where motion also holds the change of jitter");
    uint32_t reset MEANING("1 for a frame whose history shows something else, as after a cut or a frame that failed. A new size, format or order of depth starts again by itself");
    uint32_t exposed MEANING("1 where color already stands at its exposure, so none is measured");
} reconstruction_frame;

typedef struct reconstruction_effect_support {
    uint32_t metal3;
    uint32_t metal4;
    float least_enlargement;
    float most_enlargement MEANING("Infinite where MetalFX states no limit");
} reconstruction_effect_support;

typedef struct reconstruction_support {
    reconstruction_effect_support enlargement;
    reconstruction_effect_support temporal_enlargement;
    reconstruction_effect_support denoised_enlargement;
    reconstruction_effect_support interpolation;
} reconstruction_support;

static_assert(sizeof(reconstruction_guides) == 56U && sizeof(reconstruction_interval) == 32U);
static_assert(sizeof(reconstruction_frame) == 304U && alignof(reconstruction_frame) == 8U);

// --- [SCALER]

typedef struct REFERENCE SENDABLE reconstruction_scaler reconstruction_scaler;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCALING]

[[gnu::nothrow]] reconstruction_support reconstruction_support_read(METAL_OBJECT(MTLDevice) device);

[[gnu::nothrow]] MEANING("Pixels to render for an output, rounded up so that no side is enlarged past what the device allows for a moving view, with noise guides or without") reconstruction_size
reconstruction_render_size(METAL_OBJECT(MTLDevice) device, reconstruction_size output, float enlargement MEANING("Side of the output over that of the picture, 3 to render a third"));

[[gnu::nothrow]] MEANING("Pixels to move the picture right and down in one frame of a view, at most half of one either way. Frames in a row spread evenly over the pixel and none repeats another, so "
                         "however much a view is enlarged, at rest it goes on filling its pixels") packed_float2
reconstruction_jitter(uint32_t frame);

// --- [SCALER]

[[gnu::nothrow]] MEANING("Opens one stream of frames. It keeps the history of enlarging beside that of the pictures in between, and one thread at a time encodes them, in the order their commands are "
                         "committed to one queue. Pictures without motion keep no history, so one stream enlarges them between many sizes in turn") scheduling_status
reconstruction_scaler_create(METAL_OBJECT(MTLDevice) device, reconstruction_scaler* _Nullable* _Nonnull scaler, void* _Nullable* _Nullable error);

[[gnu::nothrow]]
MEANING("Builds what a frame like this needs and waits for its shaders, on any thread and beside the frames being encoded. A frame that finds nothing prepared does not wait, and runs "
        "slower until MetalFX has compiled them") scheduling_status
reconstruction_scaler_prepare(
    reconstruction_scaler* scaler, const reconstruction_frame* frame MEANING("Only sizes, formats and the parts present are read"), reconstruction_commands commands, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Checks the whole frame before it records any of it. A refused field leaves commands and history as they were and is named under SCHEDULING_ERROR_CONTROL_KEY. "
                         "Discard the command buffer after a failure during encoding") scheduling_status
reconstruction_scaler_encode(reconstruction_scaler* scaler,
    const reconstruction_frame* frame,
    METAL_OBJECT(NSObject) commands MEANING("MTLCommandBuffer or MTL4CommandBuffer open for encoding. The call neither commits nor waits"),
    void* _Nullable* _Nullable resources MEANING("On success receives one retained object to release after the commands have ended. Metal 3 also keeps it, so the pointer may be null"),
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] void reconstruction_scaler_destroy(reconstruction_scaler* _Nullable scaler);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
