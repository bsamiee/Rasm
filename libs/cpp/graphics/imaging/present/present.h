#pragma once

#include "../../shading/color.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { present_most_sections = 256, present_most_samples = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Present_half_plane {
    packed_float2 start;
    packed_float2 end;
} Present_half_plane;

typedef struct Present_color {
    metal_pixel_encoding source;
    metal_pixel_encoding destination;
    float source_peak MEANING("Brightest light in the picture, 1 for reference white. Above the destination peak, highlights roll off to fit");
    float destination_peak MEANING("Headroom of the display, 1 for reference white. 0 passes light on as it is, up to white where the target stores codes");
    float levels MEANING("Largest code of the target, such as 255 or 1023, to end in dithered codes that keep the mean light, 0 for a float target");
    uint32_t frame MEANING("Frames shown so far, which moves the dither");
#ifdef __METAL_VERSION__
    auto peak() const -> float { return metal::select(destination_peak, 1.0F, destination_peak <= 0.0F && levels > 0.0F); }
#endif
} Present_color;

typedef struct Present_uniforms {
    float opacity;
    uint32_t flipped;
    uint32_t software_linear;
    uint32_t sections MEANING("Planes in the section buffer, each hiding what lies on its positive side");
    Present_half_plane half_plane;
    packed_float4 clip;
    Present_color color;
} Present_uniforms;

typedef struct Present_projected_uniforms {
    metal_packed_float4x4 world_to_clip;
    metal_camera_parameters camera;
    float sheet_depth;
    float silhouette_threshold;
    uint32_t columns;
    uint32_t rows;
    uint32_t worn;
    Present_uniforms presentation;
} Present_projected_uniforms;

typedef struct World_position_parameters {
    metal_camera_parameters camera;
    metal_packed_float4x4 axes;
} World_position_parameters;

typedef struct Depth_meters {
    float meters;
} Depth_meters;

static_assert(sizeof(Present_half_plane) == 16U && alignof(Present_half_plane) == 4U);
static_assert(sizeof(Present_uniforms) == 80U && alignof(Present_uniforms) == 4U);
static_assert(sizeof(Present_color) == 32U && alignof(Present_color) == 4U);
static_assert(sizeof(Present_projected_uniforms) == 316U && alignof(Present_projected_uniforms) == 4U);
static_assert(__builtin_offsetof(Present_projected_uniforms, presentation) == sizeof(Present_projected_uniforms) - sizeof(Present_uniforms));
static_assert(sizeof(World_position_parameters) == 216U && alignof(World_position_parameters) == 4U);
static_assert(sizeof(Depth_meters) == 4U && alignof(Depth_meters) == 4U);
