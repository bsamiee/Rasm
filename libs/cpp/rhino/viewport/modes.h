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
    int32_t background_style;
    bool has_iso;
    bool custom_render_meshes;
    bool post_gamma;
    uint8_t reserved[1];
} rhino_mode_settings;

typedef struct rhino_mode_edit {
    const DisplayAttrsMgrListDesc* _Nullable appearance;
    const rhino_mode_settings* _Nullable settings;
    const ON_Light* _Nonnull const* _Nullable lights;
    const rhino_mode_row* _Nullable rows;
    size_t light_count;
    size_t row_count;
    bool built_in_appearance;
    bool replaces_lights;
    uint8_t reserved[6];
} rhino_mode_edit;

// --- [PIPELINES]

typedef enum __attribute__((flag_enum)) rhino_pipeline_stage_flags : uint32_t {
    rhino_pipeline_stage_flags_none = 0U,
    rhino_pipeline_stage_flags_frame_buffer = 1U << 0U,
    rhino_pipeline_stage_flags_bounding_box = 1U << 1U,
    rhino_pipeline_stage_flags_clipping_planes = 1U << 2U,
    rhino_pipeline_stage_flags_frustum = 1U << 3U,
    rhino_pipeline_stage_flags_lighting = 1U << 4U,
    rhino_pipeline_stage_flags_background = 1U << 5U,
    rhino_pipeline_stage_flags_middleground = 1U << 6U,
    rhino_pipeline_stage_flags_foreground = 1U << 7U,
    rhino_pipeline_stage_flags_overlays = 1U << 8U,
    rhino_pipeline_stage_flags_post_process = 1U << 9U,
    rhino_pipeline_stage_flags_show = 1U << 10U
} rhino_pipeline_stage_flags;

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
    rhino_status (*on)(void* _Nullable context, const rhino_pipeline_stage* stage);
    void (*_Nullable released)(void* _Nullable context);
    void* _Nullable context;
} rhino_pipeline_callbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TABLE]

[[gnu::nothrow]] rhino_status rhino_display_mode_copy(rhino_uuid source, rhino_uuid id, bool persistent);

[[gnu::nothrow]] rhino_status rhino_display_mode_concept_read(rhino_uuid* mode);

[[gnu::nothrow]] rhino_status rhino_display_mode_pipelines_read(rhino_rows pipelines);

[[gnu::nothrow]] rhino_status rhino_display_mode_publish(const DisplayAttrsMgrListDesc* description, rhino_mode_publication* publication);

// --- [DESCRIPTIONS]

[[gnu::nothrow]] rhino_status rhino_display_mode_read(const DisplayAttrsMgrListDesc* description, rhino_mode_settings* _Nullable settings, rhino_rows rows, rhino_rows lights);

[[gnu::nothrow]] rhino_status rhino_display_mode_edit_apply(DisplayAttrsMgrListDesc* description, const rhino_mode_edit* edit);

// --- [PIPELINES]

[[gnu::nothrow]] rhino_status rhino_pipeline_register(rhino_session* session, const rhino_pipeline* pipeline, rhino_pipeline_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_display_pipeline_find(rhino_uuid pipeline);

[[gnu::nothrow]] rhino_status rhino_display_pipelines_reset(uint32_t document);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
