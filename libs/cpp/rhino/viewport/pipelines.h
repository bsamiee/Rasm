#pragma once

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

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_pipeline_register(rhino_session* session, const rhino_pipeline* pipeline, rhino_pipeline_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_frame_start_add(rhino_session* session, rhino_frame_start_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_display_pipeline_find(rhino_uuid pipeline);

[[gnu::nothrow]] rhino_status rhino_display_pipelines_reset(uint32_t document);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
