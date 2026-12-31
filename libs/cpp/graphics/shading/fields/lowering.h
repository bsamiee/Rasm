#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "control.h"
#include "evaluation.h"
#include "field.h"
#include "pictures.h"
#include "preparation.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [KINDS]

typedef enum __attribute__((enum_extensibility(closed))) field_member_kind : uint32_t {
    field_member_kind_field MEANING("Number of an earlier field, a uint32_t counted from 1"),
    field_member_kind_picture MEANING("A field_picture_slot"),
    field_member_kind_rows MEANING("A list as ROWS declares it, of field_rows_limit rows at most, copied beside the record"),
    field_member_kind_authored MEANING("A list the making of its type reads and no shader does, left out of the chain"),
    field_member_kind_made MEANING("A list as ROWS declares it, which the making of its type fills from what the author wrote"),
    field_member_kind_basis MEANING("A field_basis, the frame its point is taken in"),
    field_member_kind_surface MEANING("Number of the surface it reads, which the host resolves, 0 for the one that what follows it stands on"),
    field_member_kind_laid
    MEANING("A length, a size or a direction a pattern is laid out by. One that follows a field is read once, for the piece where the pattern or the field is of the piece and for the "
            "whole elsewhere, as a pattern counted in lengths that change slides the farther it runs from its origin")
} field_member_kind;

typedef struct field_member {
    field_member_kind kind;
    uint32_t offset MEANING("Place of the member in its record");
    uint32_t size MEANING("Bytes of one row of a list, or of what lays a pattern out");
} field_member;

typedef struct field_type {
    const char* name;
    uint32_t size MEANING("Bytes of its record");
    uint32_t derived MEANING("1 for a field that varies with the fields it reads and with nothing else");
    const field_member* _Nullable COUNTED_BY(member_count) members;
    size_t member_count;
    uint32_t (*_Nullable constant
        MEANING("Gives the value of a record that is the same everywhere, and 0 for one that varies. Asked once every field it reads is, with what each of them gives in the order of its "
                "members, and for one it names none for the time of the picture, seconds first and the shutter third"))(
        const void* record, const packed_float4* inputs, size_t count, packed_float4* value);
    uint32_t (*_Nullable moving MEANING("1 where the record changes with the time of the picture"))(const void* record);
    float (*_Nullable reach MEANING("Farthest from its point it reads the picture under an effect, for a picture of this width and height"))(const void* record, packed_float2 extent);
    field_made (*_Nullable made MEANING("Makes the rows a shader reads from what the author wrote, as a tree from a path or bands from a tiling and an angle. Bytes of null ask for the length alone"))(
        const void* record, void* _Nullable bytes);
    uint32_t (*_Nullable pictured
        MEANING("1 where the record reads the picture it holds, which then has to be given. Null for a type that always reads it, and takes the one under an effect where none is given"))(
        const void* record);
} field_type;

// --- [GRAPHS]

typedef struct field_node {
    uint32_t type RECORD(field_kind) MEANING("A field_kind, or field_kind_added and up for the types a library adds");
    uint32_t control_count;
    const void* record;
    const field_control* _Nullable COUNTED_BY(control_count) controls MEANING("Controls of this record that follow fields before it");
} field_node;

typedef struct field_measurement {
    uint32_t field MEANING("Number of the field measured");
    field_measure measure MEANING("Whether its texels or its pieces were counted");
    const field_distribution* distribution;
} field_measurement;

typedef struct field_graph {
    const field_node* _Nullable COUNTED_BY(field_count) fields MEANING("In an order where each reads those before it alone");
    size_t field_count;
    const field_control* _Nullable COUNTED_BY(control_count) controls MEANING("Controls of the caller's record");
    size_t control_count;
    const uint32_t* _Nullable COUNTED_BY(result_count) results MEANING("Numbers of the fields a caller reads itself, each once");
    size_t result_count;
    const field_type* _Nullable COUNTED_BY(added_count) added MEANING("Types a library adds, in the order its evaluator lists them after the shared ones");
    size_t added_count;
    const field_measurement* _Nullable COUNTED_BY(measurement_count) measurements MEANING("Distributions of the fields whose controls have knots at a share of the surface");
    size_t measurement_count;
    packed_float2 extent MEANING("Width and height of the picture an effect lies on, in the lengths of its site, 0 where they are not known");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time of the picture");
    float shutter PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time the picture is exposed, over which a moving field is averaged");
} field_graph;

typedef struct field_list {
    void* rows;
    uint32_t place MEANING("Place of the list in the record, counted from 1, as field_control.rows gives it");
    uint32_t count;
    uint32_t size MEANING("Bytes of one row");
    uint32_t reserved;
} field_list;

typedef struct field_storage {
    void* _Nullable record MEANING("The caller's record, with room for every addressed scalar. Takes the constant answers. Null to omit them");
    const field_list* _Nullable lists MEANING("The lists of that record, whose rows take the constant answers of the controls inside them. A control needs its list and row here. Null to omit them");
    size_t list_count;
    void* _Nullable bytes MEANING("Room for the chain. Null to omit it and learn its length");
    size_t capacity;
    field_picture_slot* _Nullable pictures MEANING("Takes the pictures and volumes to bind, in the order of their numbers. Null to omit them and learn their number");
    size_t picture_capacity;
} field_storage;

typedef enum __attribute__((enum_extensibility(closed))) field_refusal : uint32_t {
    field_refusal_none,
    field_refusal_type MEANING("The type of a field is in no list"),
    field_refusal_order MEANING("A field reads itself, a later one or one that is not there, or a control names a row that is not there or runs past its record"),
    field_refusal_steps MEANING("More steps than one chain holds. The field named is best prepared as a picture"),
    field_refusal_places MEANING("More results held at once than a chain has places for. The field named is best prepared as a picture"),
    field_refusal_record MEANING("Rows cannot be made from the record of the field named, for the reason beside it"),
    field_refusal_list MEANING("A control inside a list follows the field named, which varies. Entry gives the place of the list and part the row"),
    field_refusal_distribution MEANING("A knot stands at a share of the surface, and the field named has no measurement. The reason gives the field_measure it needs"),
    field_refusal_picture MEANING("The shape named reads a figure from a picture, and none is given or it is a volume"),
    field_refusal_visits MEANING("The scatter named asks a point to visit more places than shading_scatter_visits, and past that its elements would go missing. "
                                 "A wider spacing, smaller elements or fewer layers pass"),
    field_refusal_capacity MEANING("A field exceeds a device limit, its layout cannot be represented, or the bytes or pictures do not fit the room given"),
    field_refusal_memory
} field_refusal;

typedef struct field_lowered {
    field_refusal refusal;
    uint32_t field MEANING("Number of the field a refusal names, 0 where it names none");
    uint32_t reason MEANING("Why rows cannot be made from its record, by the enum its package states");
    uint32_t entry MEANING("Entry of the author's list the reason concerns");
    uint32_t part MEANING("Side, corner or member of that entry");
    uint32_t bytes MEANING("Length of the chain, 0 where nothing varies");
    uint32_t steps MEANING("Steps of the chain, 0 where nothing varies");
    uint32_t pictures MEANING("Pictures and volumes to bind, in the order of their numbers");
    uint32_t moving MEANING("1 where another time gives another chain or another record");
    uint32_t content MEANING("1 where a field reads the picture under an effect");
    float reach MEANING("Farthest from its point any field reads that picture, infinite where it can lie anywhere and the extent is not known");
} field_lowered;

static_assert(sizeof(field_member) == 12U && sizeof(field_type) == 72U && sizeof(field_node) == 24U && sizeof(field_measurement) == 16U && sizeof(field_graph) == 96U);
static_assert(sizeof(field_made) == 24U && sizeof(field_list) == 24U && sizeof(field_storage) == 56U && sizeof(field_lowered) == 44U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Evaluates a response whose knots.first is a processor address. Each level is the field value for field_measure_value or the share below it counted by the caller for area or "
                         "piece. No knots pass the level through") packed_float4
field_response_at(field_response response, packed_float4 level);

[[gnu::nothrow]] MEANING("Shared layout for a field kind, null for none or a library-defined type") const field_type* _Nullable field_kind_type(field_kind kind);

[[gnu::nothrow]] MEANING("Lays a graph out as one chain and settles the controls that are the same everywhere. A null storage asks whether it fits one and in how many steps, 0 where nothing varies, "
                         "and makes no rows and lays out no bytes. Writes every destination given or, on any refusal, none") field_lowered
field_graph_lower(const field_graph* graph, const field_storage* _Nullable storage);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
