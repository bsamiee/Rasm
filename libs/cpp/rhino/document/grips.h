#pragma once

#include <stdbool.h>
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

typedef enum rhino_grip_commit : uint32_t { rhino_grip_commit_in_place, rhino_grip_commit_copies, rhino_grip_commit_grouped_copies } rhino_grip_commit;

typedef struct rhino_grip_owner {
    uint32_t owner_serial;
    uint32_t grip_serial;
} rhino_grip_owner;

typedef struct rhino_grip_prepare {
    void* _Nullable context;
    rhino_status (*_Nullable before_owner)(void* _Nullable context, uint32_t owner_serial);
} rhino_grip_prepare;

typedef struct rhino_grip_update {
    rhino_uuid owner;
    rhino_uuid installed;
    uint32_t owner_serial;
    uint32_t installed_serial;
} rhino_grip_update;

typedef struct rhino_grip_morph {
    void* _Nullable context;
    rhino_point (*_Nullable morph_point)(void* _Nullable context, rhino_point point);
    double tolerance;
    bool preserve_structure;
    bool quick_preview;
    uint8_t reserved[6];
} rhino_grip_morph;

typedef enum rhino_grip_cv_kind : uint32_t { rhino_grip_cv_kind_curve, rhino_grip_cv_kind_surface, rhino_grip_cv_kind_cage, rhino_grip_cv_kind_mesh, rhino_grip_cv_kind_subd } rhino_grip_cv_kind;

typedef struct rhino_grip_cv {
    rhino_grip_cv_kind kind;
    int32_t i;
    int32_t j;
    int32_t k;
} rhino_grip_cv;

typedef struct rhino_grip_xform {
    rhino_xform value;
    bool full;
    uint8_t reserved[7];
} rhino_grip_xform;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITING]

[[gnu::nothrow]] rhino_status rhino_grips_update(
    uint32_t document, const rhino_grip_owner* _Nullable owners, size_t count, rhino_grip_commit commit, bool keep_stationary, rhino_grip_prepare prepare, rhino_status* stopped, rhino_rows updates);

[[gnu::nothrow]] rhino_status rhino_grips_drag(uint32_t document, rhino_uuid viewport, rhino_line pointer, rhino_vector delta, const uint32_t* _Nullable grips, size_t count);

[[gnu::nothrow]] rhino_status rhino_grips_morph(rhino_object owner, const int32_t* _Nullable grips, size_t count, const void* morph);

[[gnu::nothrow]] rhino_status rhino_grips_morph_callback(rhino_object owner, const int32_t* _Nullable grips, size_t count, const rhino_grip_morph* morph);

[[gnu::nothrow]] rhino_status rhino_grips_delete(uint32_t document, const uint32_t* _Nullable grips, size_t count);

// --- [CONTROL_POINTS]

[[gnu::nothrow]] rhino_status rhino_grip_find(rhino_object owner, rhino_grip_cv cv, uint32_t* grip);

[[gnu::nothrow]] rhino_status rhino_grip_cvs_read(uint32_t document, uint32_t grip, rhino_rows cvs);

[[gnu::nothrow]] rhino_status rhino_grip_neighbors_read(uint32_t document, uint32_t grip, bool wrap, rhino_rows neighbors);

// --- [TRANSFORMS]

[[gnu::nothrow]] rhino_status rhino_grip_xform_read(uint32_t document, uint32_t grip, rhino_grip_xform* xform);

[[gnu::nothrow]] rhino_status rhino_grip_xform_enable(uint32_t document, uint32_t grip, bool enabled);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
