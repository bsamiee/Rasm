#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_mode_row {
    rhino_text section;
    rhino_text key;
    rhino_text value;
} rhino_mode_row;

typedef enum rhino_mode_publication : int32_t { rhino_mode_publication_unchanged = 0, rhino_mode_publication_host = 1, rhino_mode_publication_payload = 2 } rhino_mode_publication;

typedef enum rhino_mode_dynamic_range : int32_t { rhino_mode_dynamic_range_standard = 0, rhino_mode_dynamic_range_float16 = 1, rhino_mode_dynamic_range_float32 = 2 } rhino_mode_dynamic_range;

typedef struct rhino_mode_rendering {
    double ssao_radius_multiplier;
    rhino_mode_dynamic_range dynamic_range;
    bool custom_render_meshes;
    bool post_gamma;
    bool surface_color;
    uint8_t reserved;
} rhino_mode_rendering;

typedef enum rhino_mode_iso_capacity : int32_t { rhino_mode_iso_capacity_bands = 10 } rhino_mode_iso_capacity;

typedef struct rhino_mode_iso {
    rhino_point point;
    rhino_vector direction;
    double gap_size;
    double falloff;
    double rotation_radians;
    rhino_color gap_color;
    int32_t mode;
    int32_t frequency;
    int32_t used_band_count;
    bool discard_gap;
    uint8_t reserved[7];
} rhino_mode_iso;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MODES]

[[gnu::nothrow]] rhino_status rhino_display_mode_rows_read(rhino_uuid mode, bool factory, rhino_rows rows);

[[gnu::nothrow]] rhino_status rhino_display_mode_copy(rhino_uuid source, rhino_uuid id, bool persistent);

[[gnu::nothrow]] rhino_status rhino_display_mode_concept_read(rhino_uuid* mode);

[[gnu::nothrow]] rhino_status rhino_display_mode_pipeline_read(rhino_uuid mode, rhino_uuid* pipeline);

[[gnu::nothrow]] rhino_status rhino_display_mode_pipelines_read(rhino_rows rows);

// --- [DRAFTS]

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_defaults(void* draft);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_appearance(void* target, const void* source);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_publish(const void* draft, rhino_mode_publication* publication);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_rows_read(const void* draft, rhino_rows rows);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_rows_write(void* draft, rhino_uuid mode, const rhino_mode_row* _Nullable rows, size_t count);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_lights_read(const void* draft, rhino_owned_rows rows);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_light_geometry_write(void* draft, const void* _Nonnull const* _Nullable lights, size_t count);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_rendering_read(const void* draft, rhino_mode_rendering* rendering);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_rendering_write(void* draft, rhino_mode_rendering rendering);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_iso_read(const void* draft, rhino_mode_iso* iso, rhino_rows bands);

[[gnu::nothrow]] rhino_status rhino_display_mode_draft_iso_write(void* draft, const rhino_mode_iso* _Nullable iso, const rhino_color* _Nullable bands, size_t count);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
