#pragma once

#include <stddef.h>

#include "../imaging/relief/conversion.h"
#include "../imaging/relief/exposure.h"
#include "../imaging/relief/regions.h"
#include "../imaging/relief/transport.h"
#include "../imaging/relief/weathering.h"
#include "../scheduling/pace.h"
#include "../shading/parameter.h"
#include "../shading/primitives.h"
#include "../shading/sampling.h"
#include "bake.h"
#include "program.h"
#include "stage.h"
#include "texel.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_status : uint32_t {
    material_status_done,
    material_status_failed,
    material_status_invalid,
    material_status_unsupported,
    material_status_missing,
    material_status_out_of_memory,
    material_status_stalled MEANING(
        "A command ran past the patience of its pace and still holds the GPU. Every later call returns this too. It frees the caller and not the screen, and ending the process may not free the GPU")
} material_status;

typedef struct material_error material_error;

typedef struct material_library material_library;

typedef struct material_program material_program;

typedef struct material_design material_design;

// --- [LISTING]

typedef struct material_case {
    const char* name;
    uint32_t value;
    uint32_t reserved;
} material_case;

typedef struct material_parameter {
    const char* path;
    const char* meaning;
    const char* code MEANING("Unit in the Unified Code for Units of Measure");
    parameter_unit unit;
    material_scalar scalar;
    uint32_t offset;
    uint32_t lanes;
    float least;
    float most;
    float usual_least;
    float usual_most;
    const material_case* cases;
    size_t case_count;
    uint32_t color MEANING("1 where the first 3 lanes are a color in linear Rec.709");
    uint32_t reserved;
} material_parameter;

typedef struct material_entry {
    const char* place MEANING("Entry of an array of records, as veins[0]");
    const char* name MEANING("What the preset calls it");
} material_entry;

typedef struct material_preset {
    const char* name;
    const void* record;
    const material_entry* entries;
    size_t entry_count;
} material_preset;

typedef struct material_member {
    const char* path MEANING("Place inside the record");
    const char* part MEANING("Name of the record that sits there");
    uint32_t offset;
    uint32_t reserved;
} material_member;

typedef struct material_stage {
    const char* name;
    size_t size;
    const material_parameter* parameters;
    size_t parameter_count;
    const material_preset* presets;
    size_t preset_count;
    const material_member* members MEANING("Records this one is made of, at any depth");
    size_t member_count;
    material_role role;
    uint32_t surfaces MEANING("Surfaces it takes, 0 for a part");
    float width MEANING("Meters a picture spans to show it, 0 for a part");
    uint32_t reserved;
} material_stage;

typedef struct material_channel {
    const char* name;
    const char* exchange MEANING("Name of the property in files, the term of OpenPBR where it has one");
    const char* meaning;
    const char* code MEANING("Unit in the Unified Code for Units of Measure");
    material_property property;
    parameter_unit unit;
    uint32_t lanes;
    uint32_t color MEANING("1 where the first 3 lanes are a color in linear Rec.709");
    float least;
    float most;
    packed_float4 unformed MEANING("Value where no stage touched the surface");
} material_channel;

typedef struct material_shaders {
    const char* _Nullable path;
    const void* _Nullable bytes;
    size_t size;
    const char* _Nullable listing;
    size_t listing_size;
} material_shaders;

typedef struct material_usage {
    double longest MEANING("Seconds of the longest command since the library opened");
    double seconds MEANING("Seconds of all commands");
    uint64_t peak MEANING("Bytes the largest command kept resident");
} material_usage;

// --- [GRAPH]

typedef struct material_node {
    const char* stage MEANING("Name of the stage in an opened shader library");
    const void* record MEANING("Controls of the stage");
    size_t size;
    const material_varying* _Nullable varying MEANING("Controls that follow a field over the surface");
    size_t varying_count;
    uint32_t before MEANING("Node that made the surface this stage takes, counted from 1, 0 for one no stage touched");
    uint32_t second MEANING("Node that made the surface a mixture or layer adds, 0 for a stage of one surface");
    const char* _Nullable base MEANING("Preset the record started from");
    const char* _Nullable name MEANING("What a design calls the surface this stage makes");
    const material_entry* _Nullable entries MEANING("Names of the entries of its arrays, null for those of its base");
    size_t entry_count;
} material_node;

typedef struct material_graph {
    const material_node* nodes MEANING("Stages in order, the last one making the finished surface, none leaving it untouched");
    size_t count;
    size_t formed MEANING("Node whose surface the relief passes read and erosion lowers, so nodes after it weather it, 0 for the last");
} material_graph;

// --- [DESIGN]

typedef struct material_image {
    const char* path MEANING("Path of the image as the design states it");
    size_t node MEANING("Index of the node whose control follows it");
    size_t varying MEANING("Index of that control in the varying controls of the node");
} material_image;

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
    uint32_t padding PARAMETER(parameter_unit_one, 0, 32767, "Texels the planes carry the edge of each chart past the coverage of positions, in every plane but coverage itself, 0 for none")
        USUAL(0, 32);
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
    void* _Nullable sky MEANING("Bent normal and visibility of the sky");
    void* _Nullable curvature MEANING("Largest and smallest convexity in 1/m at every size");
    void* _Nullable ground MEANING("Bed, loose matter and water in meters");
    void* _Nullable runoff MEANING("Direction and amount of water leaving a texel");
    void* _Nullable regions MEANING("Integer texture naming the region of each texel");
    void* _Nullable hardness MEANING("Resistance to erosion from 0 to 1, null for a surface that wears freely");
    void* _Nullable supply MEANING("Share of the rain and of the falling matter each texel receives, null for all of it");
} material_given;

typedef struct material_passes {
    const Relief_relaxation* _Nullable relaxation MEANING("Passes over the heights found from normals, null for 8 of 0.8");
    const Relief_exposure* _Nullable exposure MEANING("Search for the sky, null for an open one. A radius of 0 is a sixteenth of the shorter side, counts of 0 are 8");
    const Relief_weathering* _Nullable weathering MEANING("Erosion and deposition, null for a sheltered surface");
    const material_wash* _Nullable wash MEANING("Matter water carries down the relief, read as the property washed");
    const material_grouping* _Nullable grouping MEANING("Areas that become regions, null for none");
    const material_outline* _Nullable outline MEANING("Drawn units every stage finds as units of its own, null for none");
    float finest PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Size of the finest features weathering tells apart, followed by three sizes of 4 times the last each, 0 for a flat surface");
    uint32_t reserved;
} material_passes;

typedef struct material_environment {
    material_given given MEANING("What the caller holds already. A picture given takes the place of its pass");
    material_passes passes MEANING("What the bake finds from the relief");
} material_environment;

typedef struct material_plane {
    void* texture MEANING("Texture of the size of the domain, in any format compute shaders write, that no other queue uses during the bake");
    material_property property;
    float least MEANING("Value the format's 0 stands for");
    float most MEANING("Value the format's 1 stands for, equal to least to store the value itself");
    uint32_t reserved;
} material_plane;

typedef struct material_bake {
    material_domain domain;
    material_environment environment;
    const material_plane* _Nullable planes;
    size_t plane_count;
    void* _Nullable rows MEANING("Array texture receiving rows of material_texel, one slice for each bit set in row_mask");
    uint32_t row_mask;
    scheduling_pace pace;
} material_bake;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] uint64_t material_interface_digest();

[[gnu::nothrow]] const char* material_error_message_read(const material_error* _Nullable error);

[[gnu::nothrow]] MEANING("Place of a design the error speaks of, as formed[0].joint.depth, empty where it speaks of none") const char* material_error_place_read(const material_error* _Nullable error);

[[gnu::nothrow]] void material_error_destroy(const material_error* _Nullable error);

// --- [LIBRARY]

[[gnu::nothrow]] MEANING(
    "Opens shader libraries built from the headers of this package. archives names a folder of compiled pipelines the package owns, null to compile them each time") material_status
    material_library_open(uint64_t interface_digest,
        void* device,
        const material_shaders* shaders,
        size_t count,
        const char* _Nullable archives,
        material_library* _Nullable* _Nonnull library,
        const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] size_t material_library_stages_read(const material_library* library, const material_stage* _Nullable* _Nonnull stages);

[[gnu::nothrow]] MEANING("Records stages are made of, with the presets of each") size_t material_library_parts_read(const material_library* library, const material_stage* _Nullable* _Nonnull parts);

[[gnu::nothrow]] size_t material_library_channels_read(const material_library* library, const material_channel* _Nullable* _Nonnull channels);

[[gnu::nothrow]] material_usage material_library_usage_read(const material_library* library);

[[gnu::nothrow]] void material_library_destroy(material_library* _Nullable library);

// --- [PROGRAM]

[[gnu::nothrow]] material_status material_program_create(
    material_library* library, const material_graph* graph, material_program* _Nullable* _Nonnull program, const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] const material_graph* material_program_graph_read(const material_program* program);

[[gnu::nothrow]] material_status material_program_bake(material_program* program, const material_bake* bake, const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING(
    "Adds a bake to the caller's MTLComputeCommandEncoder of serial dispatch. Refuses a material no bake has timed, and a domain longer than one command of the pace, naming the texels that fit")
    material_status material_program_encode(material_program* program, void* encoder, const material_bake* bake, const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] material_status material_program_sample(
    material_program* program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void material_program_destroy(material_program* _Nullable program);

// --- [DESIGN]

[[gnu::nothrow]] MEANING("Reads a design from its JSON text. The library must outlive it. Nothing here or in the calls below touches the GPU") material_status
    material_design_read(const material_library* library, const char* text, size_t size, material_design* _Nullable* _Nonnull design, const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Makes a design of a graph built in code. images names the files of the textures its fields follow. A node without a base is written without one") material_status
    material_design_create(const material_library* library,
        const material_graph* graph,
        const material_image* _Nullable images,
        size_t count,
        material_design* _Nullable* _Nonnull design,
        const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING(
    "Makes the design with one place changed, keeping the textures of images whose path stays. value is JSON in the grammar of the design, null to return the place to its base") material_status
    material_design_edit(const material_design* design, const char* place, const char* _Nullable value, material_design* _Nullable* _Nonnull changed, const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Graph of the design, which lives as long as it") const material_graph* material_design_graph_read(const material_design* design);

[[gnu::nothrow]] MEANING("Text that states every value. Reading it and writing it again gives the same bytes") const char* material_design_text_read(const material_design* design);

[[gnu::nothrow]] MEANING("Place of a node in the text, as formed[1].with[0], empty where the finished surface does not use it") const
    char* material_design_place_read(const material_design* design, size_t node);

[[gnu::nothrow]] size_t material_design_images_read(const material_design* design, const material_image* _Nullable* _Nonnull images);

[[gnu::nothrow]] MEANING(
    "Gives an image its texture, which the design retains. A design changes through this call alone, so any thread may read it once its images are set") void material_design_image_set(material_design*
                                                                                                                                                                                            design,
    size_t image,
    void* _Nullable texture);

[[gnu::nothrow]] void material_design_destroy(material_design* _Nullable design);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
