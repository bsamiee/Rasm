#pragma once

#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"
#include "rhino/views.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SESSIONS]

typedef enum __attribute__((enum_extensibility(closed))) rhino_render_region_output : uint32_t {
    rhino_render_region_output_window,
    rhino_render_region_output_viewport,
    rhino_render_region_output_enlarged
} rhino_render_region_output;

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

typedef struct rhino_render_session {
    rhino_uuid id;
    rhino_uuid renderer;
    uint32_t document;
    rhino_render_session_status status;
    int32_t elapsed_seconds;
    bool valuable;
    bool canceled;
    bool can_pause;
    bool newest;
    bool oldest;
    uint8_t reserved[3];
} rhino_render_session;

typedef struct rhino_render_session_request {
    rhino_uuid id;
    rhino_uuid renderer;
    uint32_t document;
    bool quiescent;
    bool initializing;
    uint8_t reserved[2];
} rhino_render_session_request;

typedef enum __attribute__((enum_extensibility(closed))) rhino_render_session_command : uint32_t {
    rhino_render_session_command_pause,
    rhino_render_session_command_resume,
    rhino_render_session_command_stop,
    rhino_render_session_command_close,
    rhino_render_session_command_complete,
    rhino_render_session_command_cancel,
    rhino_render_session_command_fail,
    rhino_render_session_command_dispose
} rhino_render_session_command;

// --- [WINDOWS]

typedef struct rhino_render_window {
    rhino_render_view view;
    rhino_uuid shown_channel;
} rhino_render_window;

typedef struct rhino_render_channel {
    rhino_uuid id;
    uint32_t pixel_size;
    bool shows;
    uint8_t reserved[3];
} rhino_render_channel;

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

typedef struct rhino_post_effect_parameter {
    rhino_uuid effect;
    rhino_text effect_name;
    rhino_text name;
    rhino_text value;
    rhino_post_effect_stage stage;
    bool on;
    bool shown;
    uint8_t reserved[2];
} rhino_post_effect_parameter;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SESSIONS]

[[gnu::nothrow]] rhino_status rhino_render_start(uint32_t document, const rhino_render_request* request, rhino_render_launch* result);

[[gnu::nothrow]] rhino_status rhino_render_sessions_read(const rhino_render_session_request* request, rhino_rows sessions);

[[gnu::nothrow]] rhino_status rhino_render_session_control(rhino_uuid id, rhino_render_session_command command);

// --- [WINDOWS]

[[gnu::nothrow]] rhino_status rhino_render_window_create(uint32_t document, const rhino_render_view* view, int32_t width, int32_t height, rhino_uuid* session);

[[gnu::nothrow]] rhino_status rhino_render_window_read(rhino_uuid session, rhino_render_window* window);

[[gnu::nothrow]] rhino_status rhino_render_window_channel_set(rhino_uuid session, const rhino_render_channel* channel);

[[gnu::nothrow]] rhino_status rhino_render_window_save(rhino_uuid session, const rhino_render_file* file, rhino_render_file_result* result);

// --- [CHANNELS]

[[gnu::nothrow]] rhino_status rhino_channel_read(const rhino_channel_source* source, const rhino_pixels* pixels);

[[gnu::nothrow]] rhino_status rhino_channel_write(const rhino_channel_source* source, const rhino_pixels* pixels);

// --- [EFFECTS]

[[gnu::nothrow]] rhino_status rhino_render_effects_run(rhino_uuid session, const rhino_effect_run* run, const rhino_pixels* pixels);

[[gnu::nothrow]] rhino_status rhino_post_effect_parameter_write(ON_PostEffects* collection, const rhino_post_effect_parameter* parameter);

[[gnu::nothrow]] rhino_status rhino_post_effect_parameters_restore(ON_PostEffects* current, const ON_PostEffects* prior, const ON_PostEffects* applied, rhino_uuid id);

[[gnu::nothrow]] rhino_status rhino_post_effect_report(IRhRdkPostEffectPipeline* pipeline, int32_t rows, bool* proceed);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
