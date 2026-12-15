#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_rhino_pipeline_stages : uint32_t {
    rasm_rhino_pipeline_stages_none = 0U,
    rasm_rhino_pipeline_stages_frame_buffer = 1U << 0U,
    rasm_rhino_pipeline_stages_bounding_box = 1U << 1U,
    rasm_rhino_pipeline_stages_clipping_planes = 1U << 2U,
    rasm_rhino_pipeline_stages_frustum = 1U << 3U,
    rasm_rhino_pipeline_stages_lighting = 1U << 4U,
    rasm_rhino_pipeline_stages_background = 1U << 5U,
    rasm_rhino_pipeline_stages_middleground = 1U << 6U,
    rasm_rhino_pipeline_stages_foreground = 1U << 7U,
    rasm_rhino_pipeline_stages_overlays = 1U << 8U,
    rasm_rhino_pipeline_stages_post_process = 1U << 9U,
    rasm_rhino_pipeline_stages_show = 1U << 10U
} rasm_rhino_pipeline_stages;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_pipeline {
    rasm_rhino_uuid id;
    rasm_rhino_text name;
    rasm_rhino_pipeline_stages replaced;
    rasm_rhino_pipeline_stages observed;
    bool wireframe;
    bool shaded;
    uint8_t reserved[6];
} rasm_rhino_pipeline;

typedef struct rasm_rhino_pipeline_stage {
    void* pipeline;
    rasm_rhino_bounding_box* _Nullable bounds;
    rasm_rhino_pipeline_stages stage;
    uint32_t reserved;
} rasm_rhino_pipeline_stage;

typedef struct rasm_rhino_pipeline_callbacks {
    rasm_rhino_status (*on)(void* context, const rasm_rhino_pipeline_stage* stage);
    void (*released)(void* context);
    void* context;
} rasm_rhino_pipeline_callbacks;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
