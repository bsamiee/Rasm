#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_captive_change : uint32_t { rhino_captive_change_capture, rhino_captive_change_release, rhino_captive_change_show_grips } rhino_captive_change;

typedef struct rhino_captive {
    rhino_uuid id;
    bool live;
    uint8_t reserved[3];
} rhino_captive;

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

// --- [TABLE]

[[gnu::nothrow]] rhino_status rhino_object_geometry_set(
    rhino_object object, const ON_Geometry* geometry, const ON_3dmObjectAttributes* _Nullable attributes, bool ignore_modes, bool keep_grips, rhino_uuid* id);

// --- [DISPLAY]

[[gnu::nothrow]] rhino_status rhino_clipping_dynamic_display_set(rhino_object object, const bool* _Nullable enabled, bool* held);

// --- [CAPTIVES]

[[gnu::nothrow]] rhino_status rhino_captives_read(rhino_object object, rhino_uuid* control, rhino_rows captives);

[[gnu::nothrow]] rhino_status rhino_captives_change(rhino_object control, rhino_captive_change change, const rhino_uuid* _Nullable captives, size_t count, rhino_rows changed, int32_t* refused);

// --- [GRIPS]

[[gnu::nothrow]] rhino_status rhino_grips_drag(uint32_t document, rhino_uuid viewport, rhino_line pointer, rhino_vector delta, const uint32_t* _Nullable grips, size_t count, int32_t* refused);

[[gnu::nothrow]] rhino_status rhino_grip_find(rhino_object owner, rhino_grip_cv cv, uint32_t* grip);

[[gnu::nothrow]] rhino_status rhino_grip_read(uint32_t document, uint32_t grip, bool wrap, rhino_rows cvs, rhino_rows neighbors);

[[gnu::nothrow]] rhino_status rhino_grip_xform_set(uint32_t document, uint32_t grip, const bool* _Nullable enabled, rhino_grip_xform* xform);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
