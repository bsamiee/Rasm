#pragma once

#include <stdint.h>

#include "rhino/interactive/lists/scalars.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_style_state : uint32_t {
    rasm_rhino_style_state_idle,
    rasm_rhino_style_state_hover,
    rasm_rhino_style_state_pressed,
    rasm_rhino_style_state_selected,
    rasm_rhino_style_state_focused,
    rasm_rhino_style_state_disabled,
    rasm_rhino_style_state_faulted
} rasm_rhino_style_state;

typedef enum __attribute__((flag_enum)) rasm_rhino_style_flags : uint32_t { rasm_rhino_style_flags_none = 0U, rasm_rhino_style_flags_uppercase = 1U << 0U } rasm_rhino_style_flags;

typedef enum rasm_rhino_easing : uint32_t {
    rasm_rhino_easing_bezier,
    rasm_rhino_easing_linear,
    rasm_rhino_easing_ease_in,
    rasm_rhino_easing_ease_out,
    rasm_rhino_easing_ease_in_out
} rasm_rhino_easing;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

typedef struct rasm_rhino_stop {
    rasm_rhino_scalar position;
    rasm_rhino_range color_components;
    rasm_rhino_color color;
    uint32_t reserved;
} rasm_rhino_stop;

typedef struct rasm_rhino_paint {
    rasm_rhino_scalar at;
    rasm_rhino_range stops;
    rasm_rhino_range color_components;
    rasm_rhino_color color;
    uint32_t reserved;
} rasm_rhino_paint;

typedef struct rasm_rhino_transition {
    double seconds;
    double x1;
    double y1;
    double x2;
    double y2;
    rasm_rhino_easing easing;
    uint32_t reserved;
} rasm_rhino_transition;

typedef struct rasm_rhino_state_style {
    rasm_rhino_paint fill;
    rasm_rhino_paint stroke;
    rasm_rhino_paint ink;
    rasm_rhino_paint halo;
    rasm_rhino_scalar width;
    rasm_rhino_scalar opacity;
    rasm_rhino_scalar extent;
    rasm_rhino_scalar inner;
    float corners[4];
    rasm_rhino_scalar font_size;
    rasm_rhino_transition transition;
    double halo_width;
    double dash_on;
    double dash_off;
} rasm_rhino_state_style;

typedef struct rasm_rhino_shadow {
    rasm_rhino_vector2d offset;
    double blur;
    rasm_rhino_handle image;
    uint32_t reserved;
} rasm_rhino_shadow;

typedef struct rasm_rhino_style {
    rasm_rhino_state_style states[rasm_rhino_style_state_faulted + 1];
    rasm_rhino_paint preview;
    rasm_rhino_shadow shadow;
    rasm_rhino_vector2d inset;
    rasm_rhino_interval fade;
    double gap;
    double pickbox_radius;
    double occluded_opacity;
    double inactive_opacity;
    double inactive_width;
    double ghosted_opacity;
    double tracking;
    uint32_t font;
    rasm_rhino_point_style point_style;
    rasm_rhino_style_flags flags;
    uint32_t reserved;
} rasm_rhino_style;

typedef struct rasm_rhino_font {
    rasm_rhino_range family;
    rasm_rhino_font_weight weight;
    rasm_rhino_font_style style;
    rasm_rhino_font_stretch stretch;
    uint8_t reserved;
} rasm_rhino_font;

typedef struct rasm_rhino_gradient {
    rasm_rhino_place from;
    rasm_rhino_place to;
    rasm_rhino_scalar repeat;
    rasm_rhino_range stops;
    rasm_rhino_gradient_type type;
    uint32_t reserved;
} rasm_rhino_gradient;

#pragma clang diagnostic pop

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
