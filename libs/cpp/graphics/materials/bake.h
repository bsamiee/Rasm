#pragma once

#include <stddef.h>

#include "design.h"
#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/imaging/relief/transport.h"
#include "graphics/scheduling/pace.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "layouts/drawn.h"
#include "library.h"
#include "texel.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_bake material_bake;

// --- [DOMAIN]

typedef struct material_placement {
    packed_float3 origin MEANING("Point of the material in meters under the first corner of the domain");
    float texel PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Width of a texel, 0 where positions state it");
    metal_packed_quaternion turn MEANING("Rotation from the domain into the material, all 0 for none");
} material_placement;

typedef struct material_domain {
    material_placement placement;
    void* _Nullable positions MEANING("Texture of points in meters with coverage in alpha, null for a plane. Past the border of a chart it can hold the point the surface goes on at with an alpha "
                                      "below 0. That texel is formed too "
                                      "and reports a coverage of 0, so both sides of a seam agree near and far");
    void* _Nullable charts
        MEANING("Integer texture numbering the chart of each texel, null where all texels join. A texel past a border has the number of the chart it lies past, so only the coverage in "
                "positions tells whether a chart covers it. The top bit, 0x80000000, is set where the picture of a chart lies mirrored over the surface, seen from outside in the "
                "right-handed coordinates of positions, and tells the bake which side is out. mesh_atlas_sites_read sets it for the shape, so a host that states positions of a "
                "placement whose frame mirrors turns it over");
    void* _Nullable slots MEANING("Integer texture naming the material of each texel, so several programs share one texture of positions. Null forms every covered texel");
    uint32_t width;
    uint32_t height;
    metal_wrap_mode_code across MEANING("What lies past the left and right edges, periodic for a tile");
    metal_wrap_mode_code down MEANING("What lies past the top and bottom edges, periodic for a tile");
    float overlap MEANING("Meters over which a tile may cut from one end of the surface to the other, 0 where every stage repeats by itself");
    float feather MEANING("Meters the surfaces blend over along that cut");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most a regular spacing may change by to close a repeating tile. A pattern past it keeps its spacing and the tile is cut there")
        USUAL(0.0F, 0.1F);
    uint32_t padding PARAMETER(parameter_unit_one,
        0,
        32767,
        "Output texels every plane goes on past a chart with the nearest covered values, taken from the whole domain, so windows meet without a line. Coverage stays as it is. 0 for none")
        USUAL(0, 32);
    uint32_t slot PARAMETER(parameter_unit_one, 0U, 0xFFFFFFFFU, "Material of slots this bake forms. The others count as uncovered");
    uint32_t reserved;
} material_domain;

// --- [SURROUNDINGS]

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
    const material_drawing* _Nullable drawing MEANING("Outlines of the units and a row for each, copied when the bake is made. Exactly one of mask and drawing is given");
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
    void* _Nullable hardness MEANING("Hardness by which the bed resists erosion, Mohs over 10, null for that of the surface");
    void* _Nullable supply MEANING("Share of the rain and of the falling matter each texel receives, null for all of it");
    void* _Nullable mesh MEANING("RGBA32Float. X and Y give the largest and smallest mesh convexity in 1/m, Z the open share of the sky before the face, 1 for a wall in the open, W reserved. "
                                 "Each relief measurement multiplies sky openness and "
                                 "adds mean curvature, combining curvature spreads in quadrature for unknown relative directions");
} material_given;

typedef struct material_passes {
    const Relief_relaxation* _Nullable relaxation MEANING("Passes over the heights found from normals, null for 8 of 0.8");
    const Relief_sky_view* _Nullable exposure MEANING("Search for the sky. A radius of 0 is a sixteenth of the width the program shows itself at, counts of 0 are 8. Null searches with those values "
                                                      "where a plane or row reads the sky and nowhere else");
    const Relief_erosion* _Nullable weathering MEANING("Erosion and deposition, null for a sheltered surface");
    const material_wash* _Nullable wash MEANING("Matter water carries down the relief, read as the property washed");
    const material_grouping* _Nullable grouping MEANING("Areas that become regions, null for none");
    const material_outline* _Nullable outline MEANING("Drawn units every stage finds as units of its own, null for none");
    float finest PARAMETER(parameter_unit_meter,
        0.0F,
        1.0F,
        "Smallest edge or crevice that wears or gathers dirt by itself, followed by three sizes of 4 times the last each. 0 takes a 1,024th of the width the program shows itself at where a plane or "
        "row reads convexity and measures none elsewhere") USUAL(0.0002F, 0.01F);
    uint32_t reserved;
} material_passes;

typedef struct material_environment {
    material_given given MEANING("Starting relief, mesh surroundings, weather inputs and replacements for individual passes. Each spans the domain at a size of its own");
    material_passes passes MEANING("What the bake finds from the relief");
} material_environment;

// --- [OUTPUTS]

typedef struct material_lane {
    material_property property;
    uint32_t lane PARAMETER(parameter_unit_one, 0, 3, "Lane of that property. The first lane of an identity gives its whole number in an integer texture");
    float least MEANING("Value the format's 0 stands for");
    float most MEANING("Value the format's 1 stands for. Equal to least to store the value itself, less than least to invert it");
} material_lane;

typedef struct material_plane {
    void* texture MEANING("Texture of the output size, in any format compute shaders write, that no other queue uses during the bake");
    material_lane lanes MEANING("What each channel holds. Channels past them hold 0, and 1 in alpha")[4];
    uint32_t lane_count MEANING("Channels stated, 0 for every lane of the property the first one names, in its range");
    uint32_t reserved;
    const Viewing_lamp* _Nullable light MEANING("Lamp its colors are seen under, null for daylight. Light the surface gives off keeps its color");
} material_plane;

typedef struct material_window {
    const material_plane* _Nullable planes;
    size_t plane_count;
    void* _Nullable rows MEANING("Array texture receiving rows of material_texel, one slice for each bit set in row_mask");
    uint64_t row_mask;
    metal_grid_origin first MEANING("First source texel of the window. The rows and every plane have the same output width and height");
    uint32_t reduction MEANING("Source texels per side of each output texel, 0 or 1 for native size. Each square must fit inside the domain and the working memory");
    uint32_t reserved;
} material_window;

typedef struct material_measure {
    material_texel least MEANING("Least value of every lane over the covered texels");
    material_texel most;
    uint64_t varying MEANING("Bit of every row that differs somewhere. Any other row is the same in least and most");
} material_measure;

typedef struct material_cost {
    uint64_t bytes MEANING("Most memory the bake holds beside its outputs, counted from the formats it allocates");
    uint64_t least MEANING("Memory it needs at the least, in its smallest parts");
    uint64_t allowed MEANING("Memory it may hold. It writes nothing while least is more");
    double seconds MEANING("Time a write of the whole domain takes at the pace of the bake, from what each stage took before. NaN until every stage has run once");
    uint32_t parts MEANING("Parts of the domain it writes one after another");
    uint32_t reserved;
} material_cost;

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_BAKE_OPERATIONS(OPERATION) \
    OPERATION(program_domain_read, \
        material_domain, \
        (const material_program* program, float width MEANING("Meters the domain spans, 0 for the width the program shows itself at"), uint32_t columns, uint32_t rows), \
        MEANING("Repeating domain a program is usually baked on: square texels, an eighth of the shorter side to cut over, a fourth of that to blend over, and every spacing free to close it")) \
    OPERATION(bake_create, \
        material_status, \
        (material_program * program, \
            const material_instance* _Nullable instance MEANING("Pictures and fields of this surface alone, null for those of the program"), \
            const material_domain* domain, \
            const material_environment* _Nullable environment, \
            float memory MEANING("Share of the device's free memory the bake may hold, 0 for a quarter"), \
            scheduling_pace pace, \
            material_bake* _Nullable* _Nonnull bake, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Plans the parts of a domain and forms nothing yet. The bake retains the program and every texture it was given and copies the rest, so all records can go when the call returns. " \
                "Its calls can come from any thread, one at a time")) \
    OPERATION(bake_cost_read, material_cost, (const material_bake* bake), MEANING("What a write will hold and how long it takes. The one call that can run beside another on the same bake")) \
    OPERATION(bake_edit, \
        material_status, \
        (material_bake * bake, material_program * program, const material_instance* _Nullable instance, const material_error* _Nullable* _Nullable error), \
        MEANING("Goes on with an edited program or instance, copied as in bake_create. What the stages before the first change found stays as long as it fits, and an unfinished window ends")) \
    OPERATION(bake_measure, \
        material_status, \
        (material_bake * bake, \
            uint64_t row_mask MEANING("Rows a caller may store, 0 for all. The sky and the convexity are measured only where their rows are asked for"), \
            uint32_t parts MEANING("Most parts to form before returning, 0 for all"), \
            const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"), \
            double* _Nullable share MEANING("Share done, written as it advances, 1 once the measure is whole"), \
            material_measure* measure MEANING("Written once the share is 1"), \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Finds which rows vary over the domain and between which values, so a caller stores no others. The finished surface stays for the next write as long as it fits")) \
    OPERATION(bake_write, \
        material_status, \
        (material_bake * bake, \
            const material_window* window, \
            void* _Nullable commands MEANING("Open MTLCommandBuffer that takes the whole window, null to run it. Every stage must have run before and the window fit the pace"), \
            uint32_t parts MEANING("Most parts to write before returning, 0 for all"), \
            const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"), \
            double* _Nullable share MEANING("Share of the window done, written as it advances"), \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Goes on with the window of the last call where it states the same outputs, or starts another. A call that was stopped has let go of every texture, and the next one goes on where " \
                "it stopped. After any other failure the next call starts its window over")) \
    OPERATION(bake_destroy, void, (material_bake* _Nullable bake))

MATERIAL_BAKE_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
