#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/objects.h"
#include "rhino/values/rows.h"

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

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_overrides_read(uint32_t document, const rasm_rhino_uuid* _Nullable ids, size_t count, rasm_rhino_rows overrides);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_default_override_remove(void* staged);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_decal_edit_apply(void* staged, const rasm_rhino_decal_edit* edit, uint32_t* crc);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
