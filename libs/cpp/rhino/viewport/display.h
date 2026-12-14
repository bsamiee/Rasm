#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef uint32_t rasm_rhino_bitmap_format;

typedef enum rasm_rhino_image_kind : uint32_t {
    rasm_rhino_image_kind_svg,
    rasm_rhino_image_kind_bitmap,
} rasm_rhino_image_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_bitmap_flags : uint32_t {
    rasm_rhino_bitmap_flags_none = 0U,
    rasm_rhino_bitmap_flags_bottom_up = 1U << 0U,
} rasm_rhino_bitmap_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_frame_flags : uint32_t {
    rasm_rhino_frame_flags_none = 0U,
    rasm_rhino_frame_flags_thick_display_active = 1U << 0U,
    rasm_rhino_frame_flags_display_precision_error_greater = 1U << 1U,
    rasm_rhino_frame_flags_requires_complete_draw = 1U << 2U,
} rasm_rhino_frame_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_frame_push_flags : uint32_t {
    rasm_rhino_frame_push_flags_none = 0U,
    rasm_rhino_frame_push_flags_clears_depth = 1U << 0U,
    rasm_rhino_frame_push_flags_saves_attributes = 1U << 1U,
    rasm_rhino_frame_push_flags_saves_back_buffer = 1U << 2U,
    rasm_rhino_frame_push_flags_disables_color_write = 1U << 3U,
    rasm_rhino_frame_push_flags_clears_depth_in_place = 1U << 4U,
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

typedef union rasm_rhino_image_content {
    const void* _Nullable svg;
    rasm_rhino_bitmap bitmap;
} rasm_rhino_image_content;

typedef struct rasm_rhino_image_definition {
    rasm_rhino_image_kind kind;
    uint32_t reserved;
    rasm_rhino_image_content content;
} rasm_rhino_image_definition;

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

typedef struct rasm_rhino_screen_hit {
    rasm_rhino_uuid object_id;
    uint32_t component_type;
    int32_t component_index;
} rasm_rhino_screen_hit;

typedef struct rasm_rhino_depth_object {
    const void* geometry;
    uint32_t id;
    uint32_t reserved;
} rasm_rhino_depth_object;

typedef struct rasm_rhino_zebra_preview {
    int32_t thickness;
    rasm_rhino_color stripe;
    bool vertical;
    bool isocurves;
    uint16_t reserved;
} rasm_rhino_zebra_preview;

typedef struct rasm_rhino_curvature_preview {
    rasm_rhino_interval gaussian;
    rasm_rhino_interval mean;
    rasm_rhino_interval minimum_radius;
    rasm_rhino_interval maximum_radius;
    int32_t style;
    bool isocurves;
    uint8_t reserved[3];
} rasm_rhino_curvature_preview;

typedef struct rasm_rhino_draft_angle_preview {
    rasm_rhino_interval degrees;
    rasm_rhino_vector up;
    bool isocurves;
    uint8_t reserved[7];
} rasm_rhino_draft_angle_preview;

typedef struct rasm_rhino_frame {
    double thickness_scale;
    const void* _Nullable print_info;
    void* _Nullable command_queue;
    void* _Nullable render_encoder;
    uint32_t color_pixel_formats[2];
    uint32_t depth_stencil_pixel_format;
    uint32_t raster_sample_count;
    rasm_rhino_frame_flags flags;
    uint32_t reserved;
} rasm_rhino_frame;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_prior_frame rasm_rhino_prior_frame;
typedef struct rasm_rhino_depth_scene rasm_rhino_depth_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_frame_read(void* pipeline, double tolerance, rasm_rhino_frame* frame);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_frame_push(
    void* pipeline, const void* _Nullable projection, const void* _Nullable lights, rasm_rhino_frame_push_flags flags, rasm_rhino_prior_frame* _Nullable* _Nonnull prior);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_frame_pop(void* pipeline, rasm_rhino_prior_frame* _Nullable prior);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_depth_read(
    void* pipeline, int32_t frame_height, rasm_rhino_viewport_rectangle region, float* pixels, size_t count, float* _Nullable min_depth, float* _Nullable max_depth);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_view_visible_read(uint32_t view, const rasm_rhino_viewport_rectangle* _Nullable region, void* ids);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_view_hits_read(uint32_t view, const rasm_rhino_screen_point* _Nullable points, rasm_rhino_screen_hit* _Nullable hits, size_t count);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_depth_scene_create(const void* projection,
    uint32_t width,
    uint32_t height,
    const rasm_rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rasm_rhino_plane* _Nullable clipping,
    size_t clipping_count,
    rasm_rhino_depth_scene* _Nullable* _Nonnull scene);

[[gnu::nothrow]] void rasm_rhino_depth_scene_destroy(rasm_rhino_depth_scene* _Nullable scene);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_depth_image_render(const rasm_rhino_depth_scene* scene, uint32_t top, uint32_t rows, double* depths, uint32_t* ids, size_t pixel_count);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_zebra_preview_draw(void* pipeline, const void* geometry, rasm_rhino_zebra_preview settings, rasm_rhino_color color);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_curvature_preview_draw(void* pipeline, const void* geometry, rasm_rhino_curvature_preview settings, rasm_rhino_color color);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_draft_angle_preview_draw(void* pipeline, const void* geometry, rasm_rhino_draft_angle_preview settings, rasm_rhino_color color);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_image_define(rasm_rhino_session* session, const rasm_rhino_image_definition* definition, rasm_rhino_handle* image);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_image_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle image, rasm_rhino_viewport_rectangle destination);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_perspective_match(
    uint32_t view, const rasm_rhino_point* _Nullable world, const rasm_rhino_screen_point* _Nullable screen, size_t count, void* viewport);

RASM_RHINO_END
