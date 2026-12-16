#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/interactive/lists.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GUIDES]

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

// --- [KEYS]

typedef enum __attribute__((flag_enum)) rasm_rhino_key_flags : uint32_t {
    rasm_rhino_key_flags_none = 0U,
    rasm_rhino_key_flags_shift = 1U << 0U,
    rasm_rhino_key_flags_command = 1U << 1U,
    rasm_rhino_key_flags_option = 1U << 2U,
    rasm_rhino_key_flags_control = 1U << 3U,
    rasm_rhino_key_flags_escape = 1U << 4U,
    rasm_rhino_key_flags_left_button = 1U << 5U,
    rasm_rhino_key_flags_right_button = 1U << 6U,
    rasm_rhino_key_flags_middle_button = 1U << 7U
} rasm_rhino_key_flags;

// --- [MODELS] --------------------------------------------------------------------------

// --- [GUIDES]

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

// --- [SNAPS]

typedef struct rasm_rhino_snap {
    rasm_rhino_point point;
    rasm_rhino_point near_point;
    rasm_rhino_object_component on;
    rasm_rhino_object_component across;
    rasm_rhino_object_component edge;
    uint32_t reserved0;
    rasm_rhino_line locked;
    rasm_rhino_line elevator;
    double parameter;
    double near_parameter;
    double edge_parameter;
    uint32_t mode;
    uint32_t secondary;
    int32_t trim;
    int32_t added_point;
    int32_t smart_point;
    rasm_rhino_inference_flags inference;
    bool construction;
    bool inferred;
    bool tab_locked;
    bool elevating;
    uint8_t reserved1[4];
} rasm_rhino_snap;

// --- [EDGE_SLIDES]

typedef struct rasm_rhino_edge_slide {
    double amount;
    double smoothness;
    bool across;
    bool absolute;
    uint8_t reserved[6];
} rasm_rhino_edge_slide;

typedef struct rasm_rhino_edge_slide_track {
    rasm_rhino_point point;
    rasm_rhino_edge_slide slide;
    void* _Nullable geometry;
} rasm_rhino_edge_slide_track;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_edge_slider rasm_rhino_edge_slider;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_getter_guide_set(void* getter, const rasm_rhino_getter_guide* guide);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_number_option_add(void* getter, const rasm_rhino_number_option* option, int32_t* index);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_snap_read(void* getter, rasm_rhino_snap* snap);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_held_keys_read(rasm_rhino_key_flags* keys);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_edge_slider_create(const void* geometry,
    const int32_t* _Nullable edges,
    size_t edge_count,
    const int32_t* _Nullable vertices,
    size_t vertex_count,
    double minimum_edge_length,
    rasm_rhino_edge_slider* _Nullable* _Nonnull slider);

[[gnu::nothrow]] void rasm_rhino_edge_slider_destroy(rasm_rhino_edge_slider* _Nullable slider);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_edge_slider_track(rasm_rhino_edge_slider* slider, rasm_rhino_point point, rasm_rhino_edge_slide slide, rasm_rhino_edge_slide_track* track);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_edge_slider_apply(rasm_rhino_edge_slider* slider, rasm_rhino_edge_slide slide, void* _Nullable* _Nonnull slid);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
