#pragma once

#include <stddef.h>
#include <stdint.h>

#include "bake.h"
#include "geometry/meshes/atlas.h"
#include "geometry/meshes/body.h"
#include "library.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE SENDABLE material_atlas material_atlas;

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_ATLAS_OPERATIONS(OPERATION) \
    OPERATION(atlas_create, \
        material_status, \
        (const material_library* library, \
            const mesh_body* mesh MEANING("Triangles with texture coordinates, copied"), \
            const mesh_raster* raster MEANING("Texture tile and size. Its reach is how far a chart carries the surface past its border"), \
            material_atlas* _Nullable* _Nonnull atlas, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Lays a texture over a mesh by its coordinates. Where charts meet at a seam each holds the surface the other goes on with, so a pattern crosses it unbroken")) \
    OPERATION(atlas_domain_read, \
        material_domain, \
        (const material_atlas* atlas), \
        MEANING("Domain a bake forms the mesh on, in the axes of the mesh, with the median width of its texels. Its textures live as long as the atlas")) \
    OPERATION(atlas_destroy, void, (material_atlas* _Nullable atlas))

MATERIAL_ATLAS_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
