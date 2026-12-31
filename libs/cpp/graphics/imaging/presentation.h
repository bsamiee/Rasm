#pragma once

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_present_most_sections = 256, imaging_present_most_samples = 32 };

enum { imaging_present_constant_alpha };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_present_half_plane {
    packed_float2 start;
    packed_float2 end;
} imaging_present_half_plane;

typedef struct imaging_present_color {
    shading_color_pixel source;
    shading_color_pixel destination;
    float source_peak MEANING("Brightest light in the picture, 1 for reference white. Above the destination peak, highlights roll off to fit");
    float destination_peak MEANING("Headroom of the display, 1 for reference white. 0 passes light on as it is, up to white where the target stores codes");
    float levels MEANING("Largest code of the target, such as 255 or 1023, to end in dithered codes that keep the mean light, 0 for a float target");
    uint32_t frame MEANING("Frames shown so far, which moves the dither");
#ifdef __METAL_VERSION__
    auto peak() const -> float { return metal::select(destination_peak, 1.0F, destination_peak <= 0.0F && levels > 0.0F); }
#endif
} imaging_present_color;

typedef struct imaging_present_uniforms {
    float opacity;
    uint32_t flipped;
    uint32_t software_linear;
    uint32_t sections MEANING("Planes in the section buffer, each hiding what lies on its positive side");
    imaging_present_half_plane half_plane;
    packed_float4 clip;
    imaging_present_color color;
} imaging_present_uniforms;

typedef struct imaging_present_projected_uniforms {
    packed_float4x4 world_to_clip;
    shading_camera_pose camera;
    float sheet_depth;
    float silhouette_threshold;
    uint32_t columns;
    uint32_t rows;
    uint32_t worn;
    imaging_present_uniforms presentation;
} imaging_present_projected_uniforms;

static_assert(sizeof(imaging_present_half_plane) == 16U && alignof(imaging_present_half_plane) == 4U);
static_assert(sizeof(imaging_present_color) == 32U && alignof(imaging_present_color) == 4U);
static_assert(sizeof(imaging_present_uniforms) == 80U && alignof(imaging_present_uniforms) == 4U);
static_assert(sizeof(imaging_present_projected_uniforms) == 300U && alignof(imaging_present_projected_uniforms) == 4U);
static_assert(__builtin_offsetof(imaging_present_projected_uniforms, presentation) == sizeof(imaging_present_projected_uniforms) - sizeof(imaging_present_uniforms));
