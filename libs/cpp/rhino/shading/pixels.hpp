#pragma once

#ifndef __METAL_VERSION__
#include <simd/matrix_types.h>
#endif

#include "graphics/materials/texel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { rhino_shading_most_maps = 12, rhino_shading_most_lamps = 16, rhino_shading_most_cuts = 32 };

enum : uint32_t { rhino_shading_absent = 0xFFFFFFFFU };

typedef enum rhino_shading_constant : uint32_t {
    rhino_shading_constant_channels = 0U,
    rhino_shading_constant_cuts = 3U,
    rhino_shading_constant_translucent = 4U,
    rhino_shading_constant_finished = 5U
} rhino_shading_constant;

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define SHADING_ROWS(type) const device type*
#else
#define SHADING_ROWS(type) uint64_t
#endif

// --- [GEOMETRY]

typedef struct rhino_shading_vertex {
    packed_float3 place MEANING("Place on the piece, from the origin its buffer is measured from");
    packed_float3 normal MEANING("Direction the piece faces, 0 where its mesh states none");
} rhino_shading_vertex;

typedef struct rhino_shading_cut {
    simd_float4 plane MEANING("Plane in the coordinates of the piece. A place above it is cut away");
    float depth MEANING("Distance above the plane where the piece shows again, infinite for a plane without one");
    float reserved[3];
} rhino_shading_cut;

typedef struct rhino_shading_draw {
    simd_float4x4 to_clip MEANING("Piece to clip space");
    simd_float4x3 to_eye MEANING("Piece to meters from the eye, along the axes of the document");
    simd_float4x3 to_material MEANING("Piece, or the coordinates of its mapping, to meters in the material");
    SHADING_ROWS(rhino_shading_vertex) vertices;
    SHADING_ROWS(packed_float3) coordinates MEANING("Coordinates of a mapping at each vertex, null where the place itself serves");
    SHADING_ROWS(uint32_t) corners MEANING("Vertices of each triangle of the whole piece");
    uint32_t first MEANING("Number its first triangle has in the view");
    uint32_t count MEANING("Triangles drawn");
    uint32_t offset MEANING("First triangle drawn, counted in the piece");
    uint32_t slot;
    uint32_t first_cut;
    uint32_t cut_count;
} rhino_shading_draw;

// --- [PIXELS]

typedef struct rhino_shading_grid {
    uint32_t x MEANING("Pixel the first texel starts at");
    uint32_t y;
    uint32_t spacing MEANING("Pixels from one texel to the next");
    uint32_t draw_count;
} rhino_shading_grid;

typedef struct rhino_shading_bound {
    uint32_t left;
    uint32_t top;
    uint32_t right;
    uint32_t bottom;
    uint32_t pixels;
} rhino_shading_bound;

// --- [LIGHT]

typedef struct rhino_shading_lamp {
    packed_float3 place MEANING("Meters from the eye, or the direction toward a distant lamp");
    float placed MEANING("1 for a lamp that stands somewhere, 0 for a distant one");
    packed_float3 heading MEANING("Direction a spot light shines in");
    float edge MEANING("Cosine off that direction where its light ends, below -1 for a lamp that shines everywhere");
    packed_float3 color MEANING("Light a white surface facing the lamp sends back");
    float focus MEANING("Power of that cosine its light follows, 0 for an even beam");
    packed_float3 falloff MEANING("Divisor of the light: constant, per meter and per square meter");
    float reserved;
} rhino_shading_lamp;

typedef struct rhino_shading_room {
    metal_light distant MEANING("Distant light each lamp becomes at the place it lights");
    metal_environment environment;
    packed_float3 ambient MEANING("Light from every direction");
    float white MEANING("Luminance drawn as white, in cd/m²");
    packed_float3 toward MEANING("Direction to the viewer of a parallel view");
    float perspective MEANING("1 for a view with an eye, 0 for a parallel one");
    uint32_t lamp_count;
    uint32_t encoded MEANING("1 when the target holds sRGB values, 0 when it holds light");
    uint32_t reserved[2];
} rhino_shading_room;

// --- [RESULTS]

typedef struct rhino_shading_result {
    material_texel texel MEANING("Values of the finish, which its maps vary");
    simd_float4x4 to_shown MEANING("Piece to the clip space the finish was computed in");
    rhino_shading_grid grid;
    uint32_t first MEANING("Number the first triangle had in that view");
    uint32_t count MEANING("Triangles found there, 0 when the piece was not in it");
    uint32_t reserved[2];
} rhino_shading_result;

static_assert(sizeof(rhino_shading_vertex) == 24U && alignof(rhino_shading_vertex) == 4U);
static_assert(sizeof(rhino_shading_cut) == 32U && alignof(rhino_shading_cut) == 16U && __builtin_offsetof(rhino_shading_cut, depth) == 16U);
static_assert(sizeof(rhino_shading_draw) == 240U && alignof(rhino_shading_draw) == 16U);
static_assert(__builtin_offsetof(rhino_shading_draw, to_material) == 128U && __builtin_offsetof(rhino_shading_draw, vertices) == 192U);
static_assert(__builtin_offsetof(rhino_shading_draw, first) == 216U && __builtin_offsetof(rhino_shading_draw, cut_count) == 236U);
static_assert(sizeof(rhino_shading_grid) == 16U && sizeof(rhino_shading_bound) == 20U);
static_assert(sizeof(rhino_shading_lamp) == 64U && alignof(rhino_shading_lamp) == 4U);
static_assert(sizeof(rhino_shading_room) == 200U && __builtin_offsetof(rhino_shading_room, environment) == 104U && __builtin_offsetof(rhino_shading_room, lamp_count) == 184U);
static_assert(sizeof(rhino_shading_result) == sizeof(material_texel) + 96U && __builtin_offsetof(rhino_shading_result, to_shown) == sizeof(material_texel));
static_assert(__builtin_offsetof(rhino_shading_result, first) == sizeof(material_texel) + 80U);

#undef SHADING_ROWS

#ifndef __METAL_VERSION__
}
#endif
