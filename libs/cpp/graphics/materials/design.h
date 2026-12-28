#pragma once

#include <stddef.h>

#include "graphics/shading/fields/control.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "library.h"
#include "texel.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_design material_design;

typedef struct material_program material_program;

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
        MEANING("Places inside the record its author set, as kiln.heat, the rest coming from its presets. Null in a composed graph states what differs from them");
    size_t stated_count;
    uint32_t before MEANING("Node that made the surface a stage takes, counted from 1, 0 for none. A field leaves it at 0 and names other fields in its record");
    uint32_t second MEANING("Node a join adds, 0 for none");
} material_node;

typedef struct material_image {
    const char* place MEANING("Slot that shows it, as fields.letters.image, which an edit takes");
    const char* path MEANING("File as the design states it, empty for a texture the caller holds");
    uint32_t color MEANING("1 to read it as color into linear Rec.709, 0 to keep its values");
    uint32_t reserved;
} material_image;

typedef struct material_variant {
    const char* name;
    uint32_t approved MEANING("1 where edits to it are refused");
    uint32_t reserved;
} material_variant;

typedef struct material_graph {
    const material_node* _Nullable nodes MEANING("Stages in order, the last one making the finished surface, none leaving it untouched");
    size_t count;
    size_t formed MEANING("Node whose surface the relief passes read and erosion lowers, so nodes after it weather it, 0 for the last");
    const material_node* _Nullable fields MEANING("Fields, each reading the ones before it");
    size_t field_count;
    const material_image* _Nullable images MEANING("Every picture slot. Filled by the library");
    size_t image_count;
    const material_variant* _Nullable variants MEANING("Named states of the design, each a list of edits. Filled by the library");
    size_t variant_count;
} material_graph;

// --- [INSTANCES]

typedef struct material_instance {
    void* _Nullable const* _Nullable textures MEANING("One texture for each image of the program's graph in order, null for the one it holds");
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

#define MATERIAL_DESIGN_OPERATIONS(OPERATION) \
    OPERATION(design_read, \
        material_status, \
        (const material_library* library, const char* text, size_t size, material_design* _Nullable* _Nonnull design, const material_error* _Nullable* _Nullable error), \
        MEANING("Reads an immutable design from JSON, or from a Weaving Information File, which makes one of cotton cloth. It retains its library")) \
    OPERATION(design_create, \
        material_status, \
        (const material_library* library, const material_graph* graph, material_design* _Nullable* _Nonnull design, const material_error* _Nullable* _Nullable error), \
        MEANING("Reads a graph a caller composed or another design gave, with its names, presets, sources and fields")) \
    OPERATION(design_edit, \
        material_status, \
        (const material_design* design, const material_edit* edits, size_t count, material_design* _Nullable* _Nonnull changed, const material_error* _Nullable* _Nullable error), \
        MEANING("Applies the edits in order as one change, or none of them. Changing a name changes every reference to it")) \
    OPERATION(design_lift, \
        material_status, \
        (const material_design* design, const char* place MEANING("As an edit takes it"), material_design* _Nullable* _Nonnull part, const material_error* _Nullable* _Nullable error), \
        MEANING("Makes a design of the stage or list at a place with the fields and chains it uses")) \
    OPERATION(design_graph_read, const material_graph* _Nonnull, (const material_design* design), MEANING("Graph of the design, which lives as long as it")) \
    OPERATION(design_text_read, const char* _Nonnull, (const material_design* design), MEANING("Text stating every value. Reading it and writing it again gives the same bytes")) \
    OPERATION(design_weave_read, \
        material_status, \
        (const material_design* design, const char* place MEANING("Weave, as an edit takes it"), const char* _Nullable* _Nonnull text, const material_error* _Nullable* _Nullable error), \
        MEANING("Weave as a Weaving Information File, which weaving programs and looms open: threading, tie-up, treadling, and the color, spacing and thickness of each end and pick over one " \
                "repeat. " \
                "Fades, a figure and dyes along a yarn stay out of it. The text lives as long as the library")) \
    OPERATION(design_changes_read, \
        size_t, \
        (const material_design* design, const material_design* other, const char* _Nullable* _Nullable places, size_t capacity), \
        MEANING("Places where two designs of one library differ, up to capacity. Returns their count. The text lives as long as the library")) \
    OPERATION(design_compile, \
        material_status, \
        (const material_design* design, \
            void* _Nullable const* _Nullable textures, \
            size_t texture_count, \
            void* _Nullable backing, \
            material_program* _Nullable* _Nonnull program, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("One texture for each image of the graph in order. A null one, or none at all, takes the texture its slot holds. The program retains the library, textures and optional Objective-C " \
                "backing object. Submitted work retains the backing until completion")) \
    OPERATION(design_destroy, void, (material_design* _Nullable design)) \
    OPERATION(program_graph_read, const material_graph* _Nonnull, (const material_program* program)) \
    OPERATION(program_sample, \
        material_status, \
        (material_program * program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, const material_error* _Nullable* _Nullable error), \
        MEANING("Forms points in meters, each over a square of the footprint. Relief, weather and a picture without an extent of its own span the width the program shows itself at, from the origin " \
                "on. A " \
                "material_sampler does the same on a surface of your own")) \
    OPERATION(program_destroy, void, (material_program* _Nullable program))

MATERIAL_DESIGN_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
