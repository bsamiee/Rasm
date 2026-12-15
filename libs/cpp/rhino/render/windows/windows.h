#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_render_file_result : uint32_t {
    rasm_rhino_render_file_result_success,
    rasm_rhino_render_file_result_open_read_fail,
    rasm_rhino_render_file_result_open_write_fail,
    rasm_rhino_render_file_result_read_fail,
    rasm_rhino_render_file_result_write_fail,
    rasm_rhino_render_file_result_read_exception,
    rasm_rhino_render_file_result_write_exception,
    rasm_rhino_render_file_result_wrong_renderer
} rasm_rhino_render_file_result;

typedef enum rasm_rhino_channel_source_kind : uint32_t {
    rasm_rhino_channel_source_kind_window,
    rasm_rhino_channel_source_kind_channel,
    rasm_rhino_channel_source_kind_effect
} rasm_rhino_channel_source_kind;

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

typedef struct rasm_rhino_channel_source {
    void* source;
    rasm_rhino_uuid channel;
    rasm_rhino_channel_source_kind kind;
    uint32_t reserved;
} rasm_rhino_channel_source;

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

// --- [WINDOWS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_create(uint32_t document, const void* view, int32_t width, int32_t height, void* _Nullable* _Nonnull window);

[[gnu::nothrow]] void rasm_rhino_render_window_destroy(void* _Nullable window);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_channel_add(void* window, rasm_rhino_uuid channel, uint32_t pixel_size);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_channel_show(void* window, rasm_rhino_uuid channel);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_save(const void* window, rasm_rhino_text filename, rasm_rhino_uuid renderer, bool saves_alpha, rasm_rhino_render_file_result* result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_frame_write(const void* window, rasm_rhino_text filename, rasm_rhino_render_file_result* result);

// --- [CHANNELS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_channel_read(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_channel_write(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels);

// --- [EFFECTS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_effects_run(void* window, const rasm_rhino_effect_run* run, const rasm_rhino_pixels* pixels);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_post_effect_report(void* pipeline, int32_t rows, bool* proceed);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
