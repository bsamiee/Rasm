#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_bitmap_format : uint32_t {
    rasm_rhino_bitmap_format_rgba32f,
    rasm_rhino_bitmap_format_rgba16f,
    rasm_rhino_bitmap_format_rgba8,
    rasm_rhino_bitmap_format_bgra8,
} rasm_rhino_bitmap_format;

typedef enum __attribute__((flag_enum)) rasm_rhino_bitmap_flags : uint32_t {
    rasm_rhino_bitmap_flags_none = 0U,
    rasm_rhino_bitmap_flags_bottom_up = 1U << 0U,
} rasm_rhino_bitmap_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_frame_flags : uint32_t {
    rasm_rhino_frame_flags_none = 0U,
    rasm_rhino_frame_flags_thick_display_active = 1U << 0U,
    rasm_rhino_frame_flags_display_precision_error_greater = 1U << 1U,
} rasm_rhino_frame_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_frame_push_flags : uint32_t {
    rasm_rhino_frame_push_flags_none = 0U,
    rasm_rhino_frame_push_flags_clears_depth = 1U << 0U,
    rasm_rhino_frame_push_flags_saves_attributes = 1U << 1U,
    rasm_rhino_frame_push_flags_saves_back_buffer = 1U << 2U,
    rasm_rhino_frame_push_flags_disables_color_write = 1U << 3U,
} rasm_rhino_frame_push_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_bitmap {
    const uint8_t* _Nullable pixels;
    size_t length;
    int32_t width;
    int32_t height;
    rasm_rhino_bitmap_format format;
    rasm_rhino_bitmap_flags flags;
} rasm_rhino_bitmap;

typedef struct rasm_rhino_viewport_rectangle {
    int32_t left;
    int32_t top;
    int32_t width;
    int32_t height;
} rasm_rhino_viewport_rectangle;

typedef struct rasm_rhino_screen_point {
    int32_t x;
    int32_t y;
} rasm_rhino_screen_point;

typedef struct rasm_rhino_frame {
    double thickness_scale;
    const void* _Nullable print_info;
    void* _Nullable command_queue;
    void* _Nullable render_encoder;
    uint32_t color_pixel_formats[2];
    uint32_t depth_stencil_pixel_format;
    uint32_t raster_sample_count;
    rasm_rhino_frame_flags flags;
} rasm_rhino_frame;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_prior_frame rasm_rhino_prior_frame;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_frame_read(void* pipeline, double tolerance, rasm_rhino_frame* frame);

[[gnu::nothrow]] rasm_rhino_status
rasm_rhino_display_frame_push(void* pipeline, const void* _Nullable projection, const void* _Nullable lights, rasm_rhino_frame_push_flags flags, rasm_rhino_prior_frame* _Nullable* _Nonnull prior);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_frame_pop(void* pipeline, rasm_rhino_prior_frame* prior);

[[gnu::nothrow]] rasm_rhino_status
rasm_rhino_display_depth_read(void* pipeline, rasm_rhino_viewport_rectangle region, float* pixels, size_t count, float* _Nullable min_depth, float* _Nullable max_depth);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_bitmap_image_define(rasm_rhino_session* session, rasm_rhino_bitmap bitmap, rasm_rhino_handle* image);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_svg_image_define(rasm_rhino_session* session, const void* svg, rasm_rhino_handle* image);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_image_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle image, rasm_rhino_viewport_rectangle destination);

[[gnu::nothrow]] rasm_rhino_status
rasm_rhino_display_perspective_match(uint32_t view, const rasm_rhino_point* _Nullable world, const rasm_rhino_screen_point* _Nullable screen, size_t count, void* viewport);

RASM_RHINO_END
