#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"
#include "rhino/interactive/lists.h"

RASM_RHINO_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_point_guide {
    const void* _Nullable geometry;
    rasm_rhino_constraint constraint;
    rasm_rhino_point_reference base_object;
    rasm_rhino_object excluded;
    rasm_rhino_bounding_box draw_bounds;
    rasm_rhino_point base;
    double distance;
    rasm_rhino_drag_flags flags;
    int32_t elevator;
    bool has_base;
    bool has_distance;
    uint8_t reserved[6];
} rasm_rhino_point_guide;

typedef struct rasm_rhino_snap {
    rasm_rhino_point point;
    rasm_rhino_point near_point;
    rasm_rhino_point_reference on;
    rasm_rhino_point_reference across;
    rasm_rhino_line locked;
    double parameter;
    double near_parameter;
    uint32_t mode;
    uint32_t secondary;
    int32_t added_point;
    int32_t smart_point;
    int32_t smart_kind;
    bool construction;
    bool inferred;
    bool tab_locked;
    uint8_t reserved;
} rasm_rhino_snap;

typedef enum rasm_rhino_number_format : uint32_t {
    rasm_rhino_number_format_general = 0,
    rasm_rhino_number_format_distance = 1,
    rasm_rhino_number_format_degrees = 2,
    rasm_rhino_number_format_radians = 3,
} rasm_rhino_number_format;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_input_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_input_point_guide(void* getter, const rasm_rhino_point_guide* guide);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_input_snap_read(void* getter, rasm_rhino_snap* snap);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_input_option_number(void* getter,
    const uint16_t* english,
    size_t english_count,
    const uint16_t* localized,
    size_t localized_count,
    double* value,
    double lower,
    double upper,
    rasm_rhino_number_format format,
    int32_t* index);

RASM_RHINO_END
