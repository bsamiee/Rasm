#pragma once

#ifndef __METAL_VERSION__
#include <simd/matrix_types.h>
#endif

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#include "surfaces.h"

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { rhino_shading_most_lights = 16, rhino_shading_most_planes = 32 };

typedef enum rhino_shading_constant : uint32_t { rhino_shading_constant_channels = 0U, rhino_shading_constant_clipped = 3U, rhino_shading_constant_composited = 4U } rhino_shading_constant;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GEOMETRY]

typedef struct rhino_shading_vertex {
    packed_float3 position MEANING("From the middle of its mesh");
    packed_float3 normal MEANING("0 where the mesh states none");
} rhino_shading_vertex;

typedef struct rhino_shading_part {
    packed_float3x3 material_axes MEANING("Turns a position in the mesh, or the coordinates of its mapping, to meters in the material");
    packed_float3 material_origin;
    DEVICE_POINTER(rhino_shading_vertex) vertices;
    DEVICE_POINTER(packed_float3) coordinates MEANING("Coordinates of a mapping at each vertex, null where the position itself serves");
    DEVICE_POINTER(uint32_t) indices MEANING("Vertices of each triangle of the whole mesh");
    uint32_t first_triangle;
    uint32_t triangle_count;
    uint32_t slot;
    uint32_t area MEANING("Row of its slot among the areas of a view");
    uint32_t translucent;
    uint32_t whole MEANING("1 where it is all of an object, whose own shading Rhino can leave out");
} rhino_shading_part;

typedef struct rhino_shading_instance {
    packed_float3x3 axes MEANING("Axes of the mesh in the document, in meters");
    packed_float3 origin MEANING("Middle of the mesh in the document, in meters");
    packed_float3 rest MEANING("What a float leaves out of the origin, which keeps millimeters far from the middle of the document");
    uint32_t part;
} rhino_shading_instance;

typedef struct rhino_shading_visible {
    uint32_t instance;
    uint32_t planes MEANING("Clipping planes that cut it, a bit each");
    uint32_t shown MEANING("Its number, counted from 1, in the view its material was computed for. 0 where that view lacks it");
} rhino_shading_visible;

// --- [VIEW]

typedef struct rhino_shading_plane {
    packed_float4 equation MEANING("Clipping plane in meters from the eye. What lies above it is cut away");
    float depth MEANING("Height above it where a surface shows again, infinite for a plane without one");
} rhino_shading_plane;

typedef struct rhino_shading_projection {
#ifdef __METAL_VERSION__
    metal::float4x4
#else
    simd_float4x4
#endif
        to_clip MEANING("Meters from the eye, along the axes of the document, to clip space");
    packed_float3 eye MEANING("In the document, in meters");
    float perspective MEANING("1 for a view with an eye, 0 for a parallel one");
    packed_float3 rest MEANING("What a float leaves out of the eye");
    uint32_t reserved;
} rhino_shading_projection;

typedef struct rhino_shading_camera {
    rhino_shading_projection projection;
    packed_float3 toward MEANING("Direction to the viewer of a parallel view");
    uint32_t reserved;
    rhino_shading_plane planes[rhino_shading_most_planes];
} rhino_shading_camera;

typedef struct rhino_shading_grid {
    uint32_t x MEANING("Pixel the first texel starts at");
    uint32_t y;
    uint32_t spacing MEANING("Pixels from one texel to the next");
    uint32_t instances MEANING("Instances a pixel can name, 0 in a view that shows none");
} rhino_shading_grid;

typedef struct rhino_shading_bound {
#ifdef __METAL_VERSION__
    metal::atomic_uint left;
    metal::atomic_uint top;
    metal::atomic_uint right;
    metal::atomic_uint bottom;
    metal::atomic_uint pixels;
#else
    uint32_t left;
    uint32_t top;
    uint32_t right;
    uint32_t bottom;
    uint32_t pixels;
#endif
} rhino_shading_bound;

// --- [LIGHT]

typedef struct rhino_shading_light {
    packed_float3 position MEANING("Meters from the eye, or the direction toward a distant light");
    float placed MEANING("1 for a light that stands somewhere, 0 for a distant one");
    packed_float3 heading MEANING("Direction a spot light shines in");
    float edge MEANING("Cosine off that direction where its light ends, below -1 for a light that shines everywhere");
    packed_float3 color MEANING("Light a white surface facing it sends back");
    float focus MEANING("Power of that cosine its light follows, 0 for an even beam");
    packed_float3 falloff MEANING("Divisor of the light: constant, per meter and per square meter");
    float area MEANING("Square meters of the face or tube it shines from, 0 for a light without a size");
    packed_float3 across MEANING("Half the width of that face, or half the length of the tube");
    shading_light_shape shape;
    packed_float3 up MEANING("Half the height of the face, or the radius of the tube");
    uint32_t reserved;
} rhino_shading_light;

typedef struct rhino_shading_lighting {
    shading_light distant;
    shading_light_environment environment;
    packed_float3 ambient MEANING("Light from every direction");
    float white MEANING("Luminance drawn as white, in cd/m²");
    uint32_t light_count;
    uint32_t encoded MEANING("1 when the target holds sRGB values, 0 when it holds light");
    rhino_shading_light lights[rhino_shading_most_lights];
} rhino_shading_lighting;

// --- [RESULTS]

typedef struct rhino_shading_result {
    material_texel texel MEANING("Values of the material, which its maps vary");
    rhino_shading_grid grid;
    uint32_t unlit MEANING("1 for light shown as it is");
    packed_float2 heights MEANING("Least and greatest coat height in meters");
    float depth;
} rhino_shading_result;

static_assert(sizeof(rhino_shading_vertex) == 24U && alignof(rhino_shading_vertex) == 4U);
static_assert(sizeof(rhino_shading_part) == 96U && alignof(rhino_shading_part) == 8U && __builtin_offsetof(rhino_shading_part, vertices) == 48U);
static_assert(__builtin_offsetof(rhino_shading_part, first_triangle) == 72U && __builtin_offsetof(rhino_shading_part, whole) == 92U);
static_assert(sizeof(rhino_shading_instance) == 64U && alignof(rhino_shading_instance) == 4U && __builtin_offsetof(rhino_shading_instance, part) == 60U);
static_assert(sizeof(rhino_shading_visible) == 12U && sizeof(rhino_shading_plane) == 20U && alignof(rhino_shading_plane) == 4U);
static_assert(sizeof(rhino_shading_projection) == 96U && alignof(rhino_shading_projection) == 16U && __builtin_offsetof(rhino_shading_projection, rest) == 80U);
static_assert(sizeof(rhino_shading_camera) == 112U + rhino_shading_most_planes * sizeof(rhino_shading_plane) && __builtin_offsetof(rhino_shading_camera, planes) == 112U);
static_assert(sizeof(rhino_shading_grid) == 16U && sizeof(rhino_shading_bound) == 20U);
static_assert(sizeof(rhino_shading_light) == 96U && alignof(rhino_shading_light) == 4U && __builtin_offsetof(rhino_shading_light, across) == 64U);
static_assert(sizeof(rhino_shading_lighting) == 184U + rhino_shading_most_lights * sizeof(rhino_shading_light) && __builtin_offsetof(rhino_shading_lighting, environment) == 112U
              && __builtin_offsetof(rhino_shading_lighting, lights) == 184U);
static_assert(sizeof(rhino_shading_result) == sizeof(material_texel) + 32U && __builtin_offsetof(rhino_shading_result, grid) == sizeof(material_texel)
              && __builtin_offsetof(rhino_shading_result, unlit) == sizeof(material_texel) + sizeof(rhino_shading_grid));

#ifndef __METAL_VERSION__
}
#endif
