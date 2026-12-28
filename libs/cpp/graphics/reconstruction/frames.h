#pragma once

#include <stdint.h>

#include "graphics/scheduling/status.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "history.h"
#include "motion.h"
#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SCALING]

typedef enum reconstruction_color_mode : uint32_t { reconstruction_color_mode_perceptual, reconstruction_color_mode_linear, reconstruction_color_mode_hdr } reconstruction_color_mode;

typedef enum reconstruction_commands : uint32_t { reconstruction_commands_metal3, reconstruction_commands_metal4 } reconstruction_commands;

typedef struct reconstruction_guides {
    METAL_OBJECT(MTLTexture) diffuse_albedo;
    METAL_OBJECT(MTLTexture) specular_albedo;
    METAL_OBJECT(MTLTexture) normal MEANING("Unit normal in world space");
    METAL_OBJECT(MTLTexture) roughness;
    METAL_OBJECT(MTLTexture) _Nullable hit_distance MEANING("Meters from the surface to what its reflection shows");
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
    METAL_OBJECT(MTLTexture) color MEANING("Picture to enlarge. For an interval it is the later of the two, at the size of the output");
    METAL_OBJECT(MTLTexture) output;
    METAL_OBJECT(MTLTexture) _Nullable motion MEANING("Each pixel's way to its place in the previous frame, as frame_motion writes it. Without it the picture is enlarged on its own");
    METAL_OBJECT(MTLTexture) _Nullable depth MEANING("Depth as the projection below gives it, required with motion");
    METAL_OBJECT(MTLTexture) _Nullable exposure MEANING("One R16Float texel that color is multiplied by, null to measure the exposure of each frame");
    METAL_OBJECT(MTLTexture) _Nullable reactive MEANING("Share of its history each pixel gives up, 1 where no vector follows what it shows");
    const reconstruction_guides* _Nullable guides MEANING("Removes noise while it enlarges");
    const reconstruction_interval* _Nullable interval MEANING("Makes the picture between this one and the previous in place of enlarging");
    METAL_OBJECT(MTLFence) _Nullable fence MEANING("Waited for before the frame's textures are touched and updated after, for textures Metal does not track");
    metal_packed_float4x4 world_to_view MEANING("Read with guides and with an interval");
    metal_packed_float4x4 view_to_clip MEANING("Read with guides and with an interval, which takes the near and far distances and the field of view from it");
    packed_float2 jitter MEANING("Color pixels, right and down, each sample was moved from the middle of its pixel, as reconstruction_jitter gives them");
    packed_float2 motion_scale MEANING("Color pixels, right and down, for a unit of motion");
    metal_grid_origin content_origin MEANING("First pixel the renderer filled in color, depth, motion and the reactive share");
    metal_grid_origin content_size MEANING("Pixels it filled, 0 for all. Without noise guides a renderer may change it from frame to frame and keep its history");
    float pre_exposure MEANING("Factor color was already multiplied by");
    reconstruction_color_mode color_mode MEANING("How a picture without motion is encoded");
    uint32_t depth_reversed MEANING("1 where depth falls with distance");
    uint32_t motion_jittered MEANING("1 where motion also holds the change of jitter");
    uint32_t reset MEANING("1 for a frame whose history shows something else, as after a cut or a frame that failed");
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
    reconstruction_effect_support light_filter;
} reconstruction_support;

// --- [LIGHT]

typedef struct reconstruction_light_layer {
    METAL_OBJECT(MTLTexture) _Nullable light;
    METAL_OBJECT(MTLTexture) _Nullable albedo MEANING("Divided out before the filter and multiplied back, so its edges stay");
} reconstruction_light_layer;

typedef struct reconstruction_light {
    reconstruction_light_layer diffuse;
    reconstruction_light_layer specular MEANING("Filtered on its own beside the diffuse layer. No light leaves it out");
    METAL_OBJECT(MTLTexture) depth MEANING("Meters to the surface");
    METAL_OBJECT(MTLTexture) normal MEANING("Unit normal in world space");
    METAL_OBJECT(MTLTexture) _Nullable motion MEANING("Pixels to the previous place, null for a still view");
    METAL_OBJECT(MTLTexture) output;
    float input_scale MEANING("Factor that brings the light near 1. It may follow the exposure from frame to frame");
    float depth_tolerance PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance within which two surfaces share light");
    float normal_exponent PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How fast light stops being shared as surfaces turn");
    float luminance_tolerance PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Deviations of brightness within which pixels share light");
    float renewal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the newest frame, 0 to average every frame alike");
    uint32_t rounds PARAMETER(parameter_unit_one, 2.0F, 16.0F, "Passes of the filter, each reaching twice as far");
    uint32_t reset MEANING("1 for a frame whose history shows something else");
} reconstruction_light;

static_assert(sizeof(reconstruction_guides) == 56U && sizeof(reconstruction_interval) == 32U && sizeof(reconstruction_light_layer) == 16U);
static_assert(sizeof(reconstruction_frame) == 256U && alignof(reconstruction_frame) == 8U);
static_assert(sizeof(reconstruction_light) == 96U && alignof(reconstruction_light) == 8U);

// --- [INTERFACE]

typedef struct reconstruction_scaler reconstruction_scaler;

typedef struct reconstruction_light_filter reconstruction_light_filter;

// --- [OPERATIONS] ----------------------------------------------------------------------

#define RECONSTRUCTION_FRAME_OPERATIONS(OPERATION) \
    OPERATION(support_read, reconstruction_support, (METAL_OBJECT(MTLDevice) device)) \
    OPERATION(jitter, \
        packed_float2, \
        (uint32_t frame, \
            metal_grid_origin color MEANING("Pixels the renderer fills"), \
            metal_grid_origin output MEANING("Pixels of the output. The more it enlarges, the longer the sequence runs before it repeats"))) \
    OPERATION(scaler_create, scheduling_status, (METAL_OBJECT(MTLDevice) device, reconstruction_scaler* _Nullable* _Nonnull scaler, void* _Nullable* _Nullable error)) \
    OPERATION(scaler_prepare, \
        scheduling_status, \
        (reconstruction_scaler * scaler, \
            const reconstruction_frame* frame MEANING("Only sizes, formats and the parts present are read"), \
            reconstruction_commands commands, \
            void* _Nullable* _Nullable error)) \
    OPERATION(scaler_encode, \
        scheduling_status, \
        (reconstruction_scaler * scaler, \
            const reconstruction_frame* frame, \
            METAL_OBJECT(NSObject) commands MEANING("MTLCommandBuffer or MTL4CommandBuffer open for encoding. The call neither commits nor waits"), \
            void* _Nullable* _Nullable resources MEANING("Receives a retained object that holds all the frame reads and writes, to keep until its commands complete"), \
            void* _Nullable* _Nullable error)) \
    OPERATION(scaler_destroy, void, (reconstruction_scaler* _Nullable scaler)) \
    OPERATION(light_filter_create, scheduling_status, (METAL_OBJECT(MTLDevice) device, reconstruction_light_filter* _Nullable* _Nonnull filter, void* _Nullable* _Nullable error)) \
    OPERATION(light_filter_encode, \
        scheduling_status, \
        (reconstruction_light_filter * filter, const reconstruction_light* light, METAL_OBJECT(MTLCommandBuffer) commands, void* _Nullable* _Nullable resources, void* _Nullable* _Nullable error)) \
    OPERATION(light_filter_destroy, void, (reconstruction_light_filter* _Nullable filter))

RECONSTRUCTION_FRAME_OPERATIONS(RECONSTRUCTION_DECLARATION)

#undef RECONSTRUCTION_DECLARATION

#define RECONSTRUCTION_OPERATIONS(OPERATION) \
    RECONSTRUCTION_HISTORY_OPERATIONS(OPERATION) \
    RECONSTRUCTION_FRAME_OPERATIONS(OPERATION)

#define RECONSTRUCTION_MEMBER(name, result, parameters) result(*_Nonnull name) parameters;

typedef struct reconstruction_interface {
    RECONSTRUCTION_OPERATIONS(RECONSTRUCTION_MEMBER)
} reconstruction_interface;

#undef RECONSTRUCTION_MEMBER

[[gnu::nothrow]] const reconstruction_interface* _Nullable reconstruction_interface_resolve(uint64_t expected_digest);

typedef __typeof__(&reconstruction_interface_resolve) reconstruction_interface_resolver;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
