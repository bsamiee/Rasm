#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_rhino_pipeline_stage_flags : uint32_t {
    rasm_rhino_pipeline_stage_flags_none = 0U,
    rasm_rhino_pipeline_stage_flags_frame_buffer = 1U << 0U,
    rasm_rhino_pipeline_stage_flags_bounding_box = 1U << 1U,
    rasm_rhino_pipeline_stage_flags_clipping_planes = 1U << 2U,
    rasm_rhino_pipeline_stage_flags_frustum = 1U << 3U,
    rasm_rhino_pipeline_stage_flags_lighting = 1U << 4U,
    rasm_rhino_pipeline_stage_flags_background = 1U << 5U,
    rasm_rhino_pipeline_stage_flags_middleground = 1U << 6U,
    rasm_rhino_pipeline_stage_flags_foreground = 1U << 7U,
    rasm_rhino_pipeline_stage_flags_overlays = 1U << 8U,
    rasm_rhino_pipeline_stage_flags_post_process = 1U << 9U,
    rasm_rhino_pipeline_stage_flags_show = 1U << 10U
} rasm_rhino_pipeline_stage_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_viewport_flags : uint32_t {
    rasm_rhino_viewport_flags_none = 0U,
    rasm_rhino_viewport_flags_objects = 1U << 0U,
    rasm_rhino_viewport_flags_level_of_detail = 1U << 1U,
    rasm_rhino_viewport_flags_samples = 1U << 2U,
    rasm_rhino_viewport_flags_model_pose = 1U << 3U,
    rasm_rhino_viewport_flags_marked_pose = 1U << 4U,
    rasm_rhino_viewport_flags_frame_rate = 1U << 5U
} rasm_rhino_viewport_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_pipeline {
    rasm_rhino_uuid id;
    rasm_rhino_text name;
    rasm_rhino_pipeline_stage_flags replaced;
    rasm_rhino_pipeline_stage_flags observed;
    bool wireframe;
    bool shaded;
    uint8_t reserved[6];
} rasm_rhino_pipeline;

typedef struct rasm_rhino_pipeline_stage {
    void* pipeline;
    rasm_rhino_bounding_box* _Nullable bounds;
    rasm_rhino_pipeline_stage_flags stage;
    uint32_t reserved;
} rasm_rhino_pipeline_stage;

typedef struct rasm_rhino_pipeline_callbacks {
    rasm_rhino_status (*on)(void* context, const rasm_rhino_pipeline_stage* stage);
    void (*released)(void* context);
    void* context;
} rasm_rhino_pipeline_callbacks;

typedef struct rasm_rhino_viewport_settings {
    rasm_rhino_uuid viewport;
    const rasm_rhino_object* _Nullable objects;
    size_t object_count;
    rasm_rhino_xform model_pose;
    rasm_rhino_xform marked_pose;
    int32_t mark;
    uint32_t level_of_detail;
    double frame_rate;
    int32_t samples;
    rasm_rhino_viewport_flags flags;
    bool downgrade;
    uint8_t reserved[7];
} rasm_rhino_viewport_settings;

typedef struct rasm_rhino_mode_row {
    rasm_rhino_text section;
    rasm_rhino_text key;
    rasm_rhino_text value;
} rasm_rhino_mode_row;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_mode_rows_read(rasm_rhino_uuid mode, bool factory, rasm_rhino_rows rows);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_mode_rows_write(rasm_rhino_uuid mode, const rasm_rhino_mode_row* _Nullable rows, size_t count);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_mode_identity_set(rasm_rhino_uuid mode, rasm_rhino_uuid id, bool persistent);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_mode_pipeline_read(rasm_rhino_uuid mode, rasm_rhino_uuid* pipeline);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_pipelines_reset(uint32_t document);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
