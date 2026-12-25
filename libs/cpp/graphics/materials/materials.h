#pragma once

#include <stddef.h>

#include "../imaging/relief/weathering.h"
#include "../scheduling/pace.h"
#include "../shading/parameter.h"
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
    material_status_stalled MEANING("A command ran past the patience of its pace and still holds the GPU. Every later call returns this too. It frees the caller and not the screen, and ending the process may not free the GPU")
} material_status;

typedef struct material_error material_error;

typedef struct material_library material_library;

typedef struct material_program material_program;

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

typedef struct material_preset {
    const char* name;
    const void* record;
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
} material_node;

typedef struct material_graph {
    const material_node* nodes MEANING("Stages in order, the last one making the finished surface");
    size_t count;
    size_t formed MEANING("Node whose surface the relief passes read and erosion lowers, so nodes after it weather it, 0 for the last");
} material_graph;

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
} material_domain;

typedef struct material_environment {
    void* _Nullable sky MEANING("Bent normal and visibility of the sky, null to measure them within sky_radius");
    void* _Nullable curvature MEANING("Largest and smallest convexity in 1/m, null to measure them within curvature_radius");
    void* _Nullable ground MEANING("Bed, loose matter and water in meters, null to erode the surface by weathering");
    void* _Nullable runoff MEANING("Direction and amount of water leaving a texel");
    void* _Nullable regions MEANING("Integer texture naming the region of each texel");
    void* _Nullable hardness MEANING("Resistance to erosion from 0 to 1, null for a surface that wears freely");
    void* _Nullable supply MEANING("Share of the rain and of the falling matter each texel receives, null for all of it");
    const Relief_weathering* _Nullable weathering MEANING("Rates of erosion and deposition, null for a sheltered surface");
    uint32_t weathering_steps MEANING("Texels water travels at each scale");
    float sky_radius PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance at which relief still hides the sky, 0 for an open one");
    float curvature_radius PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Size of the features convexity describes, 0 for a flat surface");
    uint32_t sky_slices MEANING("Directions the horizon is searched in");
    uint32_t sky_steps MEANING("Distances searched along each direction");
    uint32_t reserved;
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

[[gnu::nothrow]] void material_error_destroy(const material_error* _Nullable error);

// --- [LIBRARY]

[[gnu::nothrow]] MEANING("Opens shader libraries built from the headers of this package. archives names a folder of compiled pipelines the package owns, null to compile them each time") material_status material_library_open(uint64_t interface_digest,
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

[[gnu::nothrow]] MEANING("Adds a bake to the caller's MTLComputeCommandEncoder of serial dispatch. Refuses a material no bake has timed, and a domain longer than one command of the pace, naming the texels that fit") material_status material_program_encode(
    material_program* program, void* encoder, const material_bake* bake, const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] material_status material_program_sample(material_program* program,
    const packed_float3* points,
    size_t count,
    float footprint,
    material_property property,
    packed_float4* values,
    const material_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void material_program_destroy(material_program* _Nullable program);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
