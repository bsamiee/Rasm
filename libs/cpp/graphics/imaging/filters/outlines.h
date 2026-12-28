#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_outline_marks {
    float crease MEANING("Cosine of the angle between two normals below which their surfaces meet in a crease");
    float step MEANING("Bend in depth, as a share of the depth itself, from which a surface ends in front of another");
    uint32_t orthographic MEANING("1 where depth is seen without perspective");
} imaging_outline_marks;

typedef struct imaging_outlines {
    metal_varying_parameters pixels MEANING("Width of the line in pixels, and the most a width in meters may take");
    float alignment MEANING("Side of the edge the line lies on, -1 for the nearer surface, 0 for half on each, 1 for the farther one");
    float near MEANING("Meters within which a line takes the end of its taper. A deeper one reads the taper at near / depth");
    float meters MEANING("Width in the scene, 0 for a width in pixels alone");
    metal_camera_parameters camera MEANING("View the scene is seen from, for a width in meters");
    float wobble MEANING("Pixels a line strays from its edge");
    float breaks MEANING("Share of a line left as gaps");
    float spacing MEANING("Pixels from one stray or gap to the next");
    int32_t seed;
    uint32_t reserved;
} imaging_outlines;

static_assert(sizeof(imaging_outline_marks) == 12U && alignof(imaging_outline_marks) == 4U);
static_assert(sizeof(imaging_outlines) == 200U && alignof(imaging_outlines) == 8U);
static_assert(__builtin_offsetof(imaging_outlines, alignment) == 16U && __builtin_offsetof(imaging_outlines, camera) == 28U);
