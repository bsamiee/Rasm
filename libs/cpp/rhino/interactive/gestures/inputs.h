#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/interactive/lists.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GUIDES]

typedef enum rhino_getter_kind : uint32_t { rhino_getter_kind_point, rhino_getter_kind_object } rhino_getter_kind;

typedef enum __attribute__((flag_enum)) rhino_guide_flags : uint32_t {
    rhino_guide_flags_none = 0U,
    rhino_guide_flags_through_base = 1U << 0U,
    rhino_guide_flags_projects_snaps = 1U << 1U,
    rhino_guide_flags_shaded_meshes = 1U << 2U,
    rhino_guide_flags_immediate_timeout = 1U << 3U,
    rhino_guide_flags_ignores_history_dependents = 1U << 4U,
    rhino_guide_flags_off_object = 1U << 5U
} rhino_guide_flags;

typedef enum rhino_number_format : uint32_t { rhino_number_format_general, rhino_number_format_distance, rhino_number_format_degrees, rhino_number_format_radians } rhino_number_format;

// --- [KEYS]

typedef enum __attribute__((flag_enum)) rhino_input_state_flags : uint32_t {
    rhino_input_state_flags_none = 0U,
    rhino_input_state_flags_in_command = 1U << 0U,
    rhino_input_state_flags_prompt_active = 1U << 1U,
    rhino_input_state_flags_overlay_focused = 1U << 2U,
    rhino_input_state_flags_overlay_entering = 1U << 3U
} rhino_input_state_flags;

typedef enum __attribute__((flag_enum)) rhino_key_flags : uint32_t {
    rhino_key_flags_none = 0U,
    rhino_key_flags_shift = 1U << 0U,
    rhino_key_flags_command = 1U << 1U,
    rhino_key_flags_option = 1U << 2U,
    rhino_key_flags_control = 1U << 3U,
    rhino_key_flags_escape = 1U << 4U,
    rhino_key_flags_left_button = 1U << 5U,
    rhino_key_flags_right_button = 1U << 6U,
    rhino_key_flags_middle_button = 1U << 7U
} rhino_key_flags;

// --- [MODELS] --------------------------------------------------------------------------

// --- [GUIDES]

typedef struct rhino_getter_guide {
    const void* _Nullable geometry;
    const rhino_constraint* _Nullable constraint;
    const rhino_object_component* _Nullable base_object;
    const rhino_object* _Nullable excluded;
    const rhino_bounding_box* _Nullable draw_bounds;
    rhino_text preview;
    rhino_guide_flags flags;
    rhino_getter_kind kind;
} rhino_getter_guide;

typedef struct rhino_work {
    void* _Nullable context;
    rhino_status (*_Nullable run)(void* _Nullable context, rhino_cancellation cancellation);
} rhino_work;

typedef struct rhino_number_option {
    rhino_text english;
    rhino_text localized;
    double* value;
    rhino_interval range;
    rhino_number_format format;
    uint32_t reserved;
} rhino_number_option;

// --- [SNAPS]

typedef struct rhino_snap {
    rhino_point point;
    rhino_point resolved;
    rhino_point near_point;
    rhino_object_component on;
    rhino_object_component across;
    rhino_object_component edge;
    uint32_t reserved0;
    rhino_line locked;
    rhino_line elevator;
    double parameter;
    double near_parameter;
    double edge_parameter;
    double depth;
    double distance;
    double near_depth;
    double near_distance;
    uint32_t mode;
    uint32_t secondary;
    int32_t trim;
    int32_t added_point;
    int32_t smart_point;
    rhino_inference_flags inference;
    bool construction;
    bool inferred;
    bool tab_locked;
    bool elevating;
    uint8_t reserved1[4];
} rhino_snap;

// --- [EDGE_SLIDES]

typedef struct rhino_edge_slide {
    double amount;
    double smoothness;
    bool across;
    bool absolute;
    uint8_t reserved[6];
} rhino_edge_slide;

typedef struct rhino_edge_slide_track {
    rhino_point point;
    rhino_edge_slide slide;
    void* _Nullable geometry;
} rhino_edge_slide_track;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rhino_edge_slider rhino_edge_slider;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_getter_guide_set(void* getter, const rhino_getter_guide* guide);

[[gnu::nothrow]] rhino_status rhino_number_option_add(void* getter, const rhino_number_option* option, int32_t* index);

[[gnu::nothrow]] rhino_status rhino_snap_read(void* getter, rhino_point resolved, rhino_snap* snap);

[[gnu::nothrow]] rhino_status rhino_snap_find(uint32_t view, rhino_point near, rhino_snap* snap);

[[gnu::nothrow]] rhino_status rhino_held_keys_read(rhino_key_flags* keys);

[[gnu::nothrow]] rhino_status rhino_input_state_read(uint32_t document, rhino_input_state_flags* state);

[[gnu::nothrow]] rhino_status rhino_work_run(uint32_t document, rhino_text prompt, int32_t concurrent_tasks, const rhino_work* _Nullable tasks, size_t count);

[[gnu::nothrow]] rhino_status rhino_edge_slider_create(const void* geometry,
    const int32_t* _Nullable edges,
    size_t edge_count,
    const int32_t* _Nullable vertices,
    size_t vertex_count,
    double minimum_edge_length,
    rhino_edge_slider* _Nullable* _Nonnull slider);

[[gnu::nothrow]] void rhino_edge_slider_destroy(rhino_edge_slider* _Nullable slider);

[[gnu::nothrow]] rhino_status rhino_edge_slider_track(rhino_edge_slider* slider, rhino_point point, rhino_edge_slide slide, rhino_edge_slide_track* track);

[[gnu::nothrow]] rhino_status rhino_edge_slider_apply(rhino_edge_slider* slider, rhino_edge_slide slide, void* _Nullable* _Nonnull slid);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
