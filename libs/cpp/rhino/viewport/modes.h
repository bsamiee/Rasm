#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"
#include "rhino/views.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MODES]

typedef struct rhino_mode_row {
    rhino_text section;
    rhino_text key;
    rhino_text value;
} rhino_mode_row;

typedef enum rhino_mode_publication : int32_t { rhino_mode_publication_unchanged = 0, rhino_mode_publication_host = 1, rhino_mode_publication_payload = 2 } rhino_mode_publication;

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
    rhino_color bands[10];
    bool discard_gap;
    uint8_t reserved[7];
} rhino_mode_iso;

typedef struct rhino_mode_settings {
    double ssao_radius_multiplier;
    rhino_mode_iso iso;
    bool has_iso;
    bool custom_render_meshes;
    bool post_gamma;
    uint8_t reserved[5];
} rhino_mode_settings;

// --- [PIPELINES]

typedef struct rhino_pipeline {
    rhino_uuid id;
    rhino_text name;
    rhino_pipeline_stage_flags replaced;
    rhino_pipeline_stage_flags observed;
    bool wireframe;
    bool shaded;
    uint8_t reserved[6];
} rhino_pipeline;

typedef struct rhino_pipeline_stage {
    CRhinoDisplayPipeline* pipeline;
    rhino_bounding_box* _Nullable bounds;
    rhino_pipeline_stage_flags stage;
    uint32_t reserved;
} rhino_pipeline_stage;

typedef struct rhino_pipeline_callbacks {
    rhino_status (*on)(void* context, const rhino_pipeline_stage* stage);
    void (*released)(void* context);
    void* context;
} rhino_pipeline_callbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TABLE]

[[gnu::nothrow]] rhino_status rhino_display_mode_copy(rhino_uuid source, rhino_uuid id, bool persistent);

[[gnu::nothrow]] rhino_status rhino_display_mode_concept_read(rhino_uuid* mode);

[[gnu::nothrow]] rhino_status rhino_display_mode_pipelines_read(rhino_rows pipelines);

[[gnu::nothrow]] rhino_status rhino_display_mode_publish(const DisplayAttrsMgrListDesc* description, rhino_mode_publication* publication);

// --- [DESCRIPTIONS]

[[gnu::nothrow]] rhino_status rhino_display_mode_appearance_set(DisplayAttrsMgrListDesc* description, const DisplayAttrsMgrListDesc* _Nullable source);

[[gnu::nothrow]] rhino_status rhino_display_mode_rows_read(const DisplayAttrsMgrListDesc* description, rhino_rows rows);

[[gnu::nothrow]] rhino_status rhino_display_mode_rows_write(DisplayAttrsMgrListDesc* description, const rhino_mode_row* _Nullable rows, size_t count);

[[gnu::nothrow]] rhino_status rhino_display_mode_settings_read(const DisplayAttrsMgrListDesc* description, rhino_mode_settings* settings);

[[gnu::nothrow]] rhino_status rhino_display_mode_settings_write(DisplayAttrsMgrListDesc* description, const rhino_mode_settings* settings);

[[gnu::nothrow]] rhino_status rhino_display_mode_lights_read(const DisplayAttrsMgrListDesc* description, rhino_rows lights);

[[gnu::nothrow]] rhino_status rhino_display_mode_lights_write(DisplayAttrsMgrListDesc* description, const ON_Light* _Nonnull const* _Nullable lights, size_t count);

// --- [PIPELINES]

[[gnu::nothrow]] rhino_status rhino_pipeline_register(rhino_session* session, const rhino_pipeline* pipeline, rhino_pipeline_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_display_pipeline_find(rhino_uuid pipeline);

[[gnu::nothrow]] rhino_status rhino_display_pipelines_reset(uint32_t document);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
