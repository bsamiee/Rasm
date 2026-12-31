#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/fields/control.h"
#include "library.h"
#include "texel.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE SENDABLE material_design material_design;

typedef struct REFERENCE SENDABLE material_program material_program;

// --- [GRAPH]

typedef struct material_node {
    const char* stage MEANING("Record type, as a listing names it");
    const char* _Nullable place MEANING("Where a design states it, as formed[1].with[0]. Filled by the library");
    const void* record MEANING("Controls. Its lists of any length live as long as the design or preset that holds them");
    const void* _Nullable standard MEANING("Record as its presets give it, null where it stands on none. Filled by the library");
    size_t size;
    const field_control* _Nullable controls MEANING("Controls that follow a field");
    size_t control_count;
    const field_control* _Nullable held MEANING("Controls that hold their number and keep the field they can follow again");
    size_t held_count;
    const material_entry* _Nullable entries MEANING("Names, presets and sources of the stage and of the records inside it");
    size_t entry_count;
    const char* _Nonnull const* _Nullable stated
        MEANING("Places inside the record its author set, as kiln.heat, the rest coming from its presets. Null in a node an edit writes states what differs from them");
    size_t stated_count;
    uint32_t before MEANING("Node that made the surface a stage takes, counted from 1, 0 for none. A field leaves it at 0 and names other fields in its record");
    uint32_t second MEANING("Node a join adds, 0 for none");
} material_node;

typedef struct material_image {
    const char* place MEANING("Slot that shows it, as fields.letters.image, which an edit takes");
    const char* path MEANING("File as the design states it, empty for a texture the caller holds");
    uint32_t color MEANING("1 to read it as color into linear Rec.709, 0 to keep its values");
    uint32_t page MEANING("Page of the linked document, counted from zero");
    const char* layer MEANING("Name of a layer or an empty string for the composite");
} material_image;

typedef struct material_variant {
    const char* name;
    double approved MEANING("When it was approved, in seconds since 1970 UTC, from where on edits to it are refused. 0 while it takes them");
} material_variant;

typedef struct material_graph {
    const material_node* _Nullable nodes MEANING("Stages in order, the last one making the finished surface, none leaving it untouched");
    size_t count;
    size_t formed MEANING("Node whose surface the relief passes read and erosion lowers, so nodes after it weather it, 0 for the last");
    const material_node* _Nullable fields MEANING("Fields, each reading the ones before it");
    size_t field_count;
    const material_image* _Nullable images MEANING("Every picture slot");
    size_t image_count;
    const material_variant* _Nullable variants MEANING("Named states of the design, each a list of edits");
    size_t variant_count;
    uint32_t seed MEANING("Optional design seed from 0 to 4294967295. Zero keeps the draws of the stages and fields. Other values change them together without changing their authored seeds");
} material_graph;

// --- [INSTANCES]

typedef struct material_instance {
    METAL_OBJECT(MTLTexture) _Nullable const* _Nullable textures MEANING("One texture for each image of the program's graph in order, null for the one it holds");
    size_t texture_count MEANING("0 to keep every picture of the program");
    const material_node* _Nullable given
        MEANING("What belongs to this surface and not to its design. A record at the place of a field stands for that field, as the strokes painted on one panel. "
                "Rows at the place of a member a stage states as supplied go there, as the openings of one wall at formed[0].objects: stage names the record of a row, "
                "record is the first one and size covers all of them. Rows with no place go to every list of that record in the program, in place of what the design states there");
    size_t given_count;
    uint32_t object MEANING("Number of the object. Everything a stage draws starts from it, so two walls of one design differ, and 0 leaves a design as it is alone");
    uint32_t instance MEANING("Number of the copy of that object");
    uint32_t face MEANING("Number of the face");
    uint32_t reserved;
} material_instance;

// --- [EDITS]

typedef enum __attribute__((enum_extensibility(closed))) material_edit_kind : uint32_t {
    material_edit_kind_text
    MEANING("JSON as a design writes it, count bytes. An object changes the keys it states and leaves the rest. A Weaving Information File at the place of a weave changes its draft, its stripes and "
            "their spacing and thickness, and leaves its yarns"),
    material_edit_kind_lanes MEANING("Numbers of a control, count doubles. A control that followed a field keeps it for later"),
    material_edit_kind_node MEANING("material_node for a stage, a field, a part or an entry"),
    material_edit_kind_control MEANING("field_control for the control at the place, its field counted in the graph of the design, then among the fields earlier edits added"),
    material_edit_kind_design MEANING("material_design whose stages are laid here with the fields and chains they use"),
    material_edit_kind_move MEANING("Place in the design whose stage, field or entry moves here, before the one at an index"),
    material_edit_kind_copy MEANING("Place in the design whose value is written here, before the one at an index"),
    material_edit_kind_variant
    MEANING("Name of a variant of the design. Its edits are applied at an empty place. At fields.damage they are followed, from the design where the field gives 0 to the variant where it gives 1"),
    material_edit_kind_update MEANING("No value. Takes what the presets of the opened library give today at the place, an empty one for the whole design, and keeps what its author set"),
    material_edit_kind_keep MEANING("No value. States as its author's every value that differs from what the presets give today, so the material stays as it is"),
    material_edit_kind_restore MEANING("No value. Removes a stage, field, chain or entry, returns a control, part or list to its preset, ends what a control follows at its field")
} material_edit_kind;

typedef struct material_edit {
    const char* place MEANING("As formed[1].kiln.heat, fields.heat.value, chains.storms.stages[0] or given.material_place[0]. The name of a stage, or else of a field, opens one too, as "
                              "wall.kiln.heat, wherever the stage "
                              "lies. One past the end of "
                              "a list appends, and [] writes that place, as formed[]. Names and [] are read against the design as the edits before left it");
    const void* _Nullable value;
    size_t count;
    material_edit_kind kind;
    uint32_t reserved;
} material_edit;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Reads an immutable design from JSON, or from a Weaving Information File, which makes one of cotton cloth. It retains its library") scheduling_status material_design_read(
    const material_library* library, const char* text, size_t size, material_design* _Nullable* _Nonnull design, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Applies the edits in order as one change, or none of them. Changing a name changes every reference to it") scheduling_status material_design_edit(
    const material_design* design, const material_edit* edits, size_t count, material_design* _Nullable* _Nonnull changed, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Makes a design of the stage or list at a place with the fields and chains it uses") scheduling_status material_design_lift(
    const material_design* design, const char* place MEANING("As an edit takes it"), material_design* _Nullable* _Nonnull part, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Graph of the design, which lives as long as it") const material_graph* _Nonnull material_design_graph_read(const material_design* design __attribute__((lifetimebound)));

[[gnu::nothrow]] MEANING("Text stating every value. Reading it and writing it again gives the same bytes")
const char* _Nonnull material_design_text_read(const material_design* design __attribute__((lifetimebound)));

[[gnu::nothrow]] MEANING("Weave as a Weaving Information File, which weaving programs and looms open: threading, tie-up, treadling, and the color, spacing and thickness of each end and pick over one "
                         "repeat. Fades, a figure and dyes along a yarn stay out of it. The text lives as long as the library") scheduling_status
material_design_weave_read(const material_design* design, const char* place MEANING("Weave, as an edit takes it"), const char* _Nullable* _Nonnull text, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Places where two designs of one library differ, in the order of the first, up to capacity, with their count. None means equal documents. The text lives as long as the "
                         "library. A failure writes neither") scheduling_status
material_design_changes_read(const material_design* design,
    const material_design* other,
    const char* _Nullable* _Nullable places,
    size_t capacity,
    size_t* count,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("One texture for each image of the graph in order. A null one, or none at all, takes the texture its slot holds. The program retains the library, textures and optional "
                         "Objective-C backing object. Submitted work retains the backing until completion") scheduling_status
material_design_compile(const material_design* design,
    METAL_OBJECT(MTLTexture) _Nullable const* _Nullable textures,
    size_t texture_count,
    void* _Nullable backing,
    material_program* _Nullable* _Nonnull program,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Releases the design and its graph and text") void material_design_destroy(material_design* _Nullable design);

[[gnu::nothrow]] MEANING("Graph of the compiled program, borrowed for its lifetime")
const material_graph* _Nonnull material_program_graph_read(const material_program* program __attribute__((lifetimebound)));

[[gnu::nothrow]] MEANING("Forms points in meters, each over a square of the footprint. Relief, weather and a picture without an extent of its own span the width the program shows itself at, from the "
                         "origin on. A material_sampler does the same on a surface of your own") scheduling_status
material_program_sample(material_program* program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Releases the compiled program and its own references to the textures") void material_program_destroy(material_program* _Nullable program);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
