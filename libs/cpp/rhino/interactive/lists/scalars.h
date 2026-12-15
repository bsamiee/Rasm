#pragma once

#include <stdint.h>

#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HOST_VALUES]

typedef int32_t rasm_rhino_arrow_type;

typedef uint8_t rasm_rhino_angle_format;

typedef int32_t rasm_rhino_point_style;

typedef int32_t rasm_rhino_gradient_type;

typedef uint8_t rasm_rhino_font_weight;

typedef uint8_t rasm_rhino_font_style;

typedef uint8_t rasm_rhino_font_stretch;

typedef uint8_t rasm_rhino_text_horizontal_alignment;

typedef uint8_t rasm_rhino_text_vertical_alignment;

typedef int32_t rasm_rhino_lighting_schema;

typedef int32_t rasm_rhino_active_space;

// --- [PARAMETERS]

typedef enum rasm_rhino_operation_kind : uint32_t {
    rasm_rhino_operation_kind_constant,
    rasm_rhino_operation_kind_component,
    rasm_rhino_operation_kind_initial,
    rasm_rhino_operation_kind_requested,
    rasm_rhino_operation_kind_placed,
    rasm_rhino_operation_kind_state,
    rasm_rhino_operation_kind_modifier,
    rasm_rhino_operation_kind_point_size,
    rasm_rhino_operation_kind_add,
    rasm_rhino_operation_kind_subtract,
    rasm_rhino_operation_kind_multiply,
    rasm_rhino_operation_kind_divide,
    rasm_rhino_operation_kind_power,
    rasm_rhino_operation_kind_logarithm,
    rasm_rhino_operation_kind_minimum,
    rasm_rhino_operation_kind_maximum,
    rasm_rhino_operation_kind_less,
    rasm_rhino_operation_kind_equal,
    rasm_rhino_operation_kind_cosine,
    rasm_rhino_operation_kind_sine,
    rasm_rhino_operation_kind_arctangent
} rasm_rhino_operation_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_component_flags : uint32_t {
    rasm_rhino_component_flags_none = 0U,
    rasm_rhino_component_flags_logarithmic = 1U << 0U,
    rasm_rhino_component_flags_adaptive = 1U << 1U,
    rasm_rhino_component_flags_locked = 1U << 2U
} rasm_rhino_component_flags;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

typedef struct rasm_rhino_operation {
    double constant;
    uint32_t component;
    uint32_t axis;
    rasm_rhino_operation_kind kind;
    uint32_t reserved;
} rasm_rhino_operation;

typedef struct rasm_rhino_scalar {
    double constant;
    rasm_rhino_range program;
} rasm_rhino_scalar;

typedef struct rasm_rhino_place {
    rasm_rhino_scalar x;
    rasm_rhino_scalar y;
    rasm_rhino_scalar z;
} rasm_rhino_place;

typedef struct rasm_rhino_component {
    rasm_rhino_interval range;
    rasm_rhino_interval soft;
    double increment;
    double origin;
    rasm_rhino_range rest;
    uint32_t format;
    rasm_rhino_component_flags flags;
} rasm_rhino_component;

typedef struct rasm_rhino_join {
    rasm_rhino_scalar when;
    uint32_t component;
    uint32_t reserved;
} rasm_rhino_join;

#pragma clang diagnostic pop

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
