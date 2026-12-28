#pragma once

#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WINDOWS]

typedef enum rhino_focal_blur : uint32_t { rhino_focal_blur_none, rhino_focal_blur_automatic, rhino_focal_blur_manual } rhino_focal_blur;

typedef struct rhino_render_view {
    void* viewport;
    double blur_distance;
    double blur_aperture;
    double blur_jitter;
    uint32_t blur_samples;
    rhino_focal_blur blur;
} rhino_render_view;

typedef enum rhino_render_outcome : uint32_t { rhino_render_outcome_completed, rhino_render_outcome_canceled, rhino_render_outcome_failed } rhino_render_outcome;

typedef enum rhino_render_file_result : uint32_t {
    rhino_render_file_result_success,
    rhino_render_file_result_open_read_fail,
    rhino_render_file_result_open_write_fail,
    rhino_render_file_result_read_fail,
    rhino_render_file_result_write_fail,
    rhino_render_file_result_read_exception,
    rhino_render_file_result_write_exception,
    rhino_render_file_result_wrong_renderer
} rhino_render_file_result;

typedef struct rhino_render_file {
    rhino_text filename;
    rhino_uuid renderer;
    bool frame_buffer;
    bool saves_alpha;
    uint8_t reserved[6];
} rhino_render_file;

// --- [CHANNELS]

typedef enum rhino_channel_source_kind : uint32_t { rhino_channel_source_kind_window, rhino_channel_source_kind_channel, rhino_channel_source_kind_effect } rhino_channel_source_kind;

typedef struct rhino_channel_source {
    void* _Nullable source;
    rhino_uuid session;
    rhino_uuid channel;
    rhino_channel_source_kind kind;
    uint32_t reserved;
} rhino_channel_source;

// --- [EFFECTS]

typedef enum __attribute__((flag_enum)) rhino_render_stage_flags : uint32_t {
    rhino_render_stage_flags_none = 0U,
    rhino_render_stage_flags_early = 1U << 0U,
    rhino_render_stage_flags_tone_mapping = 1U << 1U,
    rhino_render_stage_flags_late = 1U << 2U,
    rhino_render_stage_flags_gamma = 1U << 3U
} rhino_render_stage_flags;

typedef enum rhino_effect_context : uint32_t {
    rhino_effect_context_production,
    rhino_effect_context_realtime,
    rhino_effect_context_viewport,
    rhino_effect_context_thumbnail,
    rhino_effect_context_hdr
} rhino_effect_context;

typedef enum __attribute__((flag_enum)) rhino_effect_histogram_flags : uint32_t {
    rhino_effect_histogram_flags_none = 0U,
    rhino_effect_histogram_flags_before_early = 1U << 0U,
    rhino_effect_histogram_flags_before_tone_mapping = 1U << 1U,
    rhino_effect_histogram_flags_after_tone_mapping = 1U << 2U,
    rhino_effect_histogram_flags_after_late = 1U << 3U
} rhino_effect_histogram_flags;

typedef struct rhino_effect_run {
    rhino_uuid showing_channel;
    rhino_uuid output_channel;
    rhino_render_stage_flags stages;
    rhino_effect_context context;
    rhino_effect_histogram_flags histograms;
    bool rendering;
    uint8_t reserved[3];
} rhino_effect_run;

typedef enum rhino_post_effect_stage : uint32_t { rhino_post_effect_stage_early = 1U, rhino_post_effect_stage_tone_mapping, rhino_post_effect_stage_late } rhino_post_effect_stage;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

[[gnu::nothrow]] rhino_status rhino_render_window_create(uint32_t document, const rhino_render_view* view, int32_t width, int32_t height, rhino_uuid* session);

[[gnu::nothrow]] void rhino_render_window_destroy(rhino_uuid session);

[[gnu::nothrow]] rhino_status rhino_render_window_view_read(rhino_uuid session, rhino_render_view* view);

[[gnu::nothrow]] rhino_status rhino_render_window_channel_add(rhino_uuid session, rhino_uuid channel, uint32_t pixel_size);

[[gnu::nothrow]] rhino_status rhino_render_window_channel_show(rhino_uuid session, rhino_uuid channel);

[[gnu::nothrow]] rhino_status rhino_render_window_channel_shown(rhino_uuid session, rhino_uuid* channel);

[[gnu::nothrow]] rhino_status rhino_render_window_finish(rhino_uuid session, rhino_render_outcome outcome);

[[gnu::nothrow]] rhino_status rhino_render_window_save(rhino_uuid session, const rhino_render_file* file, rhino_render_file_result* result);

// --- [CHANNELS]

[[gnu::nothrow]] rhino_status rhino_channel_read(const rhino_channel_source* source, const rhino_pixels* pixels);

[[gnu::nothrow]] rhino_status rhino_channel_write(const rhino_channel_source* source, const rhino_pixels* pixels);

// --- [EFFECTS]

[[gnu::nothrow]] rhino_status rhino_post_effect_parameter_write(void* collection, rhino_post_effect_stage stage, rhino_uuid id, rhino_text name, rhino_text_pair parameter, bool on, bool shown);

[[gnu::nothrow]] rhino_status rhino_post_effect_parameters_restore(void* current, const void* prior, const void* applied, rhino_uuid id);

[[gnu::nothrow]] rhino_status rhino_render_effects_run(rhino_uuid session, const rhino_effect_run* run, const rhino_pixels* pixels);

[[gnu::nothrow]] rhino_status rhino_post_effect_report(void* pipeline, int32_t rows, bool* proceed);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
