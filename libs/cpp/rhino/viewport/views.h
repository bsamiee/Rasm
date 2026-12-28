#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [VIEWPORTS]

typedef struct rhino_viewport_edit {
    const CRhinoViewport* _Nullable state;
    const ON_Viewport* _Nullable projection;
    const bool* _Nullable construction_z_axis;
    bool records_projection;
    uint8_t reserved[7];
} rhino_viewport_edit;

typedef enum __attribute__((flag_enum)) rhino_viewport_flags : uint32_t {
    rhino_viewport_flags_none = 0U,
    rhino_viewport_flags_objects = 1U << 0U,
    rhino_viewport_flags_level_of_detail = 1U << 1U,
    rhino_viewport_flags_samples = 1U << 2U,
    rhino_viewport_flags_model_xform = 1U << 3U,
    rhino_viewport_flags_marked_object_xform = 1U << 4U,
    rhino_viewport_flags_frame_rate = 1U << 5U,
    rhino_viewport_flags_downgrade = 1U << 6U
} rhino_viewport_flags;

typedef struct rhino_viewport_settings {
    rhino_uuid viewport;
    const rhino_object* _Nullable objects;
    size_t object_count;
    rhino_xform model_xform;
    rhino_xform marked_object_xform;
    int32_t mark;
    uint32_t level_of_detail;
    double frame_rate;
    int32_t samples;
    rhino_viewport_flags flags;
    uint32_t document;
    bool downgrade;
    uint8_t reserved[3];
} rhino_viewport_settings;

// --- [APPLICATION]

typedef struct rhino_view_aids {
    int32_t axes_icon_length;
    int32_t axes_icon_label_radius;
    bool uv_indicators;
    uint8_t reserved[3];
} rhino_view_aids;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VIEWPORTS]

[[gnu::nothrow]] rhino_status rhino_viewport_edit_apply(uint32_t document, rhino_uuid viewport, const rhino_viewport_edit* edit);

[[gnu::nothrow]] rhino_status rhino_viewport_settings_add(rhino_session* session, const rhino_viewport_settings* settings, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_perspective_match(uint32_t view, const rhino_point* world, const rhino_screen_point* screen, size_t count, ON_Viewport* viewport);

[[gnu::nothrow]] rhino_status rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content);

// --- [APPLICATION]

[[gnu::nothrow]] rhino_status rhino_view_aids_exchange(const bool* _Nullable uv_indicators, rhino_view_aids* prior);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
