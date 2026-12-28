#pragma once

#include <stddef.h>
#include <stdint.h>

#include "geometry/meshes/scene.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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
    uint32_t reach PARAMETER(parameter_unit_pixel, 0, 1024, "Texels past the border of a chart that show the surface where it goes on, in every plane read from the atlas") USUAL(0, 32);
} mesh_raster;

typedef struct mesh_continuation {
    uint32_t column MEANING("Texel past the border of a chart, counted from the corner of the raster");
    uint32_t row;
    packed_float2 texel MEANING("Column and row where the surface goes on, the center of the first texel at one half. It lies outside the raster where the surface goes on in another tile, counted "
                                "from the corner of this one");
    packed_float2 right MEANING("Texels moved there for one texel to the right here");
    packed_float2 down MEANING("Texels moved there for one texel down here");
} mesh_continuation;

static_assert(sizeof(mesh_raster) == 24U && sizeof(mesh_continuation) == 32U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Lower left corners of the texture tiles the mapping of a material slot covers, by rising v and then u. Count gives how many there are, also past the capacity") mesh_status
mesh_shape_tiles_read(const mesh_shape* shape, uint32_t slot, packed_float2* _Nullable corners, size_t capacity, size_t* count);

[[gnu::nothrow]] MEANING("Lays one texture tile over the charts of a shape and gives the meters a texel spans on the median of the covered area") mesh_status mesh_atlas_create(
    const mesh_shape* shape, const mesh_raster* raster, const uint32_t* _Nullable cancelled, double* _Nullable share, float* _Nullable pitch, mesh_atlas* _Nullable* _Nonnull atlas);

[[gnu::nothrow]] MEANING("Site on one placement of the shape under each texel from the top row, and the number of its chart from 1, 0 where no chart lies. The top bit of that number is set where the "
                         "chart lies mirrored over the shape, seen from outside, which a mirrored placement turns over. A texel whose center lies past a border takes the site the surface goes on at "
                         "and the number of the chart it lies past, so both join, with a coverage of -1 where no chart covers any of it. A chart keeps its number in every tile. Where charts lie over "
                         "each other the first shows. Null for what is not wanted") mesh_status
mesh_atlas_sites_read(
    const mesh_atlas* atlas, const mesh_window* window, uint32_t body, const uint32_t* _Nullable cancelled, double* _Nullable share, mesh_site* _Nullable sites, uint32_t* _Nullable charts);

[[gnu::nothrow]] MEANING("Texel that holds the surface where it goes on past the border of each chart, walked straight over the mesh, a row for each texel within reach whose center lies past one. "
                         "Texels where nothing goes on have none. Mutual holds a bit for each of the 8 neighbors of that texel, from the upper left along the rows, that the texel there leads back "
                         "to, 0 for one of another tile, so matter passed between such a pair is neither made nor lost. Count gives how many rows there are, also past the capacity") mesh_status
mesh_atlas_continue(const mesh_atlas* atlas,
    const mesh_window* window,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_continuation* _Nullable continuations,
    uint32_t* _Nullable mutual,
    size_t capacity,
    size_t* count);

[[gnu::nothrow]] void mesh_atlas_destroy(mesh_atlas* _Nullable atlas);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
