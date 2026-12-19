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

typedef enum rhino_grip_commit : uint32_t { rhino_grip_commit_in_place, rhino_grip_commit_copies, rhino_grip_commit_grouped_copies } rhino_grip_commit;

// --- [MODELS] --------------------------------------------------------------------------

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

typedef struct rhino_grip_drag {
    rhino_object owner;
    uint32_t reserved;
    const int32_t* _Nullable grips;
    size_t count;
    rhino_line pointer;
    rhino_vector delta;
    rhino_uuid viewport;
} rhino_grip_drag;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
