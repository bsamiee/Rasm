#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_captive_change_kind : uint32_t { rhino_captive_change_kind_capture, rhino_captive_change_kind_release, rhino_captive_change_kind_show_grips } rhino_captive_change_kind;

typedef struct rhino_captive_change {
    rhino_object control;
    rhino_captive_change_kind kind;
    const rhino_uuid* _Nullable captives;
    size_t count;
} rhino_captive_change;

typedef struct rhino_captive {
    rhino_uuid id;
    bool live;
    uint8_t reserved[3];
} rhino_captive;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DISPLAY]

[[gnu::nothrow]] rhino_status rhino_object_per_viewport_visible(uint32_t document, uint32_t serial, rhino_uuid viewport, bool* visible);

[[gnu::nothrow]] rhino_status rhino_clipping_dynamic_display_read(rhino_object object, bool* enabled);

[[gnu::nothrow]] rhino_status rhino_clipping_dynamic_display_set(rhino_object object, bool enabled);

// --- [TABLE]

[[gnu::nothrow]] rhino_status rhino_object_replace_keep_grips(uint32_t document, rhino_uuid id, const void* geometry, bool ignore_modes, bool keep_grips);

// --- [CAGES]

[[gnu::nothrow]] rhino_status rhino_control_set(rhino_object object, const void* control, const void* _Nullable attributes, rhino_uuid* id);

[[gnu::nothrow]] rhino_status rhino_captives_read(rhino_object object, rhino_uuid* control, rhino_rows captives);

[[gnu::nothrow]] rhino_status rhino_captive_change_apply(const rhino_captive_change* change, rhino_rows changed);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
