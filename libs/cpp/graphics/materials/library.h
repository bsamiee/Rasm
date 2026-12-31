#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/queue.h"
#include "stage.h"
#include "texel.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE SENDABLE material_library material_library;

typedef struct material_node material_node;

// --- [ERRORS]

typedef enum __attribute__((enum_extensibility(closed))) material_refusal : uint32_t {
    material_refusal_none,
    material_refusal_malformed MEANING("The text or the graph cannot be read"),
    material_refusal_absent MEANING("Nothing stands at the place"),
    material_refusal_unknown MEANING("A name nothing has, as a stage, preset, choice, field, chain, entry or surface"),
    material_refusal_unfit MEANING("Something of another kind stands or was written there"),
    material_refusal_outside MEANING("A number outside the limits the error states"),
    material_refusal_repeated MEANING("A name already taken"),
    material_refusal_circular MEANING("Fields or chains that wait for one another"),
    material_refusal_approved MEANING("A variant no edit changes while it is approved")
} material_refusal;

typedef struct material_diagnostic {
    material_refusal refusal MEANING("What an edit or a design got wrong, none for any other failure");
    uint32_t row MEANING("Row of the offending value, counted from one. Zero for a scalar");
    const char* message MEANING("What stands there and what fits");
    const char* place MEANING("Place in the design, empty where the error speaks of none");
    double least MEANING("Least value that fits, for a number outside its limits");
    double most;
    double value MEANING("Number outside the limits, or seconds since 1970 UTC when the variant was approved");
} material_diagnostic;

// --- [LISTING]

typedef enum __attribute__((enum_extensibility(closed))) material_parameter_kind : uint32_t {
    material_parameter_kind_number,
    material_parameter_kind_color MEANING("First 3 lanes in linear Rec.709"),
    material_parameter_kind_choice MEANING("One of its cases"),
    material_parameter_kind_entry MEANING("Number of an entry of the list that part names, counted from 1, 0 for none"),
    material_parameter_kind_surface MEANING("Number of the node whose surface is read, counted from 1, 0 for the surface of the stage that follows"),
    material_parameter_kind_field MEANING("Number of the field it reads, counted from 1, 0 for none"),
    material_parameter_kind_word MEANING("Word by its hash, one called name being the name of its entry"),
    material_parameter_kind_part MEANING("Record of its own"),
    material_parameter_kind_picture MEANING("field_picture_slot"),
    material_parameter_kind_guide MEANING("material_guide"),
    material_parameter_kind_response MEANING("field_response"),
    material_parameter_kind_rows MEANING("List of any length of one record")
} material_parameter_kind;

typedef enum __attribute__((flag_enum)) material_parameter_flags : uint32_t {
    material_parameter_flags_share MEANING("Weight among the entries of the list that holds the record") = 1U << 0U,
    material_parameter_flags_seed MEANING("Draw of a population, any number as good as another") = 1U << 1U,
    material_parameter_flags_piece MEANING("Read once for a whole piece") = 1U << 2U,
    material_parameter_flags_supplied MEANING("Filled by the operation, no control") = 1U << 3U,
    material_parameter_flags_combined MEANING("Cases that add up, any number of them at once") = 1U << 4U,
    material_parameter_flags_surface MEANING("Read once for the whole surface, as it lays a pattern across every piece. On a part, so is each number of it that is read once for a piece") = 1U << 5U,
    material_parameter_flags_own MEANING("Name an entry has where it states one itself and never from its preset, as what is stored beside a design finds the entry by it") = 1U << 6U,
    material_parameter_flags_spread MEANING("Standard deviation between pieces of the logarithm of color or tone, for which a design can name a measured color") = 1U << 7U
} material_parameter_flags;

typedef struct material_case {
    const char* name;
    int64_t value;
} material_case;

typedef struct material_parameter {
    const char* name;
    const char* title MEANING("What a person reads");
    const char* meaning;
    const char* subject MEANING("What it is about, as variation, joints, pattern, color, relief, light or age, empty to take the subject of what holds it");
    const char* code MEANING("Unit in the Unified Code for Units of Measure");
    const char* _Nullable part MEANING("Record of a part, of each row or of a response, or the list an entry comes from, by its place in the record or one around it");
    const material_case* _Nullable cases;
    size_t case_count;
    double least;
    double most;
    double usual_least;
    double usual_most;
    material_parameter_kind kind;
    parameter_unit unit;
    parameter_scalar scalar;
    uint32_t offset;
    uint32_t lanes;
    uint32_t count MEANING("Entries of an array, each after the one before, 0 for a single value");
    uint32_t flags MEANING("material_parameter_flags");
    uint32_t reserved;
} material_parameter;

typedef struct material_entry {
    const char* place
        MEANING("Record inside the stage, as veins[0], empty for the stage itself. Also a control that holds a word, as zones[0].rings[0].kind, and in a preset of a part one that names an entry of "
                "a list around the part");
    const char* _Nullable name MEANING("What a design or preset calls it");
    const char* _Nullable base MEANING("Preset it stands on");
    const char* _Nullable source MEANING("Where its values come from");
} material_entry;

typedef struct material_preset {
    const char* name;
    const char* title MEANING("What a person reads");
    const char* family MEANING("Group it is shown with, empty to take that of its stage");
    const char* _Nonnull const* _Nullable synonyms MEANING("Other words the trade has for it");
    size_t synonym_count;
    const char* _Nullable source MEANING("Evidence or context supplied with the preset");
    const material_node* node MEANING("The record as the preset gives it, with the controls that follow a field");
    const material_node* _Nullable fields MEANING("Fields its controls and guides follow, counted from 1");
    size_t field_count;
} material_preset;

typedef struct material_stage {
    const char* name;
    const char* title MEANING("What a person reads");
    const char* meaning;
    const char* family MEANING("Folder of the materials it belongs with");
    const char* subject MEANING("What its controls are about where they state no subject of their own");
    const char* _Nonnull const* _Nullable synonyms MEANING("Other words the trade has for it");
    size_t synonym_count;
    size_t size;
    const material_parameter* parameters MEANING("Members of the record in their order, parts among them");
    size_t parameter_count;
    const material_preset* presets MEANING("The first is the usual one");
    size_t preset_count;
    material_role role;
    uint32_t surfaces MEANING("Surfaces or fields it takes, 0 for a part or a field that takes none");
    uint32_t lanes MEANING("Lanes a field gives, 0 for a stage or part");
    float width MEANING("Meters a picture spans to show it, 0 for a part");
} material_stage;

typedef struct material_chain {
    const char* name;
    const char* title MEANING("What a person reads");
    const char* text MEANING("Design of the chain, as design_read takes it");
    const char* family MEANING("Folder of the materials it belongs with");
    const char* subject;
    const char* _Nullable source MEANING("Where its values come from");
    const char* _Nonnull const* _Nullable synonyms MEANING("Other words the trade has for it");
    size_t synonym_count;
    material_role role MEANING("Substance where one of its stages forms one, else that of its last stage");
    float width MEANING("Meters a picture spans to show it");
} material_chain;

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

typedef struct material_source {
    scheduling_shaders shaders;
    const char* _Nullable listing MEANING("Listing of the stages in these shaders, null to read the file beside them");
    size_t listing_size;
} material_source;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Verify the digest once before using this library. On failure a call can give its caller an owned error. Read and release it through this same library") scheduling_status
material_interface_verify(uint64_t digest);

[[gnu::nothrow]] MEANING("Reads a failure from this library. The texts last until material_error_destroy. On Metal the error is a retained NSError") material_diagnostic material_error_read(
    const void* error __attribute__((lifetimebound)));

[[gnu::nothrow]] MEANING("Releases the error returned to the caller by any failed operation of this library. Null does nothing") void material_error_destroy(void* _Nullable error);

[[gnu::nothrow]] MEANING("Opens shader libraries built from this package with their listings") scheduling_status material_library_open(METAL_OBJECT(MTL4CommandQueue) _Nullable queue
    MEANING("MTL4CommandQueue of the caller, whose order and share of the GPU every library on it keeps to. Null to read and edit designs without compiling them"),
    const material_source* _Nullable shaders MEANING("Shader libraries with their listings. One that forms on the processor reads each listing and opens the native library beside it, plaster.so or "
                                                     "libplaster.so for plaster.metallib, and refuses a stage none of them holds where a design is compiled"),
    size_t count,
    const scheduling_opening* _Nullable opening MEANING("Null for no folder of pipelines and the memory the device recommends. It usually keeps nothing between calls"),
    material_library* _Nullable* _Nonnull library,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Every listed record: stages, fields and joins, and the parts they are made of, borrowed with their text, presets and fields until the last owner of the catalog releases it. "
                         "Gives how many there are, which can be 0") size_t material_library_stages_read(
    const material_library* library, const material_stage* _Nullable* _Nonnull stages);

[[gnu::nothrow]] MEANING("Materials and histories of several stages the listings ship, borrowed as the stages are. Gives how many there are, which can be 0") size_t material_library_chains_read(
    const material_library* library, const material_chain* _Nullable* _Nonnull chains);

[[gnu::nothrow]] MEANING("Channels of the listed materials, borrowed as the stages are. Gives how many there are, which can be 0") size_t material_library_channels_read(
    const material_library* library, const material_channel* _Nullable* _Nonnull channels);

[[gnu::nothrow]] MEANING("Stored or derived property, with zeroes after its last lane") void material_texel_value(const material_texel* texel, material_property property, packed_float4* value);

[[gnu::nothrow]] MEANING("Time and peak memory recorded on the queue, zero for a library opened without one") scheduling_usage material_library_usage_read(const material_library* library);

[[gnu::nothrow]] MEANING("Releases the library. Designs and programs keep the resources they use") void material_library_destroy(material_library* _Nullable library);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
