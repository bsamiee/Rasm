#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"
#include "rhino/events/events.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_bake_state : uint32_t {
    rasm_rhino_bake_state_written,
    rasm_rhino_bake_state_submitted,
    rasm_rhino_bake_state_canceled,
} rasm_rhino_bake_state;

typedef enum __attribute__((flag_enum)) rasm_rhino_render_stage : uint32_t {
    rasm_rhino_render_stage_none = 0U,
    rasm_rhino_render_stage_early = 1U << 0U,
    rasm_rhino_render_stage_tone_mapping = 1U << 1U,
    rasm_rhino_render_stage_late = 1U << 2U,
    rasm_rhino_render_stage_gamma = 1U << 3U,
} rasm_rhino_render_stage;

typedef enum rasm_rhino_effect_context : uint32_t {
    rasm_rhino_effect_context_production,
    rasm_rhino_effect_context_realtime,
    rasm_rhino_effect_context_viewport,
    rasm_rhino_effect_context_thumbnail,
    rasm_rhino_effect_context_hdr,
} rasm_rhino_effect_context;

typedef enum __attribute__((flag_enum)) rasm_rhino_effect_histogram : uint32_t {
    rasm_rhino_effect_histogram_none = 0U,
    rasm_rhino_effect_histogram_before_early = 1U << 0U,
    rasm_rhino_effect_histogram_before_tone_mapping = 1U << 1U,
    rasm_rhino_effect_histogram_after_tone_mapping = 1U << 2U,
    rasm_rhino_effect_histogram_after_late = 1U << 3U,
} rasm_rhino_effect_histogram;

typedef enum __attribute__((flag_enum)) rasm_rhino_overlay_feature : uint32_t {
    rasm_rhino_overlay_feature_points = 1U << 0U,
    rasm_rhino_overlay_feature_lights = 1U << 1U,
    rasm_rhino_overlay_feature_mesh_wires = 1U << 2U,
    rasm_rhino_overlay_feature_isocurves = 1U << 3U,
    rasm_rhino_overlay_feature_edges = 1U << 4U,
    rasm_rhino_overlay_feature_text = 1U << 5U,
    rasm_rhino_overlay_feature_curves = 1U << 6U,
    rasm_rhino_overlay_feature_annotations = 1U << 7U,
    rasm_rhino_overlay_feature_subd_wires = 1U << 8U,
    rasm_rhino_overlay_feature_section_fill = 1U << 9U,
    rasm_rhino_overlay_feature_section_boundary = 1U << 10U,
} rasm_rhino_overlay_feature;

typedef enum rasm_rhino_overlay_format : uint32_t {
    rasm_rhino_overlay_format_rgba,
    rasm_rhino_overlay_format_coverage,
} rasm_rhino_overlay_format;

typedef enum rasm_rhino_render_file_result : uint32_t {
    rasm_rhino_render_file_result_success,
    rasm_rhino_render_file_result_open_read_fail,
    rasm_rhino_render_file_result_open_write_fail,
    rasm_rhino_render_file_result_read_fail,
    rasm_rhino_render_file_result_write_fail,
    rasm_rhino_render_file_result_read_exception,
    rasm_rhino_render_file_result_write_exception,
    rasm_rhino_render_file_result_wrong_renderer,
} rasm_rhino_render_file_result;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_bake_surface {
    const uint32_t* _Nullable ancestors;
    const void* _Nullable material;
    size_t ancestor_count;
    uint32_t document;
    uint32_t object;
} rasm_rhino_bake_surface;

typedef struct rasm_rhino_bake_request {
    rasm_rhino_bake_surface surface;
    uint32_t channel;
    int32_t width;
    int32_t height;
    bool front;
    bool asynchronous;
    bool allow_cancel;
    uint8_t reserved;
} rasm_rhino_bake_request;

typedef struct rasm_rhino_bake_need {
    bool needed;
    bool double_sided;
} rasm_rhino_bake_need;

typedef struct rasm_rhino_pixel_region {
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
} rasm_rhino_pixel_region;

typedef struct rasm_rhino_effect_run {
    rasm_rhino_uuid showing_channel;
    rasm_rhino_uuid output_channel;
    rasm_rhino_render_stage stages;
    rasm_rhino_effect_context context;
    rasm_rhino_effect_histogram histograms;
    bool rendering;
    uint8_t reserved[3];
} rasm_rhino_effect_run;

typedef struct rasm_rhino_pixel_buffer {
    rasm_rhino_pixel_region region;
    size_t count;
    size_t stride;
    uint32_t pixel_size;
    uint32_t reserved;
} rasm_rhino_pixel_buffer;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_data_register(rasm_rhino_uuid plugin, rasm_rhino_uuid key);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_data_read(const void* content, rasm_rhino_uuid plugin, rasm_rhino_uuid key, void* value);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_data_write(const void* content, rasm_rhino_uuid plugin, rasm_rhino_uuid key, const uint8_t* data, size_t count);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_selection_read(uint32_t document, rasm_rhino_content_kind kind, void* contents);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_selection_set(uint32_t document, rasm_rhino_content_kind kind, const void* contents);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_pause_add(rasm_rhino_session* session, int32_t expected_changes, bool wait_cursor, rasm_rhino_handle* pause);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_texture_bake_needed(const rasm_rhino_bake_surface* surface, uint32_t functions, rasm_rhino_uuid renderer, rasm_rhino_bake_need* need);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_texture_bake(const rasm_rhino_bake_request* request, void* filename, rasm_rhino_bake_state* state);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_create(uint32_t document, const void* view, int32_t width, int32_t height, void* _Nullable* _Nonnull window);
[[gnu::nothrow]] void rasm_rhino_render_window_destroy(void* _Nullable window);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_save(
    const void* window, const void* filename, rasm_rhino_uuid renderer, bool save_alpha, rasm_rhino_render_file_result* result);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_channel_add(void* window, rasm_rhino_uuid channel, uint32_t pixel_size);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_channel_read(void* window, rasm_rhino_uuid channel, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_channel_write(void* window, rasm_rhino_uuid channel, const rasm_rhino_pixel_buffer* buffer, const uint8_t* pixels);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_channel_read(const void* channel, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_post_effect_channel_read(const void* channel, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_effects_run(void* window, const rasm_rhino_effect_run* run, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels);
[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_overlays_read(
    uint32_t document, const void* view, rasm_rhino_uuid mode, rasm_rhino_overlay_feature features, rasm_rhino_overlay_format format, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels);

RASM_RHINO_END
