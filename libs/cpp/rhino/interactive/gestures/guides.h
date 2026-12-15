#pragma once

#include <stdint.h>

#include "rhino/interactive/lists/motions.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_getter_kind : uint32_t { rasm_rhino_getter_kind_point, rasm_rhino_getter_kind_object, rasm_rhino_getter_kind_cancel } rasm_rhino_getter_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_guide_flags : uint32_t {
    rasm_rhino_guide_flags_none = 0U,
    rasm_rhino_guide_flags_through_base = 1U << 0U,
    rasm_rhino_guide_flags_projects_snaps = 1U << 1U,
    rasm_rhino_guide_flags_shaded_meshes = 1U << 2U,
    rasm_rhino_guide_flags_immediate_timeout = 1U << 3U,
    rasm_rhino_guide_flags_ignores_history_dependents = 1U << 4U,
    rasm_rhino_guide_flags_off_object = 1U << 5U
} rasm_rhino_guide_flags;

typedef enum rasm_rhino_number_format : uint32_t {
    rasm_rhino_number_format_general,
    rasm_rhino_number_format_distance,
    rasm_rhino_number_format_degrees,
    rasm_rhino_number_format_radians
} rasm_rhino_number_format;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_getter_guide {
    const void* _Nullable geometry;
    const rasm_rhino_constraint* _Nullable constraint;
    const rasm_rhino_object_component* _Nullable base_object;
    const rasm_rhino_object* _Nullable excluded;
    const rasm_rhino_bounding_box* _Nullable draw_bounds;
    rasm_rhino_text preview;
    int32_t concurrent_tasks;
    rasm_rhino_guide_flags flags;
    rasm_rhino_getter_kind kind;
    uint32_t reserved;
} rasm_rhino_getter_guide;

typedef struct rasm_rhino_number_option {
    rasm_rhino_text english;
    rasm_rhino_text localized;
    double* value;
    rasm_rhino_interval range;
    rasm_rhino_number_format format;
    uint32_t reserved;
} rasm_rhino_number_option;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_getter_guide_set(void* getter, const rasm_rhino_getter_guide* guide);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_number_option_add(void* getter, const rasm_rhino_number_option* option, int32_t* index);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
