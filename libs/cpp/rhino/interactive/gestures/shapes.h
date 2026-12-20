#pragma once

#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_shape_getter_kind : uint32_t {
    rhino_shape_getter_kind_arc,
    rhino_shape_getter_kind_circle,
    rhino_shape_getter_kind_frame,
    rhino_shape_getter_kind_direction
} rhino_shape_getter_kind;

typedef enum rhino_arc_mode : uint32_t {
    rhino_arc_mode_default,
    rhino_arc_mode_center_start_end,
    rhino_arc_mode_center_start_angle,
    rhino_arc_mode_start_mid_end,
    rhino_arc_mode_start_end_mid,
    rhino_arc_mode_start_end_dir,
    rhino_arc_mode_start_dir_end,
    rhino_arc_mode_start_end_radius,
    rhino_arc_mode_tan_tan_tan,
    rhino_arc_mode_curve_end,
    rhino_arc_mode_center_mid_end,
    rhino_arc_mode_center_mid_angle,
    rhino_arc_mode_start_end_height
} rhino_arc_mode;

typedef enum rhino_circle_mode : uint32_t {
    rhino_circle_mode_default,
    rhino_circle_mode_center,
    rhino_circle_mode_two_point,
    rhino_circle_mode_three_point,
    rhino_circle_mode_tan_tan_radius,
    rhino_circle_mode_tan_tan_tan,
    rhino_circle_mode_fit_points,
    rhino_circle_mode_around_curve
} rhino_circle_mode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_radial_request {
    const rhino_point* _Nullable first;
    const rhino_point* _Nullable second;
    const rhino_point* _Nullable third;
    const double* _Nullable default_size;
    const int32_t* _Nullable degree;
    const int32_t* _Nullable point_count;
    const bool* _Nullable allow_deformable;
    const bool* _Nullable deformable;
    const bool* _Nullable use_active_layer_linetype;
    rhino_text radius_prompt;
} rhino_radial_request;

typedef struct rhino_circle_preview {
    rhino_status (*_Nullable update)(void* _Nullable context, const rhino_circle* circle);
    void* _Nullable context;
} rhino_circle_preview;

typedef struct rhino_shape_request {
    rhino_text prompt;
    uint32_t document;
    rhino_shape_getter_kind kind;

    union {
        struct {
            rhino_radial_request radial;
            rhino_text center_prompt;
            rhino_text end_prompt;
            rhino_text end_angle_prompt;
            rhino_text point_on_arc_prompt;
            rhino_text direction_prompt;
            const rhino_vector* _Nullable normal;
            const double* _Nullable angle;
            const bool* _Nullable accept_number;
            rhino_arc_mode mode;
            uint32_t reserved;
        } arc;

        struct {
            rhino_radial_request radial;
            rhino_text second_prompt;
            rhino_text third_prompt;
            rhino_text diameter_prompt;
            const rhino_plane* _Nullable plane;
            const bool* _Nullable use_diameter;
            const bool* _Nullable use_default_size;
            const bool* _Nullable vertical_circle;
            const bool* _Nullable enable_vertical_circle;
            rhino_circle_mode mode;
            uint32_t reserved;
            rhino_circle_preview preview;
        } circle;

        struct {
            const void* _Nullable geometry;
            bool accept_nothing;
            bool transparent_commands;
            uint8_t reserved[6];
        } frame;

        struct {
            rhino_text second_prompt;
            const rhino_point* _Nullable base;
            const rhino_vector* _Nullable initial;
            bool accept_nothing;
            bool transparent_commands;
            uint8_t reserved[6];
        } direction;
    } data;
} rhino_shape_request;

typedef struct rhino_shape_answer {
    union {
        rhino_arc arc;
        rhino_circle circle;
        rhino_plane frame;
        rhino_vector direction;
    } data;

    int32_t result;
    int32_t degree;
    int32_t point_count;
    bool deformable;
    uint8_t reserved[3];

    union {
        rhino_arc_mode arc;
        rhino_circle_mode circle;
    } mode;
} rhino_shape_answer;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_shape_get(const rhino_shape_request* request, rhino_shape_answer* answer);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
