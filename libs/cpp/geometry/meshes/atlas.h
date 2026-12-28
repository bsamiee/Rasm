#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "scene.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct mesh_raster {
    uint32_t slot MEANING("Material slot whose triangles are drawn, the greatest value for all of them");
    packed_float2 corner MEANING("Texture coordinates under the lower left corner, whole numbers for one tile of several");
    uint32_t width;
    uint32_t height;
    uint32_t reserved;
} mesh_raster;

typedef struct mesh_window {
    uint32_t x;
    uint32_t y MEANING("First row from the top, where v is greatest");
    uint32_t width;
    uint32_t height;
} mesh_window;

typedef struct mesh_continuation {
    packed_float2 texel MEANING("Column and row where the surface goes on, the center of the first texel at one half. It lies outside the raster where the surface goes on in another tile, counted "
                                "from the corner of this one, and holds the largest number where nothing goes on");
    packed_float2 right MEANING("Texels moved there for one texel to the right here");
    packed_float2 down MEANING("Texels moved there for one texel down here");
    uint32_t mutual MEANING("Bit for each of the 8 neighbors here, from the upper left along the rows, that the texel there leads back to. Matter passed between such a pair is neither made nor lost. "
                            "0 for a texel of another tile");
} mesh_continuation;

static_assert(sizeof(mesh_raster) == 24U && sizeof(mesh_window) == 16U && sizeof(mesh_continuation) == 28U);

typedef struct mesh_atlas mesh_atlas;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Lays the texture square over the charts of a shape and gives the meters a texel spans on the median of the covered area") mesh_status
    mesh_atlas_create(const mesh_shape* shape, const mesh_raster* raster, float* _Nullable pitch, mesh_atlas* _Nullable* _Nonnull atlas);

[[gnu::nothrow]] MEANING("Site on one placement of the shape under each texel from the top row, and the number of its chart from 1, 0 where no chart lies") mesh_status
    mesh_atlas_sites_read(const mesh_atlas* atlas, const mesh_window* window, uint32_t body, mesh_site* _Nullable sites, uint32_t* _Nullable charts);

[[gnu::nothrow]] MEANING("Texel that continues the surface past the border of each chart, up to a reach in texels, walked straight over the mesh. Texels inside a chart name themselves") mesh_status
    mesh_atlas_continue(const mesh_atlas* atlas, const mesh_window* window, uint32_t reach, mesh_continuation* _Nullable continuations);

[[gnu::nothrow]] void mesh_atlas_destroy(mesh_atlas* _Nullable atlas);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
