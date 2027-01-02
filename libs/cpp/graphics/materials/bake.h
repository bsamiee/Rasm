#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/kernel.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/padding.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/layouts/drawn.h"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"

#include "design.h"
#include "texel.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_threshold {
    float color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least distance in Oklab a person sees between two colors, of the body or of any layer by its share, 0 for the usual one")
        USUAL(0.01F, 0.05F);
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least change a person sees in a perceptual roughness or in its direction, 0 for the usual one") USUAL(0.02F, 0.1F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least change a person sees in the rise of the outermost surface, a step in height counted over one texel, 0 for the usual one")
        USUAL(0.01F, 0.1F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least change a person sees in the share matter covers, or in the depth of a layer as a share of it, 0 for the usual one") USUAL(0.01F, 0.1F);
    float gain PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Times a change is taken. A control moved by a twentieth of its range takes 20 to stand for the whole range, 0 for once")
        USUAL(1.0F, 100.0F);
} material_threshold;

typedef struct material_difference {
    float greatest MEANING("Greatest difference, in steps a person just sees");
    uint32_t marked MEANING("Texels that differ by such a step or more");
    uint32_t covered MEANING("Texels the surface covers");
    shading_kernel_origin low MEANING("First column and row of the marked texels");
    shading_kernel_origin high MEANING("Column and row past the last of them, 0 where none is marked");
} material_difference;

static_assert(sizeof(material_threshold) == 20U && sizeof(material_difference) == 28U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct REFERENCE SENDABLE material_bake material_bake;

// --- [DOMAIN]

typedef struct material_placement {
    packed_float3 origin MEANING("Point of the material in meters under the first corner of the domain");
    float texel PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Width of a texel, 0 where positions state it");
    packed_quaternion turn MEANING("Rotation from the domain into the material, all 0 for none");
} material_placement;

typedef struct material_domain {
    material_placement placement;
    METAL_OBJECT(MTLTexture)
    _Nullable positions MEANING("Texture of points in meters with coverage in alpha, null for a plane. Past the border of a chart it can hold the point the surface goes on at with an alpha "
                                "below 0. That texel is formed too "
                                "and reports a coverage of 0, so both sides of a seam agree near and far");
    METAL_OBJECT(MTLTexture)
    _Nullable charts MEANING("Integer texture numbering the chart of each texel, null where all texels join. A texel past a border has the number of the chart it lies past, so only the coverage in "
                             "positions tells whether a chart covers it. The top bit, 0x80000000, is set where the picture of a chart lies mirrored over the surface, seen from outside in the "
                             "right-handed coordinates of positions, and tells the bake which side is out. mesh_sites_read sets it for the shape, so a host that states positions of a "
                             "placement whose frame mirrors turns it over");
    METAL_OBJECT(MTLTexture) _Nullable slots MEANING("Integer texture naming the material of each texel, so several programs share one texture of positions. Null forms every covered texel");
    const imaging_continuation* _Nullable continuations
        MEANING("Where the surface goes on past the border of each chart, the rows of mesh_atlas_continue, copied when the bake is made. The water of a storm and all it carries then run on there. "
                "Null ends them at the border");
    size_t continuation_count;
    uint32_t width;
    uint32_t height;
    shading_texture_wrap across MEANING("What lies past the left and right edges, periodic for a tile");
    shading_texture_wrap down MEANING("What lies past the top and bottom edges, periodic for a tile");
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
    METAL_OBJECT(MTLTexture) _Nullable mask MEANING("Picture of drawn units, as slabs, cobbles or letters, in the size of the domain");
    const material_drawing* _Nullable drawing MEANING("Outlines of the units and a row for each, copied when the bake is made. Exactly one of mask and drawing is given");
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the mask");
    float level PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Coverage at the edge, 0 for one half");
    uint32_t diagonal MEANING("1 to join texels that touch at a corner");
    uint32_t capacity MEANING("Most units, 0 for one in every 16 texels");
    imaging_region_stock stock MEANING("Where in the raw block each unit is cut from, and how it is laid");
} material_outline;

typedef struct material_wash {
    material_property property MEANING("What water carries off, as oxide or deposit, taken from the surface the relief passes read");
    uint32_t lane PARAMETER(parameter_unit_one, 0, 3, "Lane of that property");
    imaging_relief_downslope slope;
    imaging_relief_transport path;
} material_wash;

typedef struct material_lane {
    material_property property;
    uint32_t lane PARAMETER(parameter_unit_one, 0, 3, "Lane of that property. The first lane of an identity gives its whole number in an integer texture");
    float least MEANING("Value the format's 0 stands for");
    float most MEANING("Value the format's 1 stands for. Equal to least to store the value itself, less than least to invert it");
} material_lane;

typedef enum __attribute__((enum_extensibility(closed))) material_supply_basis : uint32_t {
    material_supply_basis_finished
    MEANING("The surface as its maker leaves it. It holds from the start and once more where the forming ends, before any wear, so a scanned color lies on what the stages laid and a "
            "height is the face itself, cut or filled to it. Where it covers everything, the bake measures nothing of that property"),
    material_supply_basis_object MEANING("The object alone, known before the first stage, which goes on from it: a height starts the relief, openness to the sky is multiplied and curvature added")
} material_supply_basis;

typedef struct material_supply {
    METAL_OBJECT(MTLTexture) texture MEANING("What is known of the surface, spanning the domain at a size of its own. Where it holds no number, or 0 for a name, nothing is known");
    material_lane lanes
        MEANING("Lanes of the stored properties each channel holds. A lane of coverage is the share of the place the others hold on, whose values go on past it. geometry_normal is a normal "
                "map alone, y up, whose heights are found where no supply gives a height. A region, an element, a lot or another name is a whole number of an unsigned texture")[4];
    uint32_t lane_count MEANING("Channels stated, 0 for every lane of the property the first one names, in its range");
    float radius PARAMETER(parameter_unit_meter,
        0.0F,
        INFINITY,
        "Radius a convexity or a sky was measured within, 0 for no size. A stage or field that asks for a size between two of one property reads between them, past the last "
        "it reads the last, and weather meets the widest sky. Of one size, a later supply lies over an earlier one where it covers");
    material_supply_basis basis;
    uint32_t reserved;
} material_supply;

typedef struct material_passes {
    const uint32_t* _Nullable cycles MEANING("Cycles that settle heights found from normals, null for 2 and 0 for what the slopes add up to");
    const imaging_relief_sky_view* _Nullable exposure
        MEANING("Search for the sky. A radius of 0 is a sixteenth of the width the program shows itself at, counts of 0 are 8. Null searches with those values "
                "where a plane or row reads the sky and nowhere else");
    const imaging_relief_erosion* _Nullable weathering MEANING("Erosion and deposition, null for a sheltered surface");
    const material_wash* _Nullable wash MEANING("Matter water carries down the relief, read as the property washed");
    const material_grouping* _Nullable grouping MEANING("Areas that become regions, null for none");
    const material_outline* _Nullable outline MEANING("Drawn units every stage finds as units of its own, null for none");
    float finest PARAMETER(parameter_unit_meter,
        0.0F,
        1.0F,
        "Smallest edge or crevice that wears or gathers dirt by itself, followed by three sizes of 4 times the last each. 0 takes a 1,024th of the width the program shows itself at where a plane or "
        "row reads convexity and measures none elsewhere") USUAL(0.0002F, 0.01F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Way water carries deposited coverage until 1/e is left. Zero leaves it in place");
} material_passes;

typedef struct material_environment {
    const material_supply* _Nullable supplies
        MEANING("What is known of the surface, at most 32, which every stage and field reads as it reads what a stage left. A storm run elsewhere is the finished "
                "height, loose, water, washed and runoff it left");
    size_t supply_count;
    material_passes passes MEANING("What the bake finds from the relief");
} material_environment;

// --- [OUTPUTS]

typedef struct material_plane {
    METAL_OBJECT(MTLTexture) texture MEANING("Texture of the output size, in any format compute shaders write, that no other queue uses during the bake");
    material_lane lanes MEANING("What each channel holds. Channels past them hold 0, and 1 in alpha")[4];
    uint32_t lane_count MEANING("Channels stated, 0 for every lane of the property the first one names, in its range");
    uint32_t reserved;
    const shading_viewing_lamp* _Nullable light MEANING("Lamp its colors are seen under, null for daylight. Light the surface gives off keeps its color");
} material_plane;

typedef struct material_window {
    const material_plane* _Nullable planes;
    size_t plane_count;
    METAL_OBJECT(MTLTexture) _Nullable rows MEANING("Array texture receiving rows of material_texel, one slice for each bit set in row_mask");
    uint64_t row_mask;
    shading_kernel_origin first MEANING("First source texel of the window. The rows and every plane have the same output width and height");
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

// --- [VALUES] --------------------------------------------------------------------------

PRESET(material_threshold, seen) = {.color = 0.02F, .gloss = 0.05F, .slope = 0.02F, .share = 0.02F, .gain = 1.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Light given off by a fluorescent body in unit daylight, in linear Rec.709") packed_float3 material_daylight_read(const shading_surface_properties* surface);

[[gnu::nothrow]] MEANING("Response to a thermal lamp in kelvin, or daylight filtered to its color at zero. For each linear Rec.709 color, yield and band in micrometers, gives the gain per lamp "
                         "primary. The seven columns that follow give the colors of primaries and metamers at unit luminance") void
material_lamp_response(float temperature, size_t count, const float* bodies, float* gains, float* colors);

[[gnu::nothrow]]
MEANING("Folds layers of each texel into its color, its highlight and its slope as material_layers_taken does, for a set of pictures without one for them. A fluorescent layer it folds "
        "gives off its light in unit daylight") void
material_layers_fold(material_texel* _Nullable texels,
    size_t count,
    packed_float4 taken MEANING("Share folded of the coat, the light under the surface, the light through it and fluorescence, 1 for a layer without a picture and 0 for one with its own"),
    bool joined MEANING("Takes the haze into the highlight"));

[[gnu::nothrow]]
MEANING("Repeating domain a program is usually baked on: square texels, an eighth of the shorter side to cut over, a fourth of that to blend over, and every spacing free to close it") material_domain
material_program_domain_read(const material_program* program, float width MEANING("Meters the domain spans, 0 for the width the program shows itself at"), uint32_t columns, uint32_t rows);

[[gnu::nothrow]] MEANING("Radii in meters a program reads the convexity within, the least first, so a host measures an object at those alone. Gives how many there are, also past the capacity") size_t
material_program_radii_read(const material_program* program, float* _Nullable radii, size_t capacity);

[[gnu::nothrow]] MEANING("Plans the parts of a domain and forms nothing yet. The bake owns the program its instance makes, with its backing and every texture it was given, and copies the rest, so "
                         "the program handle and all records can go when the call returns. Textures the instance displaced stay with it, for comparisons alone, until an edit replaces them. "
                         "Its calls can come from any thread, one at a time") scheduling_status
material_bake_create(material_program* program,
    const material_instance* _Nullable instance MEANING("Pictures and fields of this surface alone, null for those of the program"),
    const material_domain* domain,
    const material_environment* _Nullable environment,
    float memory MEANING("Share of the device's free memory the bake may hold, 0 for a quarter"),
    scheduling_pace pace,
    material_bake* _Nullable* _Nonnull bake,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("What a write will hold and how long it takes. The one call that can run beside another on the same bake") material_cost material_bake_cost_read(const material_bake* bake);

[[gnu::nothrow]]
MEANING("Goes on with an edited program or instance, or with surroundings measured anew, owned and copied as in bake_create. What the stages before the first change found stays as long as it "
        "fits. New surroundings leave the relief a maker formed, up to the first stage of wear. An unfinished window ends") scheduling_status
material_bake_edit(material_bake* bake,
    material_program* program,
    const material_instance* _Nullable instance,
    const material_environment* _Nullable environment MEANING("Null keeps the surroundings it has"),
    void* _Nullable* _Nullable error);

[[gnu::nothrow]]
MEANING("Finds which rows vary over the domain and between which values, so a caller stores no others. The finished surface stays for the next write as long as it fits") scheduling_status
material_bake_measure(material_bake* bake,
    uint64_t row_mask MEANING("Rows a caller may store, 0 for all. The sky and the convexity are measured only where their rows are asked for"),
    uint32_t parts MEANING("Most parts to form before returning, 0 for all"),
    const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"),
    double* _Nullable share MEANING("Share done, written as it advances, 1 once the measure is whole"),
    material_measure* measure MEANING("Written once the share is 1"),
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Goes on with the window of the last call where it states the same outputs, or starts another. A call that was stopped has let go of every texture, and the next one goes on "
                         "where it stopped. After any other failure the next call starts its window over") scheduling_status
material_bake_write(material_bake* bake,
    const material_window* window,
    METAL_OBJECT(MTLCommandBuffer) _Nullable commands MEANING("Open MTLCommandBuffer that takes the whole window, null to run it. Every stage must have run before and the window fit the pace"),
    uint32_t parts MEANING("Most parts to write before returning, 0 for all"),
    const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"),
    double* _Nullable share MEANING("Share of the window done, written as it advances"),
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Forms the domain with two programs and finds where a person sees them differ. Both are closed along the cuts of the bake, so a repeating tile differs only where its "
                         "material does. The bake goes on with its own program. An unfinished window ends, and a call that was stopped starts over") scheduling_status
material_bake_compare(material_bake* bake,
    material_program* other MEANING("Program of the same library to form beside that of the bake"),
    const material_instance* _Nullable instance MEANING("Pictures, fields and numbers of the other surface alone, null for those of its program"),
    const material_threshold* _Nullable least MEANING("Null for the usual one"),
    METAL_OBJECT(MTLTexture) difference
    MEANING("Texture of the size of the domain, in any floating point format compute shaders write. Its first channel takes the change in steps a person just sees"),
    const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"),
    double* _Nullable share MEANING("Share done, written as it advances"),
    material_difference* found,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Releases the bake and any unfinished window") void material_bake_destroy(material_bake* _Nullable bake);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
