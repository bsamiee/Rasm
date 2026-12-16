#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_decal_edit_kind : uint32_t {
    rasm_rhino_decal_edit_kind_update,
    rasm_rhino_decal_edit_kind_transform,
    rasm_rhino_decal_edit_kind_show,
    rasm_rhino_decal_edit_kind_order,
    rasm_rhino_decal_edit_kind_cull
} rasm_rhino_decal_edit_kind;

typedef enum rasm_rhino_captive_change_kind : uint32_t {
    rasm_rhino_captive_change_kind_capture,
    rasm_rhino_captive_change_kind_release,
    rasm_rhino_captive_change_kind_show_grips
} rasm_rhino_captive_change_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_override {
    rasm_rhino_uuid object_id;
    rasm_rhino_uuid viewport;
    rasm_rhino_uuid material;
} rasm_rhino_override;

typedef union rasm_rhino_decal_edit_data {
    const void* _Nullable decal;
    rasm_rhino_xform transform;
    bool visible;
    int32_t position;
} rasm_rhino_decal_edit_data;

typedef struct rasm_rhino_decal_edit {
    rasm_rhino_decal_edit_kind kind;
    uint32_t crc;
    rasm_rhino_decal_edit_data data;
} rasm_rhino_decal_edit;

typedef struct rasm_rhino_captive_change {
    rasm_rhino_object control;
    uint32_t reserved0;
    const rasm_rhino_uuid* captives;
    size_t count;
    rasm_rhino_captive_change_kind kind;
    uint32_t reserved1;
} rasm_rhino_captive_change;

typedef struct rasm_rhino_grip_drag {
    rasm_rhino_object owner;
    uint32_t reserved;
    const int32_t* grips;
    size_t count;
    rasm_rhino_line pointer;
    rasm_rhino_vector delta;
    rasm_rhino_uuid viewport;
} rasm_rhino_grip_drag;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_overrides_read(uint32_t document, const rasm_rhino_uuid* _Nullable ids, size_t count, rasm_rhino_rows overrides);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_default_override_remove(rasm_rhino_archive staged, rasm_rhino_rows edited);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_decal_edit_apply(rasm_rhino_archive staged, const rasm_rhino_decal_edit* edit, uint32_t* crc, rasm_rhino_rows edited);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_control_set(rasm_rhino_object object, const void* control, rasm_rhino_uuid* id);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_captives_read(rasm_rhino_object object, rasm_rhino_uuid* control, rasm_rhino_rows captives);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_captive_change_apply(const rasm_rhino_captive_change* change, rasm_rhino_rows changed);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_grips_commit(uint32_t document, const rasm_rhino_uuid* objects, size_t count, bool copies, bool regroups, rasm_rhino_rows ids);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_grips_drag(const rasm_rhino_grip_drag* drag);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cage_grip_read(rasm_rhino_object object, int32_t along_r, int32_t along_s, int32_t along_t, int32_t* grip);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
