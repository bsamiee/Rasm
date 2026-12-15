#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_rhino_render_stage : uint32_t {
    rasm_rhino_render_stage_none = 0U,
    rasm_rhino_render_stage_early = 1U << 0U,
    rasm_rhino_render_stage_tone_mapping = 1U << 1U,
    rasm_rhino_render_stage_late = 1U << 2U,
    rasm_rhino_render_stage_gamma = 1U << 3U
} rasm_rhino_render_stage;

typedef enum rasm_rhino_effect_context : uint32_t {
    rasm_rhino_effect_context_production,
    rasm_rhino_effect_context_realtime,
    rasm_rhino_effect_context_viewport,
    rasm_rhino_effect_context_thumbnail,
    rasm_rhino_effect_context_hdr
} rasm_rhino_effect_context;

typedef enum __attribute__((flag_enum)) rasm_rhino_effect_histogram : uint32_t {
    rasm_rhino_effect_histogram_none = 0U,
    rasm_rhino_effect_histogram_before_early = 1U << 0U,
    rasm_rhino_effect_histogram_before_tone_mapping = 1U << 1U,
    rasm_rhino_effect_histogram_after_tone_mapping = 1U << 2U,
    rasm_rhino_effect_histogram_after_late = 1U << 3U
} rasm_rhino_effect_histogram;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_effect_run {
    rasm_rhino_uuid showing_channel;
    rasm_rhino_uuid output_channel;
    rasm_rhino_render_stage stages;
    rasm_rhino_effect_context context;
    rasm_rhino_effect_histogram histograms;
    bool rendering;
    uint8_t reserved[3];
} rasm_rhino_effect_run;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_effects_run(void* window, const rasm_rhino_effect_run* run, const rasm_rhino_pixels* pixels);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_post_effect_report(void* pipeline, int32_t rows, bool* proceed);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
