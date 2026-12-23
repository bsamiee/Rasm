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

typedef struct rhino_override {
    rhino_uuid object_id;
    rhino_uuid viewport;
    rhino_uuid mode;
} rhino_override;

typedef struct rhino_display_mode_entry {
    rhino_uuid viewport;
    rhino_uuid mode;
} rhino_display_mode_entry;

typedef enum rhino_decal_edit_kind : uint32_t {
    rhino_decal_edit_kind_update,
    rhino_decal_edit_kind_transform,
    rhino_decal_edit_kind_show,
    rhino_decal_edit_kind_order,
    rhino_decal_edit_kind_cull
} rhino_decal_edit_kind;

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

typedef enum __attribute__((flag_enum)) rhino_iterator_flags : uint32_t {
    rhino_iterator_flags_none = 0U,
    rhino_iterator_flags_normal = 1U << 0U,
    rhino_iterator_flags_locked = 1U << 1U,
    rhino_iterator_flags_hidden = 1U << 2U,
    rhino_iterator_flags_idef = 1U << 3U,
    rhino_iterator_flags_deleted = 1U << 4U,
    rhino_iterator_flags_reference = 1U << 5U,
    rhino_iterator_flags_exclude_active = 1U << 6U,
    rhino_iterator_flags_selected = 1U << 7U,
    rhino_iterator_flags_subobjects = 1U << 8U,
    rhino_iterator_flags_fast_selection = 1U << 9U,
    rhino_iterator_flags_lights = 1U << 10U,
    rhino_iterator_flags_markups = 1U << 11U,
    rhino_iterator_flags_grips = 1U << 12U,
    rhino_iterator_flags_phantoms = 1U << 13U,
    rhino_iterator_flags_visible = 1U << 14U,
    rhino_iterator_flags_material = 1U << 15U,
    rhino_iterator_flags_active_in_viewport = 1U << 16U,
    rhino_iterator_flags_inactive_in_viewport = 1U << 17U
} rhino_iterator_flags;

typedef struct rhino_object_filter {
    const int32_t* _Nullable layers;
    size_t layer_count;
    rhino_iterator_flags flags;
    uint32_t types;
    int32_t space;
    int32_t material;
    rhino_uuid viewport;
    rhino_uuid markup;
} rhino_object_filter;

typedef enum rhino_captive_change_kind : uint32_t { rhino_captive_change_kind_capture, rhino_captive_change_kind_release, rhino_captive_change_kind_show_grips } rhino_captive_change_kind;

typedef struct rhino_captive_change {
    rhino_object control;
    rhino_captive_change_kind kind;
    const rhino_uuid* _Nullable captives;
    size_t count;
} rhino_captive_change;

typedef struct rhino_captive_link {
    rhino_uuid id;
    bool live;
    uint8_t reserved[3];
} rhino_captive_link;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ATTRIBUTES]

[[gnu::nothrow]] rhino_status rhino_object_attributes_crc(uint32_t document, uint32_t serial, uint32_t seed, uint32_t* crc);

[[gnu::nothrow]] rhino_status rhino_overrides_read(uint32_t document, const rhino_uuid* _Nullable ids, size_t count, rhino_rows overrides);

[[gnu::nothrow]] rhino_status rhino_default_override_remove(rhino_archive staged, rhino_rows edited);

[[gnu::nothrow]] rhino_status rhino_decal_edit_apply(rhino_archive staged, const rhino_decal_edit* edit, uint32_t* crc, rhino_rows edited);

[[gnu::nothrow]] rhino_status rhino_attributes_decal_edit(void* attributes, const rhino_decal_edit* edit, uint32_t* crc);

[[gnu::nothrow]] rhino_status rhino_attributes_display_modes_read(const void* attributes, rhino_rows entries);

[[gnu::nothrow]] rhino_status rhino_attributes_display_mode_set(void* attributes, rhino_uuid viewport, rhino_uuid mode, bool remove_default);

[[gnu::nothrow]] rhino_status rhino_attributes_apply_parental_control(void* attributes, const void* parent_attributes, const void* parent_layer, uint32_t control_limits);

[[gnu::nothrow]] rhino_status rhino_attributes_markup_id_set(void* attributes, rhino_uuid markup_id);

// --- [DISPLAY]

[[gnu::nothrow]] rhino_status rhino_page_view_groups_sort(uint32_t document, const int32_t* _Nullable indices, size_t count);

[[gnu::nothrow]] rhino_status rhino_object_per_viewport_visible(uint32_t document, uint32_t serial, rhino_uuid viewport, bool* visible);

[[gnu::nothrow]] rhino_status rhino_clipping_dynamic_display_read(rhino_object object, bool* enabled);

[[gnu::nothrow]] rhino_status rhino_clipping_dynamic_display_set(rhino_object object, bool enabled);

// --- [TABLE]

[[gnu::nothrow]] rhino_status rhino_object_replace_keep_grips(uint32_t document, rhino_uuid id, const void* geometry, bool ignore_modes, bool keep_grips);

[[gnu::nothrow]] rhino_status rhino_object_iterator_read(uint32_t document, const rhino_object_filter* filter, rhino_rows serials);

[[gnu::nothrow]] rhino_status rhino_object_ids_read(uint32_t document, const rhino_object_filter* filter, rhino_rows ids);

[[gnu::nothrow]] rhino_status rhino_object_count_read(uint32_t document, const rhino_object_filter* filter, size_t* count);

// --- [CAGES]

[[gnu::nothrow]] rhino_status rhino_control_set(rhino_object object, const void* control, rhino_uuid* id);

[[gnu::nothrow]] rhino_status rhino_cage_add(uint32_t document, const void* cage, const void* _Nullable attributes, rhino_uuid* id);

[[gnu::nothrow]] rhino_status rhino_captives_read(rhino_object object, rhino_uuid* control, rhino_rows captives);

[[gnu::nothrow]] rhino_status rhino_captive_links_read(rhino_object object, rhino_uuid* control, rhino_rows links);

[[gnu::nothrow]] rhino_status rhino_captive_change_apply(const rhino_captive_change* change, rhino_rows changed);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
