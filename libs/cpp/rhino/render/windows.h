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

typedef enum rhino_channel_source_kind : uint32_t { rhino_channel_source_kind_window, rhino_channel_source_kind_channel, rhino_channel_source_kind_effect } rhino_channel_source_kind;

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

typedef enum rhino_post_effect_stage : uint32_t { rhino_post_effect_stage_early = 1U, rhino_post_effect_stage_tone_mapping, rhino_post_effect_stage_late } rhino_post_effect_stage;

typedef enum __attribute__((flag_enum)) rhino_effect_histogram_flags : uint32_t {
    rhino_effect_histogram_flags_none = 0U,
    rhino_effect_histogram_flags_before_early = 1U << 0U,
    rhino_effect_histogram_flags_before_tone_mapping = 1U << 1U,
    rhino_effect_histogram_flags_after_tone_mapping = 1U << 2U,
    rhino_effect_histogram_flags_after_late = 1U << 3U
} rhino_effect_histogram_flags;

typedef enum __attribute__((flag_enum)) rhino_overlay_features_flags : uint32_t {
    rhino_overlay_features_flags_none = 0U,
    rhino_overlay_features_flags_points = 1U << 0U,
    rhino_overlay_features_flags_lights = 1U << 1U,
    rhino_overlay_features_flags_mesh_wires = 1U << 2U,
    rhino_overlay_features_flags_isocurves = 1U << 3U,
    rhino_overlay_features_flags_edges = 1U << 4U,
    rhino_overlay_features_flags_text = 1U << 5U,
    rhino_overlay_features_flags_curves = 1U << 6U,
    rhino_overlay_features_flags_annotations = 1U << 7U,
    rhino_overlay_features_flags_subd_wires = 1U << 8U,
    rhino_overlay_features_flags_section_fill = 1U << 9U,
    rhino_overlay_features_flags_section_boundary = 1U << 10U
} rhino_overlay_features_flags;

typedef enum rhino_focal_blur : uint32_t { rhino_focal_blur_none, rhino_focal_blur_automatic, rhino_focal_blur_manual } rhino_focal_blur;

typedef enum rhino_overlay_format : uint32_t { rhino_overlay_format_rgba, rhino_overlay_format_coverage, rhino_overlay_format_combined } rhino_overlay_format;

typedef enum rhino_render_region_output : uint32_t { rhino_render_region_output_window, rhino_render_region_output_viewport, rhino_render_region_output_enlarged } rhino_render_region_output;

typedef enum rhino_render_session_status : uint32_t {
    rhino_render_session_status_quiescent,
    rhino_render_session_status_initializing,
    rhino_render_session_status_rendering,
    rhino_render_session_status_paused,
    rhino_render_session_status_completed,
    rhino_render_session_status_canceled,
    rhino_render_session_status_aborted,
    rhino_render_session_status_failed,
    rhino_render_session_status_reusing,
    rhino_render_session_status_disposed,
    rhino_render_session_status_deleted,
    rhino_render_session_status_waiting
} rhino_render_session_status;

typedef enum rhino_render_session_order : uint32_t { rhino_render_session_order_most_recent, rhino_render_session_order_oldest } rhino_render_session_order;

typedef enum rhino_render_outcome : uint32_t { rhino_render_outcome_completed, rhino_render_outcome_canceled, rhino_render_outcome_failed } rhino_render_outcome;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_render_view {
    void* viewport;
    double blur_distance;
    double blur_aperture;
    double blur_jitter;
    uint32_t blur_samples;
    rhino_focal_blur blur;
} rhino_render_view;

typedef struct rhino_channel_source {
    void* _Nullable source;
    rhino_uuid session;
    rhino_uuid channel;
    rhino_channel_source_kind kind;
    uint32_t reserved;
} rhino_channel_source;

typedef struct rhino_effect_run {
    rhino_uuid showing_channel;
    rhino_uuid output_channel;
    rhino_render_stage_flags stages;
    rhino_effect_context context;
    rhino_effect_histogram_flags histograms;
    bool rendering;
    uint8_t reserved[3];
} rhino_effect_run;

typedef struct rhino_render_overlay {
    rhino_render_view view;
    rhino_uuid mode;
    uint32_t document;
    rhino_overlay_features_flags features;
    rhino_overlay_format format;
    uint32_t reserved;
} rhino_render_overlay;

typedef struct rhino_render_request {
    rhino_uuid renderer;
    rhino_region area;
    uint32_t view;
    rhino_render_region_output output;
    bool preview;
    bool scripted;
    uint8_t reserved[2];
} rhino_render_request;

typedef struct rhino_render_launch {
    rhino_uuid session;
    uint32_t command_result;
} rhino_render_launch;

typedef struct rhino_render_session_request {
    rhino_uuid id;
    uint32_t document;
    rhino_render_session_order order;
    bool by_renderer;
    bool quiescent;
    bool initializing;
    uint8_t reserved;
} rhino_render_session_request;

typedef struct rhino_render_session {
    rhino_uuid id;
    rhino_uuid renderer;
    uint32_t document;
    rhino_render_session_status status;
    int32_t elapsed_seconds;
    bool valuable;
    bool canceled;
    bool can_pause;
    uint8_t reserved;
} rhino_render_session;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MAIN_THREAD_CREATION]

[[gnu::nothrow]] rhino_status rhino_render_window_create(uint32_t document, const rhino_render_view* view, int32_t width, int32_t height, rhino_uuid* session);

// --- [MAIN_THREAD_DISPOSAL]

[[gnu::nothrow]] void rhino_render_window_destroy(rhino_uuid session);

// --- [WINDOWS]

[[gnu::nothrow]] rhino_status rhino_render_window_view_read(rhino_uuid session, rhino_render_view* view);

[[gnu::nothrow]] rhino_status rhino_render_window_channel_add(rhino_uuid session, rhino_uuid channel, uint32_t pixel_size);

[[gnu::nothrow]] rhino_status rhino_render_window_channel_show(rhino_uuid session, rhino_uuid channel);

[[gnu::nothrow]] rhino_status rhino_render_window_channel_shown(rhino_uuid session, rhino_uuid* channel);

[[gnu::nothrow]] rhino_status rhino_render_window_publish(rhino_uuid session, const rhino_region* _Nullable region);
[[gnu::nothrow]] rhino_status rhino_render_window_finish(rhino_uuid session, rhino_render_outcome outcome);

[[gnu::nothrow]] rhino_status rhino_render_window_save(rhino_uuid session, rhino_text filename, rhino_uuid renderer, bool saves_alpha, rhino_render_file_result* result);

[[gnu::nothrow]] rhino_status rhino_render_frame_write(rhino_uuid session, rhino_text filename, rhino_render_file_result* result);

// --- [RENDER_THREAD_TRANSFERS]

[[gnu::nothrow]] rhino_status rhino_channel_read(const rhino_channel_source* source, const rhino_pixels* pixels);

[[gnu::nothrow]] rhino_status rhino_channel_write(const rhino_channel_source* source, const rhino_pixels* pixels);

// --- [EFFECTS]

[[gnu::nothrow]] rhino_status rhino_render_effects_run(rhino_uuid session, const rhino_effect_run* run, const rhino_pixels* pixels);

[[gnu::nothrow]] rhino_status rhino_post_effect_parameter_write(void* collection, rhino_post_effect_stage stage, rhino_uuid id, rhino_text name, rhino_text_pair parameter, bool on, bool shown);

[[gnu::nothrow]] rhino_status rhino_post_effect_parameters_restore(void* current, const void* prior, const void* applied, rhino_uuid id);

[[gnu::nothrow]] rhino_status rhino_post_effect_report(void* pipeline, int32_t rows, bool* proceed);

// --- [OVERLAYS]

[[gnu::nothrow]] rhino_status rhino_render_overlay_read(const rhino_render_overlay* overlay, const rhino_pixels* pixels);
[[gnu::nothrow]] rhino_status rhino_render_overlay_crop_read(const rhino_render_overlay* overlay, int32_t width, int32_t height, const rhino_pixels* pixels);

// --- [STARTS]

[[gnu::nothrow]] rhino_status rhino_render_start(uint32_t document, const rhino_render_request* request, rhino_render_launch* result);

// --- [SESSIONS]

[[gnu::nothrow]] rhino_status rhino_render_session_read(const rhino_render_session_request* request, rhino_render_session* session);

[[gnu::nothrow]] rhino_status rhino_render_sessions_read(uint32_t document, rhino_uuid renderer, bool quiescent, bool initializing, rhino_rows sessions);

[[gnu::nothrow]] rhino_status rhino_render_session_pause(rhino_uuid id, bool paused);

[[gnu::nothrow]] rhino_status rhino_render_session_stop(rhino_uuid id);

[[gnu::nothrow]] rhino_status rhino_render_session_close(rhino_uuid id);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
