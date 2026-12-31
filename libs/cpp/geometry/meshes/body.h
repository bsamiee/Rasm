#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct mesh_frame {
    packed_float3 x MEANING("Meters outside for one unit along the first axis inside");
    packed_float3 y;
    packed_float3 z;
    packed_float3 origin MEANING("Place of the origin outside in meters");
} mesh_frame;

typedef struct mesh_body {
    const packed_float3* _Nullable COUNTED_BY(vertex_count) positions;
    size_t vertex_count;
    const uint32_t* _Nullable COUNTED_BY(3ULL * triangle_count) triangles MEANING("Three vertices of each triangle, counterclockwise from outside");
    size_t triangle_count;
    const packed_float3* _Nullable normals MEANING("Outward normal of each triangle corner, null for flat faces. An edge whose corners agree on both sides is smooth");
    const packed_float2* _Nullable coordinates MEANING("Texture coordinates of each triangle corner, u to the right and v up");
    const uint32_t* _Nullable slots MEANING("Material slot of each triangle, null for one slot numbered 0");
    const uint32_t* _Nullable parts MEANING("Identity of the part each triangle belongs to, null to find connected parts and name each by the place of its lowest corner");
    const mesh_frame* _Nullable frame MEANING("Scale, stretch and turn into meters, null for positions already in meters. A frame that mirrors keeps the outside out");
} mesh_body;

static_assert(sizeof(mesh_frame) == 48U && sizeof(mesh_body) == 72U);

#pragma clang assume_nonnull end
