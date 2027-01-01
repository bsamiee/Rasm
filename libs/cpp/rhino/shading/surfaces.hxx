#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"

#include "surfaces.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <array>
#include <cstdint>
#endif

namespace rhino::shading {

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t most_lights = 16U;
CONSTANT uint32_t planes_per_mask = 8U * sizeof(uint32_t);
CONSTANT uint32_t channel_groups = static_cast<uint32_t>(rhino_shading_most_maps) / 4U;
CONSTANT uint32_t channels_constant = 0U;
CONSTANT uint32_t clipped_constant = channels_constant + channel_groups;
CONSTANT uint32_t composited_constant = clipped_constant + 1U;

static_assert(channel_groups * 4U == rhino_shading_most_maps);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GEOMETRY]

struct Vertex {
    packed_float3 position MEANING("From the middle of its mesh");
    packed_float3 normal MEANING("0 where the mesh states none");
};

struct Part {
    packed_float3x3 material_axes MEANING("Turns a position in the mesh, or the coordinates of its mapping, to meters in the material");
    packed_float3 material_origin;
    DEVICE_POINTER(Vertex) vertices;
    DEVICE_POINTER(packed_float3) coordinates MEANING("Coordinates of a mapping at each vertex, null where the position itself serves");
    DEVICE_POINTER(uint32_t) indices MEANING("Vertices of each triangle of the whole mesh");
    uint32_t first_triangle;
    uint32_t triangle_count;
    uint32_t slot;
    uint32_t area MEANING("Row of its slot among the areas of a view");
    uint32_t translucent;
    uint32_t whole MEANING("1 where it is all of an object, whose own shading Rhino can leave out");
};

struct Instance {
    packed_float3x3 axes MEANING("Axes of the mesh in the document, in meters");
    packed_float3 origin MEANING("Middle of the mesh in the document, in meters");
    packed_float3 rest MEANING("What a float leaves out of the origin, which keeps millimeters far from the middle of the document");
    uint32_t part;
};

struct Visible {
    uint32_t instance;
    uint32_t planes MEANING("Clipping mask, or its row counted from 1 when more than one mask is needed. 0 when nothing clips it");
    uint32_t shown MEANING("Its number, counted from 1, in the view its material was computed for. 0 where that view lacks it");
};

// --- [VIEW]

struct Plane {
    packed_float4 equation MEANING("Clipping plane in meters from the eye. What lies above it is cut away");
    float depth MEANING("Height above it where a surface shows again, infinite for a plane without one");
};

struct Projection {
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
};

struct Camera {
    Projection projection;
    packed_float3 toward MEANING("Direction to the viewer of a parallel view");
    uint32_t plane_count MEANING("Planes following this camera, followed by rows of masks for views with more planes than fit in one mask");
};

struct Grid {
    uint32_t x MEANING("Pixel the first texel starts at");
    uint32_t y;
    uint32_t spacing MEANING("Pixels from one texel to the next");
    uint32_t instances MEANING("Instances a pixel can name, 0 in a view that shows none");
};

struct Bound {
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
};

// --- [LIGHT]

struct Light {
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
};

struct Lighting {
    shading_light distant;
    shading_light_environment environment;
    packed_float3 ambient MEANING("Light from every direction");
    float white MEANING("Luminance drawn as white, in cd/m²");
    uint32_t light_count;
    uint32_t encoded MEANING("1 when the target holds sRGB values, 0 when it holds light");
#ifdef __METAL_VERSION__
    metal::array<Light, most_lights> lights;
#else
    std::array<Light, most_lights> lights;
#endif
};

// --- [RESULTS]

struct Result {
    material_texel texel MEANING("Values of the material, which its maps vary");
    Grid grid;
    uint32_t unlit MEANING("1 for light shown as it is");
    packed_float2 heights MEANING("Least and greatest coat height in meters");
    float depth;
};

static_assert(sizeof(Vertex) == 24U && alignof(Vertex) == 4U);
static_assert(sizeof(Part) == 96U && alignof(Part) == 8U && __builtin_offsetof(Part, vertices) == 48U);
static_assert(__builtin_offsetof(Part, first_triangle) == 72U && __builtin_offsetof(Part, whole) == 92U);
static_assert(sizeof(Instance) == 64U && alignof(Instance) == 4U && __builtin_offsetof(Instance, part) == 60U);
static_assert(sizeof(Visible) == 12U && sizeof(Plane) == 20U && alignof(Plane) == 4U);
static_assert(sizeof(Projection) == 96U && alignof(Projection) == 16U && __builtin_offsetof(Projection, rest) == 80U);
static_assert(sizeof(Camera) == 112U && __builtin_offsetof(Camera, plane_count) == 108U);
static_assert(sizeof(Grid) == 16U && sizeof(Bound) == 20U);
static_assert(sizeof(Light) == 96U && alignof(Light) == 4U && __builtin_offsetof(Light, across) == 64U);
static_assert(sizeof(Lighting) == 184U + most_lights * sizeof(Light) && __builtin_offsetof(Lighting, environment) == 112U && __builtin_offsetof(Lighting, lights) == 184U);
static_assert(
    sizeof(Result) == sizeof(material_texel) + 32U && __builtin_offsetof(Result, grid) == sizeof(material_texel) && __builtin_offsetof(Result, unlit) == sizeof(material_texel) + sizeof(Grid));

}
