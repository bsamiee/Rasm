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

typedef struct rhino_sha1 {
    uint8_t bytes[20];
} rhino_sha1;

typedef struct rhino_display_mode_override {
    uint32_t attributes;
    rhino_uuid viewport;
    rhino_uuid mode;
} rhino_display_mode_override;

typedef enum rhino_decal_edit_kind : uint32_t {
    rhino_decal_edit_kind_update,
    rhino_decal_edit_kind_transform,
    rhino_decal_edit_kind_show,
    rhino_decal_edit_kind_order,
    rhino_decal_edit_kind_cull
} rhino_decal_edit_kind;

typedef union rhino_decal_edit_data {
    const ON_Decal* _Nullable decal;
    rhino_xform transform;
    bool visible;
    int32_t position;
} rhino_decal_edit_data;

typedef struct rhino_decal_edit {
    rhino_decal_edit_kind kind;
    uint32_t crc;
    rhino_decal_edit_data data;
} rhino_decal_edit;

typedef struct rhino_linetype_shape {
    double local_offset;
} rhino_linetype_shape;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTENT]

[[gnu::nothrow]] rhino_status rhino_component_same(const ON_Object* first, const ON_Object* second, bool* same);

[[gnu::nothrow]] rhino_status rhino_component_hash_read(const ON_Object* component, rhino_sha1* hash);

// --- [ATTRIBUTES]

[[gnu::nothrow]] rhino_status rhino_attributes_decal_edit_apply(ON_3dmObjectAttributes* attributes, const rhino_decal_edit* edit, uint32_t* crc);

[[gnu::nothrow]] rhino_status rhino_attributes_display_modes_read(const ON_3dmObjectAttributes* _Nonnull const* _Nullable attributes, size_t count, rhino_rows overrides);

[[gnu::nothrow]] rhino_status rhino_attributes_display_mode_set(ON_3dmObjectAttributes* attributes, rhino_uuid viewport, rhino_uuid mode);

[[gnu::nothrow]] rhino_status rhino_attributes_parental_control_apply(ON_3dmObjectAttributes* attributes, const ON_3dmObjectAttributes* parent, const ON_Layer* parent_layer, uint32_t limits);

[[gnu::nothrow]] rhino_status rhino_attributes_markup_set(ON_3dmObjectAttributes* attributes, rhino_uuid markup);

// --- [LINETYPES]

[[gnu::nothrow]] rhino_status rhino_linetype_taper_set(ON_Linetype* linetype, const rhino_point2d* _Nullable points, size_t count);

[[gnu::nothrow]] rhino_status rhino_linetype_shapes_read(const ON_Linetype* linetype, rhino_rows shapes);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
