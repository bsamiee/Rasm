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

typedef enum __attribute__((flag_enum)) rasm_rhino_render_stage_flags : uint32_t {
    rasm_rhino_render_stage_flags_none = 0U,
    rasm_rhino_render_stage_flags_early = 1U << 0U,
    rasm_rhino_render_stage_flags_tone_mapping = 1U << 1U,
    rasm_rhino_render_stage_flags_late = 1U << 2U,
    rasm_rhino_render_stage_flags_gamma = 1U << 3U
} rasm_rhino_render_stage_flags;

typedef enum rasm_rhino_effect_context : uint32_t {
    rasm_rhino_effect_context_production,
    rasm_rhino_effect_context_realtime,
    rasm_rhino_effect_context_viewport,
    rasm_rhino_effect_context_thumbnail,
    rasm_rhino_effect_context_hdr
} rasm_rhino_effect_context;

typedef enum __attribute__((flag_enum)) rasm_rhino_effect_histogram_flags : uint32_t {
    rasm_rhino_effect_histogram_flags_none = 0U,
    rasm_rhino_effect_histogram_flags_before_early = 1U << 0U,
    rasm_rhino_effect_histogram_flags_before_tone_mapping = 1U << 1U,
    rasm_rhino_effect_histogram_flags_after_tone_mapping = 1U << 2U,
    rasm_rhino_effect_histogram_flags_after_late = 1U << 3U
} rasm_rhino_effect_histogram_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_overlay_features_flags : uint32_t {
    rasm_rhino_overlay_features_flags_points = 1U << 0U,
    rasm_rhino_overlay_features_flags_lights = 1U << 1U,
    rasm_rhino_overlay_features_flags_mesh_wires = 1U << 2U,
    rasm_rhino_overlay_features_flags_isocurves = 1U << 3U,
    rasm_rhino_overlay_features_flags_edges = 1U << 4U,
    rasm_rhino_overlay_features_flags_text = 1U << 5U,
    rasm_rhino_overlay_features_flags_curves = 1U << 6U,
    rasm_rhino_overlay_features_flags_annotations = 1U << 7U,
    rasm_rhino_overlay_features_flags_subd_wires = 1U << 8U,
    rasm_rhino_overlay_features_flags_section_fill = 1U << 9U,
    rasm_rhino_overlay_features_flags_section_boundary = 1U << 10U
} rasm_rhino_overlay_features_flags;

typedef enum rasm_rhino_focal_blur : uint32_t { rasm_rhino_focal_blur_none, rasm_rhino_focal_blur_automatic, rasm_rhino_focal_blur_manual } rasm_rhino_focal_blur;

typedef enum rasm_rhino_overlay_format : uint32_t { rasm_rhino_overlay_format_rgba, rasm_rhino_overlay_format_coverage } rasm_rhino_overlay_format;

typedef enum rasm_rhino_render_region_output : uint32_t {
    rasm_rhino_render_region_output_window,
    rasm_rhino_render_region_output_viewport,
    rasm_rhino_render_region_output_enlarged
} rasm_rhino_render_region_output;

typedef enum rasm_rhino_render_session_status : uint32_t {
    rasm_rhino_render_session_status_quiescent,
    rasm_rhino_render_session_status_initializing,
    rasm_rhino_render_session_status_rendering,
    rasm_rhino_render_session_status_paused,
    rasm_rhino_render_session_status_completed,
    rasm_rhino_render_session_status_canceled,
    rasm_rhino_render_session_status_aborted,
    rasm_rhino_render_session_status_failed,
    rasm_rhino_render_session_status_reusing,
    rasm_rhino_render_session_status_disposed,
    rasm_rhino_render_session_status_deleted,
    rasm_rhino_render_session_status_waiting
} rasm_rhino_render_session_status;

typedef enum rasm_rhino_render_session_order : uint32_t { rasm_rhino_render_session_order_most_recent, rasm_rhino_render_session_order_oldest } rasm_rhino_render_session_order;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_render_view {
    const void* viewport;
    double blur_distance;
    double blur_aperture;
    double blur_jitter;
    uint32_t blur_samples;
    rasm_rhino_focal_blur blur;
} rasm_rhino_render_view;

typedef struct rasm_rhino_channel_source {
    void* _Nullable source;
    rasm_rhino_uuid session;
    rasm_rhino_uuid channel;
    rasm_rhino_channel_source_kind kind;
    uint32_t reserved;
} rasm_rhino_channel_source;

typedef struct rasm_rhino_effect_run {
    rasm_rhino_uuid showing_channel;
    rasm_rhino_uuid output_channel;
    rasm_rhino_render_stage_flags stages;
    rasm_rhino_effect_context context;
    rasm_rhino_effect_histogram_flags histograms;
    bool rendering;
    uint8_t reserved[3];
} rasm_rhino_effect_run;

typedef struct rasm_rhino_render_overlay {
    rasm_rhino_render_view view;
    rasm_rhino_uuid mode;
    uint32_t document;
    rasm_rhino_overlay_features_flags features;
    rasm_rhino_overlay_format format;
    bool combines;
    uint8_t reserved[3];
} rasm_rhino_render_overlay;

typedef struct rasm_rhino_render_request {
    rasm_rhino_uuid renderer;
    rasm_rhino_region area;
    uint32_t view;
    rasm_rhino_render_region_output output;
    bool preview;
    bool scripted;
    uint8_t reserved[2];
} rasm_rhino_render_request;

typedef struct rasm_rhino_render_session_request {
    rasm_rhino_uuid id;
    rasm_rhino_render_session_order order;
    bool by_renderer;
    bool quiescent;
    bool initializing;
    uint8_t reserved;
} rasm_rhino_render_session_request;

typedef struct rasm_rhino_render_session {
    rasm_rhino_uuid id;
    rasm_rhino_uuid renderer;
    uint32_t document;
    rasm_rhino_render_session_status status;
    int32_t elapsed_seconds;
    bool valuable;
    bool canceled;
    uint8_t reserved[2];
} rasm_rhino_render_session;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_create(uint32_t document, const rasm_rhino_render_view* view, int32_t width, int32_t height, rasm_rhino_uuid* session);

[[gnu::nothrow]] void rasm_rhino_render_window_destroy(rasm_rhino_uuid session);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_channel_add(rasm_rhino_uuid session, rasm_rhino_uuid channel, uint32_t pixel_size);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_channel_show(rasm_rhino_uuid session, rasm_rhino_uuid channel);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_save(rasm_rhino_uuid session, rasm_rhino_text filename, rasm_rhino_uuid renderer, bool saves_alpha, rasm_rhino_render_file_result* result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_frame_write(rasm_rhino_uuid session, rasm_rhino_text filename, rasm_rhino_render_file_result* result);

// --- [CHANNELS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_channel_read(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_channel_write(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels);

// --- [EFFECTS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_effects_run(rasm_rhino_uuid session, const rasm_rhino_effect_run* run, const rasm_rhino_pixels* pixels);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_post_effect_report(void* pipeline, int32_t rows, bool* proceed);

// --- [OVERLAYS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_overlay_read(const rasm_rhino_render_overlay* overlay, const rasm_rhino_pixels* pixels);

// --- [STARTS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_start(uint32_t document, const rasm_rhino_render_request* request, uint32_t* command_result);

// --- [SESSIONS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_session_read(const rasm_rhino_render_session_request* request, rasm_rhino_render_session* session);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_session_stop(rasm_rhino_uuid id);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_session_close(rasm_rhino_uuid id);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
