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

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_override {
    rhino_uuid object_id;
    rhino_uuid viewport;
    rhino_uuid material;
} rhino_override;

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

[[gnu::nothrow]] rhino_status rhino_definition_clipping_drawing_read(uint32_t document, rhino_uuid id, bool* drawing);

[[gnu::nothrow]] rhino_status rhino_decal_edit_apply(rhino_archive staged, const rhino_decal_edit* edit, uint32_t* crc, rhino_rows edited);

[[gnu::nothrow]] rhino_status rhino_control_set(rhino_object object, const void* control, rhino_uuid* id);

[[gnu::nothrow]] rhino_status rhino_captives_read(rhino_object object, rhino_uuid* control, rhino_rows captives);

[[gnu::nothrow]] rhino_status rhino_captive_change_apply(const rhino_captive_change* change, rhino_rows changed);

[[gnu::nothrow]] rhino_status rhino_grips_commit(uint32_t document, const rhino_uuid* _Nullable objects, size_t count, rhino_grip_commit commit, rhino_rows ids);

[[gnu::nothrow]] rhino_status rhino_grips_drag(const rhino_grip_drag* drag);

[[gnu::nothrow]] rhino_status rhino_cage_grip_read(rhino_object object, int32_t r, int32_t s, int32_t t, int32_t* grip);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
