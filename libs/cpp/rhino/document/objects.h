#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_decal_edit_kind : uint32_t {
    rhino_decal_edit_kind_update,
    rhino_decal_edit_kind_transform,
    rhino_decal_edit_kind_show,
    rhino_decal_edit_kind_order,
    rhino_decal_edit_kind_cull
} rhino_decal_edit_kind;

typedef enum rhino_captive_change_kind : uint32_t { rhino_captive_change_kind_capture, rhino_captive_change_kind_release, rhino_captive_change_kind_show_grips } rhino_captive_change_kind;

typedef enum rhino_grip_commit : uint32_t { rhino_grip_commit_in_place, rhino_grip_commit_copies, rhino_grip_commit_grouped_copies } rhino_grip_commit;

typedef enum __attribute__((flag_enum)) rhino_iterator_flags : uint32_t {
    rhino_iterator_flags_none = 0U,
    rhino_iterator_flags_normal = 1U << 0U,
    rhino_iterator_flags_locked = 1U << 1U,
    rhino_iterator_flags_hidden = 1U << 2U,
    rhino_iterator_flags_idef = 1U << 3U,
    rhino_iterator_flags_reference = 1U << 4U,
    rhino_iterator_flags_selected = 1U << 5U,
    rhino_iterator_flags_fast_selection = 1U << 6U,
    rhino_iterator_flags_lights = 1U << 7U,
    rhino_iterator_flags_markups = 1U << 8U
} rhino_iterator_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_override {
    rhino_uuid object_id;
    rhino_uuid viewport;
    rhino_uuid material;
} rhino_override;

typedef struct rhino_display_mode_entry {
    rhino_uuid viewport;
    rhino_uuid mode;
} rhino_display_mode_entry;

typedef struct rhino_grip_morph {
    void* _Nullable context;
    rhino_point (*_Nullable morph_point)(void* _Nullable context, rhino_point point);
    double tolerance;
    bool preserve_structure;
    bool quick_preview;
    uint8_t reserved[6];
} rhino_grip_morph;

typedef struct rhino_cage_cv_index {
    int32_t i;
    int32_t j;
    int32_t k;
} rhino_cage_cv_index;

typedef union rhino_decal_edit_data {
    const void* _Nullable decal;
    rhino_xform transform;
    bool visible;
    int32_t position;
} rhino_decal_edit_data;

typedef struct rhino_decal_edit {
    rhino_decal_edit_kind kind;
    uint32_t crc;
    rhino_decal_edit_data data;
} rhino_decal_edit;

typedef struct rhino_captive_change {
    rhino_object control;
    uint32_t reserved0;
    const rhino_uuid* captives;
    size_t count;
    rhino_captive_change_kind kind;
    uint32_t reserved1;
} rhino_captive_change;

typedef struct rhino_grip_drag {
    rhino_object owner;
    uint32_t reserved;
    const int32_t* grips;
    size_t count;
    rhino_line pointer;
    rhino_vector delta;
    rhino_uuid viewport;
} rhino_grip_drag;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_object_attributes_crc(uint32_t document, uint32_t serial, uint32_t seed, uint32_t* crc);

[[gnu::nothrow]] rhino_status rhino_overrides_read(uint32_t document, const rhino_uuid* _Nullable ids, size_t count, rhino_rows overrides);

[[gnu::nothrow]] rhino_status rhino_default_override_remove(rhino_archive staged, rhino_rows edited);

[[gnu::nothrow]] rhino_status rhino_decal_edit_apply(rhino_archive staged, const rhino_decal_edit* edit, uint32_t* crc, rhino_rows edited);

[[gnu::nothrow]] rhino_status rhino_attributes_decal_edit(void* attributes, const rhino_decal_edit* edit, uint32_t* crc);

[[gnu::nothrow]] rhino_status rhino_attributes_display_modes_read(const void* attributes, rhino_rows entries);

[[gnu::nothrow]] rhino_status rhino_attributes_display_mode_set(void* attributes, rhino_uuid viewport, rhino_uuid mode, bool remove_default);

[[gnu::nothrow]] rhino_status rhino_attributes_apply_parental_control(void* attributes, const void* parent_attributes, const void* parent_layer, uint32_t control_limits);

[[gnu::nothrow]] rhino_status rhino_attributes_markup_id_set(void* attributes, rhino_uuid markup_id);

[[gnu::nothrow]] rhino_status rhino_page_view_groups_sort(uint32_t document, const int32_t* _Nullable indices, size_t count);

[[gnu::nothrow]] rhino_status rhino_object_per_viewport_visible(uint32_t document, uint32_t serial, rhino_uuid viewport, bool* visible);

[[gnu::nothrow]] rhino_status rhino_object_replace_keep_grips(uint32_t document, rhino_uuid id, const void* geometry, bool ignore_modes, bool keep_grips);

[[gnu::nothrow]] rhino_status rhino_object_iterator_read(
    uint32_t document, rhino_iterator_flags flags, const int32_t* _Nullable layers, size_t layer_count, rhino_uuid viewport, rhino_rows serials);

[[gnu::nothrow]] rhino_status rhino_clipping_dynamic_display_read(rhino_object object, bool* enabled);

[[gnu::nothrow]] rhino_status rhino_clipping_dynamic_display_set(rhino_object object, bool enabled);

[[gnu::nothrow]] rhino_status rhino_control_set(rhino_object object, const void* control, rhino_uuid* id);

[[gnu::nothrow]] rhino_status rhino_captives_read(rhino_object object, rhino_uuid* control, rhino_rows captives);

[[gnu::nothrow]] rhino_status rhino_captive_change_apply(const rhino_captive_change* change, rhino_rows changed);

[[gnu::nothrow]] rhino_status rhino_grips_commit(uint32_t document, const rhino_uuid* _Nullable objects, size_t count, rhino_grip_commit commit, rhino_rows ids);

[[gnu::nothrow]] rhino_status rhino_grips_drag(const rhino_grip_drag* drag);

[[gnu::nothrow]] rhino_status rhino_grips_morph(rhino_object owner, const int32_t* _Nullable grips, size_t count, const void* morph);

[[gnu::nothrow]] rhino_status rhino_grips_morph_callback(rhino_object owner, const int32_t* _Nullable grips, size_t count, const rhino_grip_morph* morph);

[[gnu::nothrow]] rhino_status rhino_grips_delete(rhino_object owner, const int32_t* _Nullable grips, size_t count);

[[gnu::nothrow]] rhino_status rhino_cage_grip_read(rhino_object object, int32_t r, int32_t s, int32_t t, int32_t* grip);

[[gnu::nothrow]] rhino_status rhino_grip_cage_cv_indices_read(rhino_object owner, int32_t grip, rhino_rows indices);

[[gnu::nothrow]] rhino_status rhino_grip_mesh_vertex_read(rhino_object owner, int32_t grip, uint32_t* vertex);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
