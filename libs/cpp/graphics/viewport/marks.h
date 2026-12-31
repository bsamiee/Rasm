#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/strokes.h"

#include "view.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_mark_role : uint32_t {
    viewport_mark_role_tone MEANING("Light or measure the ink follows. Left out, every mark is full") = viewport_surface_roles,
    viewport_mark_role_picture
} viewport_mark_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_paper : uint32_t {
    viewport_paper_model MEANING("The three planes of the frame, each on the surfaces that face it"),
    viewport_paper_plane MEANING("The plane alone, seen straight on through every surface"),
    viewport_paper_ground MEANING("The plane itself, endless and without an outline, behind the surfaces in front of it"),
    viewport_paper_screen MEANING("The picture, whose marks stay in place as the model turns"),
    viewport_paper_cut MEANING("The plane that opened each cut, bound beside the marks. Surfaces of the model take the planes of the frame"),
    viewport_paper_surface MEANING("Rows follow the strongest bend or the tangent of an axis, turning by each family angle")
} viewport_paper;

typedef enum __attribute__((enum_extensibility(closed))) viewport_facing : uint32_t { viewport_facing_any, viewport_facing_up, viewport_facing_down, viewport_facing_side } viewport_facing;

typedef struct viewport_mark {
    shading_hatch_family family MEANING("Lines, dashes, dots or strokes, their lengths in units of the pattern and their pen in points");
    packed_float4 ink;
    uint32_t material MEANING("Material marked, viewport_every_surface for each");
    uint32_t cut MEANING("Cutting plane whose surfaces are marked, counted from 1, 0 for surfaces no plane opened, viewport_every_surface for all");
    viewport_facing facing MEANING("Side of the shared frame that takes the ink");
    uint32_t sheet MEANING("Plane to project this mark onto, counted from 1 after the shared sheet. 0 follows the paper");
} viewport_mark;

enum : uint32_t { viewport_most_marks = 64U };

typedef struct SUBJECT(form) viewport_marks {
    shading_camera_view camera;
    viewport_plane frame MEANING("Plane the marks lie on. A plan works it out from the first sheet");
    viewport_paper paper;
    float pixel PARAMETER(parameter_unit_drawing, 0x1p-10F, 1024.0F, "Points across a pixel of the picture, so a finer picture draws the same marks") USUAL(0.25F, 1.0F);
    float unit PARAMETER(parameter_unit_meter, 0x1p-126F, INFINITY, "Length of one unit of the pattern, in points on the screen") USUAL(0.000001F, 1.0F);
    float least PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points below which a unit of the pattern grows by its next step. 0 keeps one size at every distance") USUAL(0.0F, 32.0F);
    float growth PARAMETER(parameter_unit_one, 2.0F, INFINITY, "Whole number a unit grows by at each step, so that lines stay where they are") USUAL(2.0F, 10.0F);
    float steps PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Steps a unit may grow by, infinity for as many as the view asks for");
    float aspect PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least share of the wider step across a pixel the narrower one counts for, so marks stay apart at a glancing angle") USUAL(0.1F, 0.5F);
    float sharpness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Power by which one plane of the frame gives way to the next on a turning surface. 0 changes at once") USUAL(0.0F, 16.0F);
    float softness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Units of the pattern over which an edge of a mark fades") USUAL(0.0F, 0.5F);
    packed_float3 weights MEANING("What the bound tone counts of red, green and blue. Red alone reads a measure");
    packed_float2 tone MEANING("Tone that takes no ink and tone that takes all of it. Without a bound tone every mark is full");
    float gamma PARAMETER(parameter_unit_one, 0x1p-126F, INFINITY, "Power of the eye that spaces the tones between. 1 spaces them as light") USUAL(1.0F, 2.4F);
    packed_float4 ground MEANING("Color under the marks");
    packed_float4 outline MEANING("Color of a line along the edge of the marked surface");
    float outline_width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points across that line, at least a pixel. 0 for none") USUAL(0.0F, 4.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye at which marks have faded, infinity for never");
    uint32_t count PARAMETER(parameter_unit_one, 1U, viewport_most_marks, "Marks bound, each laid over the ones before it");
    uint32_t seed;
    packed_float3 axis MEANING("World direction to follow on the surface. Zero follows the strongest bend");
    float neighborhood PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Radius over which to fit the bend. Zero uses one pixel");
} viewport_marks;

#ifndef __METAL_VERSION__
typedef struct viewport_sheet {
    double origin MEANING("Place in the world the patterns on it start at, however far that lies from the view")[3];
    double across MEANING("Unit direction to the right on the sheet")[3];
    double up MEANING("Unit direction up the sheet, square to the one across")[3];
} viewport_sheet;

typedef struct SUBJECT(form) viewport_marking {
    viewport_marks marks;
    const viewport_mark* _Nonnull rows;
    const viewport_sheet* _Nullable COUNTED_BY(sheet_count) sheets MEANING("The plane of the marks, then the plane of each cut, then any other planes the marks name. Marks on the picture read none");
    shading_camera_view whole MEANING("Camera of the whole picture where this one is a tile of it, as shading_camera_part makes them. A lens without pixels for a picture by itself");
    double scene MEANING("Place in the world that positions and the camera are measured from, which has to lie beside the view")[3];
    double visible PARAMETER(parameter_unit_meter,
        0.0,
        INFINITY,
        "Height of the view at what it looks at, which bounds how far a pattern grows. 0 takes it from the lens, as far from the eye as the scene is measured from");
    uint32_t sheet_count;
    uint32_t reserved;
} viewport_marking;

static_assert(sizeof(viewport_sheet) == 72U && alignof(viewport_sheet) == 8U);
#endif

static_assert(sizeof(viewport_mark) == 148U && alignof(viewport_mark) == 4U);
static_assert(__builtin_offsetof(viewport_mark, ink) == 116U && __builtin_offsetof(viewport_mark, material) == 132U);
static_assert(sizeof(viewport_marks) == 320U && alignof(viewport_marks) == 4U);
static_assert(__builtin_offsetof(viewport_marks, paper) == 196U && __builtin_offsetof(viewport_marks, weights) == 232U && __builtin_offsetof(viewport_marks, ground) == 256U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(viewport_marks, drawn) = {
    .frame = {.across = {1.0F, 0.0F, 0.0F}, .up = {0.0F, 1.0F, 0.0F}},
    .paper = viewport_paper_model,
    .pixel = 1.0F,
    .unit = 1e-6F,
    .least = 6.0F,
    .growth = 2.0F,
    .steps = INFINITY,
    .aspect = 0.2F,
    .weights = {0.2126F, 0.7152F, 0.0722F},
    .tone = {1.0F, 0.0F},
    .gamma = 1.0F,
    .ground = {0.96F, 0.94F, 0.9F, 1.0F},
    .reach = INFINITY
};

PRESET(viewport_marks, hidden) = {
    .frame = {.across = {1.0F, 0.0F, 0.0F}, .up = {0.0F, 1.0F, 0.0F}},
    .paper = viewport_paper_model,
    .pixel = 1.0F,
    .unit = 1e-6F,
    .least = 6.0F,
    .growth = 2.0F,
    .steps = INFINITY,
    .aspect = 0.2F,
    .weights = {0.2126F, 0.7152F, 0.0722F},
    .gamma = 1.0F,
    .outline_width = 2.0F,
    .reach = INFINITY
};

PRESET(viewport_marks, grid) = {
    .frame = {.across = {1.0F, 0.0F, 0.0F}, .up = {0.0F, 1.0F, 0.0F}},
    .paper = viewport_paper_ground,
    .pixel = 1.0F,
    .unit = 1.0F,
    .least = 4.0F,
    .growth = 10.0F,
    .steps = INFINITY,
    .aspect = 0.2F,
    .weights = {0.2126F, 0.7152F, 0.0722F},
    .tone = {1.0F, 0.0F},
    .gamma = 1.0F,
    .reach = 100.0F
};
