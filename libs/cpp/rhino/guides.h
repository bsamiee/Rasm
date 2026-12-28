#pragma once

#include <stdint.h>

#include "rhino/geometry.h"
#include "rhino/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CONSTRAINTS]

typedef enum rhino_constraint_kind : uint32_t {
    rhino_constraint_kind_none,
    rhino_constraint_kind_line,
    rhino_constraint_kind_arc,
    rhino_constraint_kind_circle,
    rhino_constraint_kind_plane,
    rhino_constraint_kind_sphere,
    rhino_constraint_kind_cylinder,
    rhino_constraint_kind_geometry,
    rhino_constraint_kind_construction_plane,
    rhino_constraint_kind_target_plane,
    rhino_constraint_kind_virtual_plane
} rhino_constraint_kind;

typedef union rhino_constraint_data {
    rhino_line line;
    rhino_arc arc;
    rhino_circle circle;
    rhino_plane plane;
    rhino_sphere sphere;
    rhino_cylinder cylinder;
    uint32_t geometry;
} rhino_constraint_data;

typedef struct rhino_constraint {
    rhino_constraint_data data;
    double offset;
    int32_t wire_density;
    int32_t face;
    rhino_constraint_kind kind;
    uint32_t reserved;
} rhino_constraint;

// --- [GUIDES]

typedef enum __attribute__((flag_enum)) rhino_guide_flags : uint32_t {
    rhino_guide_flags_none = 0U,
    rhino_guide_flags_through_base = 1U << 0U,
    rhino_guide_flags_projects_snaps = 1U << 1U,
    rhino_guide_flags_off_object = 1U << 2U,
    rhino_guide_flags_draw_bounds = 1U << 3U,
    rhino_guide_flags_shaded_meshes = 1U << 4U
} rhino_guide_flags;

typedef struct rhino_guide {
    rhino_constraint constraint;
    rhino_bounding_box draw_bounds;
    rhino_object_component base_object;
    rhino_object excluded;
    int32_t elevator;
    rhino_guide_flags flags;
} rhino_guide;

typedef enum __attribute__((flag_enum)) rhino_inference_flags : uint32_t {
    rhino_inference_flags_none = 0U,
    rhino_inference_flags_ortho = 1U << 0U,
    rhino_inference_flags_tangent = 1U << 1U,
    rhino_inference_flags_perpendicular = 1U << 2U,
    rhino_inference_flags_tangent_parallel = 1U << 3U,
    rhino_inference_flags_perpendicular_parallel = 1U << 4U,
    rhino_inference_flags_guide = 1U << 5U,
    rhino_inference_flags_constraint = 1U << 6U
} rhino_inference_flags;

#pragma clang diagnostic pop

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
