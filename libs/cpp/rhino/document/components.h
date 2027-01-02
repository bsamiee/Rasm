#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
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

typedef struct rhino_sha1 {
    uint8_t bytes[20];
} rhino_sha1;

typedef struct rhino_display_mode_override {
    uint32_t attributes;
    rhino_uuid viewport;
    rhino_uuid mode;
} rhino_display_mode_override;

typedef enum rhino_attributes_edit_kind : uint32_t {
    rhino_attributes_edit_kind_decal_update,
    rhino_attributes_edit_kind_decal_transform,
    rhino_attributes_edit_kind_decal_show,
    rhino_attributes_edit_kind_decal_order,
    rhino_attributes_edit_kind_decal_cull,
    rhino_attributes_edit_kind_display_mode,
    rhino_attributes_edit_kind_parental_control,
    rhino_attributes_edit_kind_markup,
    rhino_attributes_edit_kind_restore_frames
} rhino_attributes_edit_kind;

typedef struct rhino_parental_control {
    const ON_3dmObjectAttributes* parent;
    const ON_Layer* parent_layer;
    uint32_t limits;
    uint32_t reserved;
} rhino_parental_control;

typedef struct rhino_attribute_frames {
    const ON_3dmObjectAttributes* _Nullable origin;
    rhino_xform outward;
    rhino_xform inward;
} rhino_attribute_frames;

typedef union rhino_attributes_edit_data {
    const ON_Decal* _Nullable decal;
    rhino_xform transform;
    bool visible;
    int32_t position;
    rhino_display_mode_override display_mode;
    rhino_parental_control parental_control;
    rhino_uuid markup;
    const rhino_attribute_frames* _Nullable frames;
} rhino_attributes_edit_data;

typedef struct rhino_attributes_edit {
    rhino_attributes_edit_kind kind;
    uint32_t decal_crc;
    rhino_attributes_edit_data data;
} rhino_attributes_edit;

typedef struct rhino_layer_settings {
    rhino_color color;
    rhino_color plot_color;
    double plot_weight_mm;
    rhino_uuid render_material_id;
    rhino_text linetype_name;
    rhino_text section_style_name;
    int32_t linetype_index;
    bool visible;
    bool locked;
    bool model_visible;
    bool persistent_visibility;
    bool new_detail_on;
    bool has_plot_color;
    uint8_t reserved[6];
} rhino_layer_settings;

typedef struct rhino_linked_layer {
    rhino_uuid id;
    rhino_layer_settings reference_file;
    rhino_layer_settings current;
} rhino_linked_layer;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_component_hash_read(const ON_Object* component, rhino_sha1* hash);

// --- [ATTRIBUTES]

[[gnu::nothrow]] rhino_status rhino_attributes_display_modes_read(const ON_3dmObjectAttributes* _Nonnull const* _Nullable attributes, size_t count, rhino_rows overrides);

[[gnu::nothrow]] rhino_status rhino_attributes_edit_apply(ON_3dmObjectAttributes* attributes, const rhino_attributes_edit* edit, uint32_t* decal_crc);

// --- [LINETYPES]

[[gnu::nothrow]] rhino_status rhino_linetype_taper_set(ON_Linetype* linetype, const rhino_point2d* _Nullable points, size_t count);

[[gnu::nothrow]] rhino_status rhino_linetype_shapes_read(const ON_Linetype* linetype, rhino_rows offsets);

// --- [LAYERS]

[[gnu::nothrow]] rhino_status rhino_layer_viewports_set(const ON_Layer* source, ON_Layer* _Nullable destination, uint32_t* crc);

// --- [BLOCKS]

[[gnu::nothrow]] rhino_status rhino_block_linked_layers_read(uint32_t document, rhino_uuid definition, const rhino_uuid* _Nullable nested, size_t count, rhino_rows layers, int32_t* refused);

[[gnu::nothrow]] rhino_status rhino_block_promote(uint32_t document, rhino_uuid definition, rhino_text name);

[[gnu::nothrow]] rhino_status rhino_block_linked_copy(uint32_t document, rhino_uuid definition, rhino_text name, bool update, rhino_uuid* copy);

[[gnu::nothrow]] rhino_status rhino_block_cyclic_purge(uint32_t document, int32_t* purged);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
