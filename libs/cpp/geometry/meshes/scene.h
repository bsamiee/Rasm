#pragma once

#include <stddef.h>
#include <stdint.h>

#include "body.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) mesh_status : uint32_t {
    mesh_status_done,
    mesh_status_invalid,
    mesh_status_missing,
    mesh_status_out_of_memory,
    mesh_status_cancelled,
    mesh_status_failed,
    mesh_status_unsupported
} mesh_status;

typedef enum __attribute__((enum_extensibility(closed))) mesh_space : uint32_t {
    mesh_space_scene MEANING("Axes all bodies share, from an origin the caller chose near them"),
    mesh_space_body MEANING("Axes of the shape itself in meters, which move and turn with its body"),
    mesh_space_raster MEANING("To the right and down a texture laid over the shape, and outward, at each site")
} mesh_space;

typedef struct mesh_edge {
    uint32_t ends MEANING("Vertices at both ends, the first of those that share a place")[2];
    uint32_t faces MEANING("Triangles the surface passes between there, the greatest value at a free edge. Where more meet, each pair with air between has an edge of its own")[2];
} mesh_edge;

typedef struct mesh_shape mesh_shape;

typedef struct mesh_placement {
    const mesh_shape* shape;
    mesh_frame frame MEANING("Place and turn of the shape, mirrored or not, with axes of unit length at right angles. Stretch belongs to the shape");
    uint32_t identity MEANING("What tells this body from others of the same shape");
    uint32_t shelters MEANING("1 for a body that only shelters, as the leaves of a tree. No water is followed over it");
} mesh_placement;

typedef struct mesh_site {
    uint32_t body MEANING("Index of the placement, the greatest value for a place on none");
    uint32_t triangle;
    packed_float2 weights MEANING("Shares of the second and third corner");
    float coverage PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the texel the surface covers, less than 0 for a texel past a chart that shows where the surface goes on");
} mesh_site;

static_assert(sizeof(mesh_edge) == 16U && sizeof(mesh_placement) == 64U && sizeof(mesh_site) == 20U);

typedef struct mesh_scene mesh_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Done where the digest is that of the headers this library was built from") mesh_status mesh_interface_verify(uint64_t digest);

[[gnu::nothrow]] const char* mesh_status_describe(mesh_status status);

// --- [SHAPES]

[[gnu::nothrow]]
MEANING("Prepares each mesh to be measured in any number of scenes, from a copy of its rows. Rows a shape still in use holds give that shape again, so equal meshes and unchanged ones cost "
        "nothing. Refused gives the index of the mesh whose rows are invalid. Another thread sets cancelled to abandon the work, and share rises from 0 to 1 as it goes") mesh_status
mesh_shapes_create(const mesh_body* _Nullable bodies, size_t count, const uint32_t* _Nullable cancelled, double* _Nullable share, size_t* _Nullable refused, mesh_shape* _Nullable* _Nullable shapes);

[[gnu::nothrow]] MEANING("Edges between places, and the three edges of each triangle, from each corner to the next. Both live as long as the shape") mesh_status mesh_shape_edges_read(
    const mesh_shape* shape, const mesh_edge* _Nullable* _Nonnull edges, size_t* count, const uint32_t* _Nullable* _Nonnull sides);

[[gnu::nothrow]] MEANING("Once for each shape given. Scenes and atlases keep what they use of it") void mesh_shape_destroy(mesh_shape* _Nullable shape);

// --- [SCENES]

[[gnu::nothrow]] MEANING("Places a measured body among those that shelter it, shed water onto it or touch it. Moving one body needs only a new scene of the same shapes") mesh_status mesh_scene_create(
    const mesh_placement* _Nullable placements, size_t count, const uint32_t* _Nullable cancelled, double* _Nullable share, size_t* _Nullable refused, mesh_scene* _Nullable* _Nonnull scene);

[[gnu::nothrow]] void mesh_scene_destroy(mesh_scene* _Nullable scene);

// --- [SITES]

[[gnu::nothrow]]
MEANING("Nearest place to each point of the scene with its distance in meters, the largest number where none is within reach. The greatest index stands for any body and for no exception") mesh_status
mesh_sites_find(const mesh_scene* scene, const packed_float3* _Nullable points, size_t count, uint32_t body, uint32_t except, float reach, mesh_site* _Nullable sites, float* _Nullable distances);

[[gnu::nothrow]] MEANING("Points in meters and unit normals, each with coverage in the fourth lane, unit tangents along rising u with the sign of the bitangent in the fourth, and the identity of the "
                         "part under each site, which stays the same while other parts change. Null for what is not wanted") mesh_status
mesh_sites_read(const mesh_scene* scene,
    const mesh_site* _Nullable sites,
    size_t count,
    mesh_space space,
    packed_float4* _Nullable positions,
    packed_float4* _Nullable normals,
    packed_float4* _Nullable tangents,
    uint32_t* _Nullable parts);

[[gnu::nothrow]] MEANING("Unit gravity to the right and down the texture at each site, its outward normal against up, and coverage") mesh_status mesh_sites_face(
    const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, packed_float3 up, packed_float4* _Nullable facings);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
