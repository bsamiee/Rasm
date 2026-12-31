#pragma once

#include "data/parameters/parameter.h"
#include "geometry/meshes/atlas.h"
#include "geometry/meshes/body.h"
#include "graphics/scheduling/queue.h"

#include "bake.h"
#include "library.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE SENDABLE material_atlas material_atlas;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Lays a texture over a mesh by its coordinates. Where charts meet at a seam each holds the surface the other goes on with, so a pattern crosses it unbroken") scheduling_status
material_atlas_create(const material_library* library,
    const mesh_body* mesh MEANING("Triangles with texture coordinates, copied"),
    const mesh_raster* raster MEANING("Texture tile and size. Its reach is how far a chart carries the surface past its border"),
    material_atlas* _Nullable* _Nonnull atlas,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Domain a bake forms the mesh on, in the axes of the mesh, with the median width of its texels. Its textures and continuations live as long as the atlas") material_domain
material_atlas_domain_read(const material_atlas* atlas __attribute__((lifetimebound)));

[[gnu::nothrow]] MEANING("Releases the atlas and the textures its domain refers to") void material_atlas_destroy(material_atlas* _Nullable atlas);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
