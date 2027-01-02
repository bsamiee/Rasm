#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "body.h" // IWYU pragma: export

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

typedef struct REFERENCE SENDABLE mesh_shape mesh_shape;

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

typedef struct mesh_window {
    uint32_t x;
    uint32_t y MEANING("First row from the top, where v is greatest");
    uint32_t width;
    uint32_t height;
} mesh_window;

typedef struct REFERENCE SENDABLE mesh_scene mesh_scene;
typedef struct REFERENCE SENDABLE mesh_atlas mesh_atlas;

typedef struct mesh_places {
    const mesh_scene* _Nullable scene MEANING("Bodies around the places. Null with an atlas for its shape by itself, as it was prepared, where a measure asks nothing of what stands around it");
    const mesh_site* _Nullable sites MEANING("Places measured one by one, where no atlas is given");
    size_t count;
    const mesh_atlas* _Nullable atlas MEANING("Measures the texels of a window in place of the sites, from its top row. A texel has the same value in every window");
    mesh_window window;
    uint32_t body MEANING("Placement of the shape the atlas lays flat");
    float detail PARAMETER(parameter_unit_meter,
        0.0F,
        __FLT_MAX__,
        "Width of the smallest thing whose effect counts. Texels are measured no farther apart, closer where the values change by more than the error, and joined between. 0 goes by the values alone")
        USUAL(0.0F, 0.1F);
} mesh_places;

static_assert(sizeof(mesh_edge) == 16U && sizeof(mesh_placement) == 64U && sizeof(mesh_site) == 20U && sizeof(mesh_window) == 16U && sizeof(mesh_places) == 56U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERFACE]

[[gnu::nothrow]] MEANING("Done where the digest is that of the headers this library was built from") mesh_status mesh_interface_verify(uint64_t digest);

[[gnu::nothrow]] const char* mesh_status_describe(mesh_status status);

// --- [SHAPES]

[[gnu::nothrow]] MEANING("Prepares each mesh to be measured in any number of scenes, from a copy of its rows. Rows a shape still in use holds give that shape again, so equal meshes and unchanged "
                         "ones cost nothing. What only some measures need, as the tree rays are traced in, is prepared by the first call that needs it. Refused gives the index of the mesh whose "
                         "rows are invalid. In every call that takes them, another thread sets cancelled above 0 to end the work, and reads in share how much of it is done, from 0 to 1, both as "
                         "atomic values") mesh_status
mesh_shapes_create(const mesh_body* _Nullable COUNTED_BY(count) bodies __attribute__((noescape)),
    size_t count,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    size_t* _Nullable refused,
    mesh_shape* _Nullable* _Nullable shapes);

[[gnu::nothrow]] MEANING("Edges between places, and the three edges of each triangle, from each corner to the next. Both live as long as the shape") mesh_status mesh_shape_edges_read(
    const mesh_shape* shape, const uint32_t* _Nullable cancelled, double* _Nullable share, const mesh_edge* _Nullable* _Nonnull edges, size_t* count, const uint32_t* _Nullable* _Nonnull sides);

[[gnu::nothrow]] MEANING("Areas in m² of the parts of each triangle nearest its first, second and third corner, one row for each triangle. Summed over the corners at a vertex, or at all that share a "
                         "place, they are the area around it") mesh_status
mesh_shape_areas_read(const mesh_shape* shape, const uint32_t* _Nullable cancelled, double* _Nullable share, packed_float3* _Nullable areas);

[[gnu::nothrow]] MEANING("Once for each shape given. Scenes and atlases keep what they use of it") void mesh_shape_destroy(mesh_shape* _Nullable shape);

// --- [SCENES]

[[gnu::nothrow]] MEANING("Places a measured body among those that shelter it, shed water onto it or touch it. Moving one body needs only a new scene of the same shapes") mesh_status mesh_scene_create(
    const mesh_placement* _Nullable COUNTED_BY(count) placements __attribute__((noescape)),
    size_t count,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    size_t* _Nullable refused,
    mesh_scene* _Nullable* _Nonnull scene);

[[gnu::nothrow]] void mesh_scene_destroy(mesh_scene* _Nullable scene);

// --- [SITES]

[[gnu::nothrow]]
MEANING("Nearest place to each point of the scene with its distance in meters, the largest number where none is within reach. The greatest index stands for any body and for no exception") mesh_status
mesh_sites_find(const mesh_scene* scene,
    const packed_float3* _Nullable COUNTED_BY(count) points __attribute__((noescape)),
    size_t count,
    uint32_t body,
    uint32_t except,
    float reach,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_site* _Nullable sites,
    float* _Nullable distances);

[[gnu::nothrow]]
MEANING("Sites of the places, and the number of the chart at each texel from 1, 0 where no chart lies and for places listed one by one. The top bit of that number is set where the chart lies "
        "mirrored over the shape, seen from outside, which a mirrored placement turns over. A texel whose center lies past a border takes the site the surface goes on at and the number of the "
        "chart it lies past, so both join, with a coverage of -1 where no chart covers any of it. A chart keeps its number in every tile. Where charts lie over each other the first shows. Points "
        "in meters, unit normals and unit tangents use scene or body axes. Tangents follow rising u with the bitangent sign in the fourth lane. Unit gravity uses right and down the texture "
        "with the normal against up. The identity of the part under each place stays the same while other parts change. Points, normals and gravity hold the coverage in the fourth lane. "
        "Null for what is not wanted") mesh_status
mesh_sites_read(const mesh_places* places,
    mesh_space space,
    packed_float3 up,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_site* _Nullable sites,
    uint32_t* _Nullable charts,
    packed_float4* _Nullable positions,
    packed_float4* _Nullable normals,
    packed_float4* _Nullable tangents,
    packed_float4* _Nullable facings,
    uint32_t* _Nullable parts);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
