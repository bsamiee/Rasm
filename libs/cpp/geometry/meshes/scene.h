#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum mesh_status : uint32_t { mesh_status_done, mesh_status_invalid, mesh_status_missing, mesh_status_out_of_memory, mesh_status_cancelled, mesh_status_failed } mesh_status;

typedef enum mesh_space : uint32_t {
    mesh_space_scene MEANING("Axes all bodies share, from an origin the caller chose near them"),
    mesh_space_body MEANING("Axes of the body itself in meters, which move and turn with it"),
    mesh_space_texture MEANING("Along rising u, along rising v and outward at each site")
} mesh_space;

typedef struct mesh_frame {
    packed_float3 x MEANING("Meters in the scene for one unit along the first axis of the body");
    packed_float3 y;
    packed_float3 z;
    packed_float3 origin MEANING("Place of the body's origin in the scene in meters");
} mesh_frame;

typedef struct mesh_cancellation {
    void* _Nullable context;
    bool (*_Nullable requested)(void* _Nullable context) MEANING("Asked from any thread, often. True abandons the work");
} mesh_cancellation;

typedef struct mesh_body {
    const packed_float3* _Nullable positions;
    size_t vertex_count;
    const uint32_t* _Nullable triangles MEANING("Three vertices of each triangle, counterclockwise from outside");
    size_t triangle_count;
    const packed_float3* _Nullable normals MEANING("Outward normal of each triangle corner, null for flat faces. An edge whose corners agree on both sides is smooth");
    const packed_float2* _Nullable coordinates MEANING("Texture coordinates of each triangle corner, u to the right and v up");
    const uint32_t* _Nullable slots MEANING("Material slot of each triangle, null for one slot numbered 0");
    const uint32_t* _Nullable parts MEANING("Identity of the part each triangle belongs to, null to find connected parts and name each by the identity of the body and the place of its lowest corner");
    const mesh_frame* _Nullable frame MEANING("Null for positions already in meters in the scene. A frame that mirrors the body keeps its outside out");
    uint32_t identity MEANING("What tells this body from others of the same shape");
    uint32_t reserved;
} mesh_body;

typedef struct mesh_site {
    uint32_t body MEANING("Index of the body, the greatest value for a place on none");
    uint32_t triangle;
    packed_float2 weights MEANING("Shares of the second and third corner");
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the texel the surface covers");
} mesh_site;

static_assert(sizeof(mesh_frame) == 48U && sizeof(mesh_body) == 80U && sizeof(mesh_site) == 20U);

typedef struct mesh_scene mesh_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FAILURES]

[[gnu::nothrow]] const char* mesh_status_describe(mesh_status status);

// --- [SCENES]

[[gnu::nothrow]] MEANING("Copies a measured body and the bodies that shelter it, shed water onto it or touch it. Refused gives the index of the body that made the rows invalid") mesh_status
    mesh_scene_create(const mesh_body* bodies, size_t count, mesh_cancellation cancellation, size_t* _Nullable refused, mesh_scene* _Nullable* _Nonnull scene);

[[gnu::nothrow]] void mesh_scene_destroy(mesh_scene* _Nullable scene);

// --- [SITES]

[[gnu::nothrow]] MEANING("Nearest place on one body to each point of the scene, or on any body for the greatest index") mesh_status
    mesh_sites_find(const mesh_scene* scene, const packed_float3* _Nullable points, size_t count, uint32_t body, float reach, mesh_site* _Nullable sites);

[[gnu::nothrow]] MEANING("Points in meters with coverage in the fourth lane, unit directions of rising u, rising v and outward, and the identity of the part under each site, which stays the same "
                         "while other parts change. Null for what is not wanted") mesh_status mesh_sites_read(
    const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, mesh_space space, packed_float4* _Nullable positions, metal_packed_float3x3* _Nullable frames, uint32_t* _Nullable parts);

[[gnu::nothrow]] MEANING("Unit gravity along rising u and falling v of the texture at each site, then its outward normal against up") mesh_status
    mesh_sites_face(const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, packed_float3 up, packed_float3* _Nullable facings);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
