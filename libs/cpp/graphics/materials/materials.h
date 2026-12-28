#pragma once

#include <stddef.h>

#include "bake.h"
#include "design.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/imaging/relief/transport.h"
#include "graphics/scheduling/pace.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "library.h"
#include "program.h"
#include "stage.h"
#include "texel.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [BAKING]

typedef struct material_domain {
    material_placement placement;
    void* _Nullable positions MEANING("Texture of points in meters with coverage in alpha, null for a plane");
    void* _Nullable charts MEANING("Integer texture naming the chart of each texel, null where all texels join");
    uint32_t width;
    uint32_t height;
    metal_wrap_mode_code across MEANING("What lies past the left and right edges, periodic for a tile");
    metal_wrap_mode_code down MEANING("What lies past the top and bottom edges, periodic for a tile");
    float overlap MEANING("Meters over which a tile may cut from one end of the surface to the other, 0 where every stage repeats by itself");
    float feather MEANING("Meters the surfaces blend over along that cut");
    uint32_t padding PARAMETER(parameter_unit_one, 0, 32767, "Output texels to extend covered chart values within the window in every plane except coverage, 0 for none") USUAL(0, 32);
    uint32_t reserved;
} material_domain;

typedef struct material_grouping {
    material_property property MEANING("Property whose connected areas become regions");
    uint32_t lane PARAMETER(parameter_unit_one, 0, 3, "Lane of that property");
    float low MEANING("Least value inside a region");
    float high MEANING("Greatest value inside a region");
    float step MEANING("Greatest difference between joined neighbors, 0 for no limit");
    uint32_t diagonal MEANING("1 to join texels that touch at a corner");
    uint32_t capacity MEANING("Most regions, 0 for one in every 16 texels. Texels of later ones lie in none");
} material_grouping;

typedef struct material_outline {
    void* _Nullable mask MEANING("Picture of drawn units, as slabs, cobbles or letters, in the size of the domain");
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the mask");
    float level PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Coverage at the edge, 0 for one half");
    uint32_t diagonal MEANING("1 to join texels that touch at a corner");
    uint32_t capacity MEANING("Most units, 0 for one in every 16 texels");
    Region_stock stock MEANING("Where in the raw block each unit is cut from, and how it is laid");
} material_outline;

typedef struct material_wash {
    material_property property MEANING("What water carries off, as oxide or deposit, taken from the surface the relief passes read");
    uint32_t lane PARAMETER(parameter_unit_one, 0, 3, "Lane of that property");
    Relief_downslope slope;
    Relief_transport path;
} material_wash;

typedef struct material_given {
    void* _Nullable relief MEANING("Heights in meters the first stage starts from. A program without stages bakes them as they are");
    void* _Nullable normals MEANING("Normal map, y up, to find those heights from where relief is null");
    void* _Nullable sky MEANING("Absolute bent normal and sky visibility in place of the mesh and relief exposure at the formed surface");
    void* _Nullable curvature MEANING("Absolute largest and smallest convexity in 1/m at every size in place of the mesh and relief curvature at the formed surface");
    void* _Nullable ground MEANING("Bed, loose matter and water in meters");
    void* _Nullable runoff MEANING("Direction and amount of water leaving a texel");
    void* _Nullable regions MEANING("Integer texture naming the region of each texel");
    void* _Nullable hardness MEANING("Resistance to erosion from 0 to 1, null for a surface that wears freely");
    void* _Nullable supply MEANING("Share of the rain and of the falling matter each texel receives, null for all of it");
    void* _Nullable mesh MEANING(
        "Domain RGBA32Float. X and Y give the largest and smallest mesh convexity in 1/m, Z the open share of sky from 0 to 1, W reserved. Each relief measurement multiplies sky openness and "
        "adds mean curvature, combining curvature spreads in quadrature for unknown relative directions");
} material_given;

typedef struct material_passes {
    const Relief_relaxation* _Nullable relaxation MEANING("Passes over the heights found from normals, null for 8 of 0.8");
    const Relief_sky_view* _Nullable exposure MEANING("Search for the sky, null for an open one. A radius of 0 is a sixteenth of the shorter side, counts of 0 are 8");
    const Relief_erosion* _Nullable weathering MEANING("Erosion and deposition, null for a sheltered surface");
    const material_wash* _Nullable wash MEANING("Matter water carries down the relief, read as the property washed");
    const material_grouping* _Nullable grouping MEANING("Areas that become regions, null for none");
    const material_outline* _Nullable outline MEANING("Drawn units every stage finds as units of its own, null for none");
    float finest PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Size of the finest features weathering tells apart, followed by three sizes of 4 times the last each, 0 for a flat surface");
    uint32_t reserved;
} material_passes;

typedef struct material_environment {
    material_given given MEANING("Starting relief, mesh surroundings, weather inputs and replacements for individual passes");
    material_passes passes MEANING("What the bake finds from the relief");
} material_environment;

typedef struct material_plane {
    void* texture MEANING("Texture of the output size, in any format compute shaders write, that no other queue uses during the bake");
    material_property property;
    float least MEANING("Value the format's 0 stands for");
    float most MEANING("Value the format's 1 stands for, equal to least to store the value itself");
    uint32_t reserved;
} material_plane;

typedef struct material_bake {
    material_domain domain MEANING("Full source grid for placement, surroundings and weathering, including texels outside the output window");
    material_environment environment;
    const material_plane* _Nullable planes;
    size_t plane_count;
    void* _Nullable rows MEANING("Array texture receiving rows of material_texel, one slice for each bit set in row_mask");
    uint64_t row_mask;
    scheduling_pace pace;
    metal_grid_origin first MEANING("First source texel of the window. The rows and every plane have the same output width and height");
    uint32_t reduction MEANING("Source texels per side of each output texel, 0 or 1 for native size. Each square must fit inside the domain and the device's working memory");
} material_bake;

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_PROGRAM_OPERATIONS(OPERATION) \
    OPERATION(program_graph_read, const material_graph* _Nonnull, (const material_program* program)) \
    OPERATION(program_bake, material_status, (material_program * program, const material_bake* bake, const material_error* _Nullable* _Nullable error)) \
    OPERATION(program_encode, \
        material_status, \
        (material_program * program, void* command_buffer, const material_bake* bake, const material_error* _Nullable* _Nullable error), \
        MEANING("Opens and ends a serial compute encoder on the supplied MTLCommandBuffer for a timed bake that fits its pace. The caller commits the buffer")) \
    OPERATION(program_sample, \
        material_status, \
        (material_program * program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, const material_error* _Nullable* _Nullable error), \
        MEANING("Samples isolated metric points. Fields that need a raster domain or measured relief use material_program_bake")) \
    OPERATION(program_destroy, void, (material_program* _Nullable program))

MATERIAL_PROGRAM_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
