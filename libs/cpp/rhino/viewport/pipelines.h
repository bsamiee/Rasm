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
    void* pipeline;
    rhino_bounding_box* _Nullable bounds;
    rhino_pipeline_stage_flags stage;
    uint32_t reserved;
} rhino_pipeline_stage;

typedef struct rhino_pipeline_callbacks {
    rhino_status (*on)(void* context, const rhino_pipeline_stage* stage);
    void (*released)(void* context);
    void* context;
} rhino_pipeline_callbacks;

typedef struct rhino_frame_fill {
    rhino_color top_left;
    rhino_color bottom_left;
    rhino_color top_right;
    rhino_color bottom_right;
    bool set;
    uint8_t reserved[3];
} rhino_frame_fill;

typedef struct rhino_frame_start {
    rhino_uuid viewport;
    rhino_frame_fill* fill;
    uint32_t document;
    bool page_space;
    uint8_t reserved[3];
} rhino_frame_start;

typedef struct rhino_frame_start_callbacks {
    rhino_status (*on)(void* context, const rhino_frame_start* frame);
    void (*released)(void* context);
    void* context;
} rhino_frame_start_callbacks;

typedef enum __attribute__((flag_enum)) rhino_viewport_flags : uint32_t {
    rhino_viewport_flags_none = 0U,
    rhino_viewport_flags_objects = 1U << 0U,
    rhino_viewport_flags_level_of_detail = 1U << 1U,
    rhino_viewport_flags_samples = 1U << 2U,
    rhino_viewport_flags_model_pose = 1U << 3U,
    rhino_viewport_flags_marked_pose = 1U << 4U,
    rhino_viewport_flags_frame_rate = 1U << 5U,
    rhino_viewport_flags_downgrade = 1U << 6U
} rhino_viewport_flags;

typedef struct rhino_viewport_settings {
    rhino_uuid viewport;
    const rhino_object* _Nullable objects;
    size_t object_count;
    rhino_xform model_pose;
    rhino_xform marked_pose;
    int32_t mark;
    uint32_t level_of_detail;
    double frame_rate;
    int32_t samples;
    rhino_viewport_flags flags;
    uint32_t document;
    bool downgrade;
    uint8_t reserved[3];
} rhino_viewport_settings;

// --- [MODES]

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

// --- [PIPELINES]

[[gnu::nothrow]] rhino_status rhino_pipeline_register(rhino_session* session, const rhino_pipeline* pipeline, rhino_pipeline_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_frame_start_add(rhino_session* session, rhino_frame_start_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_viewport_settings_add(rhino_session* session, const rhino_viewport_settings* settings, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_display_mode_pipeline_read(rhino_uuid mode, rhino_uuid* pipeline);

[[gnu::nothrow]] rhino_status rhino_display_mode_pipelines_read(rhino_rows rows);

[[gnu::nothrow]] rhino_status rhino_display_pipeline_require(rhino_uuid pipeline);

[[gnu::nothrow]] rhino_status rhino_display_pipelines_reset(uint32_t document);

[[gnu::nothrow]] rhino_status rhino_viewport_frame_rate_read(uint32_t document, rhino_uuid viewport, uint32_t* frames_per_second);

// --- [MODES]

[[gnu::nothrow]] rhino_status rhino_display_mode_rows_read(rhino_uuid mode, bool factory, rhino_rows rows);

[[gnu::nothrow]] rhino_status rhino_display_mode_rows_write(rhino_uuid mode, const rhino_mode_row* _Nullable rows, size_t count);

[[gnu::nothrow]] rhino_status rhino_display_mode_rows_rebase(rhino_uuid mode, rhino_uuid basis, bool prefer_factory, const rhino_mode_row* _Nullable rows, size_t count);

[[gnu::nothrow]] rhino_status rhino_display_mode_copy(rhino_uuid source, rhino_uuid id, bool persistent);

[[gnu::nothrow]] rhino_status rhino_display_mode_concept_read(rhino_uuid* mode);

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
