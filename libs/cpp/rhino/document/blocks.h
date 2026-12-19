#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_layer_look {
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
} rhino_layer_look;

typedef struct rhino_linked_layer {
    rhino_uuid id;
    rhino_layer_look authored;
    rhino_layer_look current;
} rhino_linked_layer;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_linked_layers_read(uint32_t document, rhino_uuid definition, const rhino_uuid* _Nullable nested, size_t count, rhino_rows layers);

[[gnu::nothrow]] rhino_status rhino_block_keep(uint32_t document, rhino_uuid definition, const rhino_text* _Nullable name);

[[gnu::nothrow]] rhino_status rhino_block_copy_linked_reference(uint32_t document, rhino_uuid definition, const rhino_text* _Nullable name, bool update, rhino_uuid* copied_id);

[[gnu::nothrow]] rhino_status rhino_block_purge_cyclic(uint32_t document, int32_t* purged);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
